# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Optimism.Withdrawal do
  @moduledoc "Models Optimism withdrawal."

  use Explorer.Schema

  use Utils.RuntimeEnvHelper,
    chain_identity: [:explorer, :chain_identity]

  import Explorer.Chain, only: [default_paging_options: 0, select_repo: 1]

  alias Explorer.Application.Constants
  alias Explorer.Chain
  alias Explorer.Chain.{Block, Data, Hash, Log, Transaction}
  alias Explorer.Chain.Cache.OptimismFinalizationPeriod
  alias Explorer.Chain.Celo.Helper, as: CeloHelper
  alias Explorer.Chain.Optimism.{DisputeGame, OutputRoot, SuperchainConfig, WithdrawalEvent}
  alias Explorer.{Helper, PagingOptions, Repo}
  alias Explorer.Repo.LockTimeout
  alias Explorer.Utility.LogFirstTopic

  @game_status_defender_wins 2

  @withdrawal_status_waiting_for_state_root "Waiting for state root"
  @withdrawal_status_ready_to_prove "Ready to prove"
  @withdrawal_status_waiting_to_resolve "Waiting a game to resolve"
  @withdrawal_status_in_challenge "In challenge period"
  @withdrawal_status_ready_for_relay "Ready for relay"
  @withdrawal_status_proven "Proven"
  @withdrawal_status_relayed "Relayed"
  @withdrawal_status_void "Void"

  @dispute_game_finality_delay_seconds "optimism_dispute_game_finality_delay_seconds"
  @proof_maturity_delay_seconds "optimism_proof_maturity_delay_seconds"
  @respected_game_type_updated_at "optimism_respected_game_type_updated_at"

  # 32-byte signature of the event MessagePassed(uint256 indexed nonce, address indexed sender, address indexed target, uint256 value, uint256 gasLimit, bytes data, bytes32 withdrawalHash)
  @message_passed_event "0x02a52367d10742d8032712c1bb8e0144ff1ec5ffda1ed7d70bb05a2744955054"

  @required_attrs ~w(msg_nonce hash l2_transaction_hash l2_block_number)a
  @game_fields ~w(created_at resolved_at status)a

  @api_true [api?: true]

  @typedoc """
    * `msg_nonce` - A nonce of the withdrawal message.
    * `hash` - A withdrawal hash.
    * `l2_transaction_hash` - An L2 transaction hash which initiated the withdrawal.
    * `l2_block_number` - A block number of the L2 transaction.
  """
  @primary_key false
  typed_schema "op_withdrawals" do
    field(:msg_nonce, :decimal, primary_key: true)
    field(:hash, Hash.Full)
    field(:l2_transaction_hash, Hash.Full)
    field(:l2_block_number, :integer)

    timestamps()
  end

  def changeset(%__MODULE__{} = withdrawals, attrs \\ %{}) do
    withdrawals
    |> cast(attrs, @required_attrs)
    |> validate_required(@required_attrs)
  end

  @doc """
  Lists `t:Explorer.Chain.Optimism.Withdrawal.t/0`'s' in descending order based on message nonce.

  """
  @spec list :: [__MODULE__.t()]
  def list(options \\ []) do
    paging_options = Keyword.get(options, :paging_options, default_paging_options())

    case paging_options do
      %PagingOptions{key: {0}} ->
        []

      _ ->
        __MODULE__
        |> order_by([w], desc: w.msg_nonce)
        |> join(:left, [w], l2_transaction in Transaction, on: w.l2_transaction_hash == l2_transaction.hash)
        |> join(:left, [w], l2_block in Block, on: w.l2_block_number == l2_block.number and l2_block.consensus == true)
        |> join(:left, [w], we in WithdrawalEvent,
          on: we.withdrawal_hash == w.hash and we.l1_event_type == :WithdrawalFinalized
        )
        |> join_message_passed_log()
        |> select([w, l2_transaction, l2_block, we, log], %{
          msg_nonce: w.msg_nonce,
          hash: w.hash,
          l2_block_number: w.l2_block_number,
          l2_timestamp: l2_block.timestamp,
          l2_transaction_hash: w.l2_transaction_hash,
          l1_transaction_hash: we.l1_transaction_hash,
          from: l2_transaction.from_address_hash,
          msg_log_sender_address_hash: log.third_topic,
          msg_log_target_address_hash: log.fourth_topic,
          msg_log_data: log.compressed_data
        })
        |> page_optimism_withdrawals(paging_options)
        |> limit(^paging_options.page_size)
        |> select_repo(options).all(timeout: :infinity)
    end
  end

  defp page_optimism_withdrawals(query, %PagingOptions{key: nil}), do: query

  defp page_optimism_withdrawals(query, %PagingOptions{key: {nonce}}) do
    from(w in query, where: w.msg_nonce < ^nonce)
  end

  @doc """
    Forms a query to find the last Withdrawal's L2 block number and transaction hash.
    Used by the `Indexer.Fetcher.Optimism.Withdrawal` module.

    ## Returns
    - A query which can be used by the `Repo.one` function.
  """
  @spec last_withdrawal_l2_block_number_query() :: Ecto.Queryable.t()
  def last_withdrawal_l2_block_number_query do
    from(w in __MODULE__,
      select: {w.l2_block_number, w.l2_transaction_hash},
      order_by: [desc: w.msg_nonce],
      limit: 1
    )
  end

  @doc """
    Forms a query to remove all Withdrawals related to the specified L2 block number.
    Used by the `Indexer.Fetcher.Optimism.Withdrawal` module.

    ## Parameters
    - `l2_block_number`: The L2 block number for which the Withdrawals should be removed
                         from the `op_withdrawals` database table.

    ## Returns
    - A query which can be used by the `delete_all` function.
  """
  @spec remove_withdrawals_query(non_neg_integer()) :: Ecto.Queryable.t()
  def remove_withdrawals_query(l2_block_number) do
    from(w in __MODULE__, where: w.l2_block_number == ^l2_block_number)
  end

  @doc """
    Gets withdrawal statuses for Optimism Withdrawal transaction.
    For each withdrawal associated with this transaction,
    returns the status, the corresponding L1 transaction hash if the status is `Relayed`,
    and withdrawal message's data (such as nonce, sender, target, etc.).

    ## Parameters
    - `l2_transaction_hash`: The transaction hash associated with the withdrawal.

    ## Returns
    - A tuple containing the withdrawal message nonce, the withdrawal status, and a map with other message's data.
  """
  @spec transaction_statuses(Hash.t()) :: [{non_neg_integer(), String.t(), map()}]
  def transaction_statuses(l2_transaction_hash) do
    query =
      __MODULE__
      |> where([w], w.l2_transaction_hash == ^l2_transaction_hash)
      |> join(:left, [w], l2_transaction in Transaction, on: w.l2_transaction_hash == l2_transaction.hash)
      |> join(:left, [w], l2_block in Block, on: w.l2_block_number == l2_block.number and l2_block.consensus == true)
      |> join(:left, [w], we in WithdrawalEvent,
        on: we.withdrawal_hash == w.hash and we.l1_event_type == :WithdrawalFinalized
      )
      |> join_message_passed_log()
      |> select([w, _l2_transaction, l2_block, we, log], %{
        hash: w.hash,
        l2_block_number: w.l2_block_number,
        l2_timestamp: l2_block.timestamp,
        l1_transaction_hash: we.l1_transaction_hash,
        msg_nonce: w.msg_nonce,
        msg_log_sender_address_hash: log.third_topic,
        msg_log_target_address_hash: log.fourth_topic,
        msg_log_data: log.compressed_data
      })

    # The withdrawals are optional data of the transaction page, which must not
    # hang while the joined `logs` table is locked exclusively (e.g. by
    # `VACUUM FULL`): the query fails fast and no withdrawals are shown instead.
    case LockTimeout.run(Repo.replica(), fn repo -> repo.all(query) end, timeout: :infinity) do
      {:ok, withdrawals} ->
        Enum.map(withdrawals, fn w ->
          msg_nonce =
            Bitwise.band(
              Decimal.to_integer(w.msg_nonce),
              0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF
            )

          {status, _} = status(w, nil, @api_true)
          {msg_nonce, status, w}
        end)

      {:error, :lock_timeout} ->
        []
    end
  end

  defp join_message_passed_log(query) do
    case LogFirstTopic.value_to_id(@message_passed_event) do
      nil ->
        join(query, :left, [w, l2_transaction], log in Log, on: false)

      first_topic_id ->
        join(query, :left, [w, l2_transaction], log in Log,
          on:
            log.block_number == w.l2_block_number and log.transaction_index == l2_transaction.index and
              log.first_topic_id == ^first_topic_id and
              log.second_topic == fragment("bytea_ltrim_zeroes(numeric_to_bytea32(msg_nonce))")
        )
    end
  end

  @doc """
    Gets Optimism Withdrawal status and unlock datetime (only for `In challenge period`).

    Since OP Fault Proofs implementation assumes having more than one WithdrawalProven events for
    the same withdrawal, the function analyzes all the WithdrawalProven events and determines
    the current withdrawal status for each of them. The first success status is taken and returned
    as the final one.

    The WithdrawalProven events which the OptimismPortal contract doesn't accept anymore
    (see `void_proof?/4`) are ignored. If all the events are void, the withdrawal is treated
    as an unproven one.

    A legacy CELO withdrawal which was not finalized before the Kulfi upgrade of Celo gets
    the `Void` status as it can never be proven or finalized (see `void_legacy_celo_withdrawal?/1`).

    ## Parameters
    - `w`: A map with the withdrawal info.
    - `respected_games`: A list of games returned by the `respected_games(options)` function.
                         Used to avoid duplicated SQL requests when the `status` function
                         is called in a loop. If `nil`, the `respected_games(options)` function
                         is called internally.

    ## Returns
    - `{status, datetime}` tuple where the `status` is the current withdrawal status,
                           `datetime` is the point of time when the challenge period ends.
                           (only for `In challenge period` status).
  """
  @spec status(map(), list() | nil, [Chain.api?()]) :: {String.t(), DateTime.t() | nil}
  def status(w, respected_games \\ nil, options \\ [])

  def status(w, respected_games, options) when is_nil(w.l1_transaction_hash) do
    if void_legacy_celo_withdrawal?(w) do
      {@withdrawal_status_void, nil}
    else
      not_relayed_status(w, respected_games, options)
    end
  end

  def status(_w, _respected_games, _options) do
    {@withdrawal_status_relayed, nil}
  end

  # Determines the status of a withdrawal which is not finalized on L1 yet.
  # The parameters and the return value are the same as for `status/3`.
  @spec not_relayed_status(map(), list() | nil, [Chain.api?()]) :: {String.t(), DateTime.t() | nil}
  defp not_relayed_status(w, respected_games, options) do
    respected_games =
      if is_nil(respected_games) do
        respected_games(options)
      else
        respected_games
      end

    all_proven_events =
      w.hash
      |> proven_events_by_hash()
      |> Enum.map(fn {l1_timestamp, game_address_hash, game_index} ->
        {l1_timestamp, game_by_address_hash_or_index(game_address_hash, game_index)}
      end)

    fault_proofs_enabled? = all_proven_events != [] and fault_proofs_enabled?(respected_games)
    proven_events = reject_void_proofs(all_proven_events, fault_proofs_enabled?)

    if proven_events == [] do
      cond do
        appropriate_games_found(w, respected_games) ->
          {@withdrawal_status_ready_to_prove, nil}

        appropriate_root_found(w.l2_block_number) ->
          {@withdrawal_status_ready_to_prove, nil}

        true ->
          {@withdrawal_status_waiting_for_state_root, nil}
      end
    else
      handle_proven_status(proven_events, fault_proofs_enabled?)
    end
  end

  # Determines whether the given unfinalized withdrawal is a legacy CELO withdrawal
  # voided by the Kulfi upgrade of Celo (the move to Custom Gas Token v2).
  #
  # Before the upgrade a CELO withdrawal is a `MessagePassed` message carrying CELO as its value.
  # Since the upgrade the OptimismPortal contract rejects proving and finalizing any withdrawal
  # with a non-zero value, so such a withdrawal which was not finalized in time can never be paid out.
  # The withdrawals initiated after the activation always have zero value: the CELO amount is
  # encoded into the message of the `CeloGasBridgeL2` contract.
  #
  # ## Parameters
  # - `w`: A map with the withdrawal info. Must contain `l2_block_number`. The message value is read
  #        from the optional `msg_log_data` item (the data of the `MessagePassed` event).
  #
  # ## Returns
  # - `true` if the chain is Celo, the Kulfi activation block is known, and the withdrawal was
  #   initiated before that block with a non-zero value.
  # - `false` otherwise.
  @spec void_legacy_celo_withdrawal?(map()) :: boolean()
  defp void_legacy_celo_withdrawal?(w) do
    chain_identity() == {:optimism, :celo} and
      CeloHelper.pre_kulfi_block_number?(w.l2_block_number) and
      message_value(Map.get(w, :msg_log_data)) > 0
  end

  # Extracts the `value` argument from the data of the `MessagePassed` event.
  # The value is the first 32-byte word of the data. Returns zero if the data is unknown.
  @spec message_value(Data.t() | nil) :: non_neg_integer()
  defp message_value(%Data{bytes: <<value::unsigned-big-integer-size(256), _rest::binary>>}), do: value
  defp message_value(_data), do: 0

  @doc """
    Returns the list of games which type is equal to the current respected game type
    received from OptimismPortal contract.
  """
  @spec respected_games([Chain.api?()]) :: list()
  def respected_games(options) do
    case respected_game_type() do
      nil ->
        []

      game_type ->
        query =
          from(g in DisputeGame,
            where: g.game_type == ^game_type,
            order_by: [desc: g.index],
            limit: 100
          )

        Chain.select_repo(options).all(query, timeout: :infinity)
    end
  end

  @doc """
    Returns a name of the dispute_game_finality_delay_seconds constant.
  """
  @spec dispute_game_finality_delay_seconds_constant() :: binary()
  def dispute_game_finality_delay_seconds_constant do
    @dispute_game_finality_delay_seconds
  end

  @doc """
    Returns a name of the proof_maturity_delay_seconds constant.
  """
  @spec proof_maturity_delay_seconds_constant() :: binary()
  def proof_maturity_delay_seconds_constant do
    @proof_maturity_delay_seconds
  end

  @doc """
    Returns a name of the respected_game_type_updated_at constant.
  """
  @spec respected_game_type_updated_at_constant() :: binary()
  def respected_game_type_updated_at_constant do
    @respected_game_type_updated_at
  end

  # Reads the respected game type (the `respectedGameType` value of the OptimismPortal contract)
  # stored by the `Indexer.Fetcher.Optimism.DisputeGame` module.
  #
  # ## Returns
  # - The game type number, or `nil` if that's unknown (Fault Proofs are not active for the chain).
  @spec respected_game_type() :: non_neg_integer() | nil
  defp respected_game_type do
    Helper.parse_integer(Constants.get_constant_value("optimism_respected_game_type"))
  end

  # Determines whether Fault Proofs are active for the chain, i.e. the respected game type is known.
  #
  # A non-empty list of respected games implies that, so the constant is only read when there are
  # no indexed games of the respected type (e.g. right after the respected game type was changed,
  # or while the dispute games are still being indexed).
  #
  # ## Parameters
  # - `respected_games`: A list of games returned by the `respected_games(options)` function.
  #
  # ## Returns
  # - `true` if Fault Proofs are active, `false` otherwise.
  @spec fault_proofs_enabled?(list()) :: boolean()
  defp fault_proofs_enabled?(respected_games) do
    respected_games != [] or not is_nil(respected_game_type())
  end

  # Checks whether there is a respected dispute game the given withdrawal can be proven against.
  #
  # For the games with Output Root claim the withdrawal's L2 block number is compared with the L2 block number
  # of the game. For the games with Super Root claim (OP Stack Upgrade 20) the game's `extraData` contains
  # the L2 timestamp of the Super Root instead of L2 block number, so the timestamp of the withdrawal's L2 block
  # is compared with it.
  #
  # ## Parameters
  # - `w`: A map with the withdrawal info. Must contain `l2_block_number` and (for Super Root games) `l2_timestamp`.
  # - `respected_games`: A list of games returned by the `respected_games(options)` function.
  #
  # ## Returns
  # - `true` if an appropriate game is found, `false` otherwise.
  @spec appropriate_games_found(map(), list()) :: boolean()
  defp appropriate_games_found(w, respected_games) do
    Enum.any?(respected_games, fn game ->
      case DisputeGame.l2_sequence_number(game) do
        {:block_number, game_l2_block_number} ->
          w.l2_block_number <= game_l2_block_number

        {:timestamp, game_l2_timestamp} ->
          withdrawal_covered_by_timestamp?(Map.get(w, :l2_timestamp), game_l2_timestamp)
      end
    end)
  end

  # Checks whether the withdrawal's L2 block timestamp is covered by the Super Root game bound to the given L2 timestamp.
  # Returns `false` if the withdrawal's L2 block timestamp is unknown (e.g. the L2 block is not indexed yet).
  @spec withdrawal_covered_by_timestamp?(DateTime.t() | nil, non_neg_integer()) :: boolean()
  defp withdrawal_covered_by_timestamp?(%DateTime{} = withdrawal_l2_timestamp, game_l2_timestamp) do
    DateTime.to_unix(withdrawal_l2_timestamp) <= game_l2_timestamp
  end

  defp withdrawal_covered_by_timestamp?(_withdrawal_l2_timestamp, _game_l2_timestamp), do: false

  defp appropriate_root_found(withdrawal_l2_block_number) do
    last_root_l2_block_number =
      Repo.replica().one(
        from(root in OutputRoot,
          select: root.l2_block_number,
          order_by: [desc: root.l2_output_index],
          limit: 1
        )
      ) || 0

    withdrawal_l2_block_number <= last_root_l2_block_number
  end

  # Fetches dispute game info from DB by game's contract address hash or game's unique index.
  #
  # ## Parameters
  # - `game_address_hash`: Game's contract address hash. Must be `nil` if unknown.
  # - `game_index`: Game unique index. Must be `nil` if unknown.
  #
  # ## Returns
  # - A map with necessary info about the dispute game.
  # - `nil` if the dispute game not found in DB or both input parameters are `nil`.
  @spec game_by_address_hash_or_index(Hash.t() | nil, non_neg_integer() | nil) ::
          %{:created_at => DateTime.t(), :resolved_at => DateTime.t(), :status => non_neg_integer()} | nil
  defp game_by_address_hash_or_index(nil, nil), do: nil

  defp game_by_address_hash_or_index(game_address_hash, nil) do
    Repo.replica().one(
      from(
        g in DisputeGame,
        select: map(g, ^@game_fields),
        where: g.address_hash == ^game_address_hash,
        limit: 1
      )
    )
  end

  defp game_by_address_hash_or_index(_game_address_hash, game_index) when not is_nil(game_index) do
    Repo.replica().one(
      from(
        g in DisputeGame,
        select: map(g, ^@game_fields),
        where: g.index == ^game_index
      )
    )
  end

  # Removes the WithdrawalProven events which the OptimismPortal contract doesn't accept anymore
  # from the given list (see `void_proof?/4` for details).
  #
  # ## Parameters
  # - `proven_events`: A list of WithdrawalProven events. Each item is `{l1_timestamp, game}` tuple
  #                    where `game` is the bound dispute game info (`nil` if unknown).
  # - `fault_proofs_enabled?`: `true` if Fault Proofs are active for the chain.
  #
  # ## Returns
  # - The list of the events which can still be used to finalize the withdrawal.
  @spec reject_void_proofs([{DateTime.t(), map() | nil}], boolean()) :: [{DateTime.t(), map() | nil}]
  defp reject_void_proofs([], _fault_proofs_enabled?), do: []

  defp reject_void_proofs(proven_events, fault_proofs_enabled?) do
    retirement_timestamp = retirement_timestamp()

    Enum.reject(proven_events, fn {l1_timestamp, game} ->
      void_proof?(l1_timestamp, game, retirement_timestamp, fault_proofs_enabled?)
    end)
  end

  # Determines whether the given WithdrawalProven event is void, i.e. the OptimismPortal contract
  # doesn't accept the corresponding proof anymore, so the withdrawal must be proven again.
  #
  # The contract only accepts a proof against a dispute game created after the retirement timestamp
  # (`respectedGameTypeUpdatedAt`). The timestamp is set when Fault Proofs are activated and is moved
  # forward when the games are retired (e.g. on the respected game type change). As a game cannot be
  # created after the proof referencing it, any proof submitted at the retirement timestamp or before it
  # is void. That covers the proofs made against L2OutputOracle before Fault Proofs activation as well.
  #
  # Regardless of the retirement timestamp, the contract requires the proof timestamp to be greater than
  # the creation timestamp of the bound game. So, if Fault Proofs are active, a proof is also void when
  # the bound game was created at the proof's timestamp or after it. The latter is the L2OutputOracle proof
  # which `_l2OutputIndex` argument is stored as `game_index` (the both versions of
  # the `proveWithdrawalTransaction` method have the same signature).
  #
  # ## Parameters
  # - `l1_timestamp`: The L1 block timestamp of the WithdrawalProven event.
  # - `game`: The bound dispute game info. Must be `nil` if unknown.
  # - `retirement_timestamp`: The retirement timestamp. Must be `nil` if unknown.
  # - `fault_proofs_enabled?`: `true` if Fault Proofs are active for the chain.
  #
  # ## Returns
  # - `true` if the proof is void, `false` otherwise.
  @spec void_proof?(DateTime.t(), map() | nil, DateTime.t() | nil, boolean()) :: boolean()
  defp void_proof?(l1_timestamp, game, retirement_timestamp, fault_proofs_enabled?) do
    cond do
      not is_nil(retirement_timestamp) and DateTime.compare(l1_timestamp, retirement_timestamp) != :gt ->
        true

      not is_nil(retirement_timestamp) and not is_nil(game) and
          DateTime.compare(game.created_at, retirement_timestamp) != :gt ->
        true

      true ->
        fault_proofs_enabled? and not is_nil(game) and DateTime.compare(l1_timestamp, game.created_at) != :gt
    end
  end

  # Reads the retirement timestamp (the `respectedGameTypeUpdatedAt` value of the OptimismPortal contract)
  # stored by the `Indexer.Fetcher.Optimism.DisputeGame` module.
  #
  # ## Returns
  # - The timestamp, or `nil` if that's unknown (e.g. Fault Proofs are not active for the chain).
  @spec retirement_timestamp() :: DateTime.t() | nil
  defp retirement_timestamp do
    case Helper.parse_integer(Constants.get_constant_value(@respected_game_type_updated_at)) do
      nil -> nil
      timestamp -> DateTime.from_unix!(timestamp)
    end
  end

  # Determines the current withdrawal status by the list of the bound WithdrawalProven events.
  #
  # ## Parameters
  # - `proven_events`: A non-empty list of WithdrawalProven events. Each item is `{l1_timestamp, game}` tuple
  #                    where `game` is the bound dispute game info (`nil` if unknown).
  # - `fault_proofs_enabled?`: `true` if Fault Proofs are active for the chain.
  #
  # ## Returns
  # - `{status, datetime}` tuple where the `status` is the current withdrawal status,
  #                        `datetime` is the point of time when the challenge period ends.
  #                        (only for `In challenge period` status).
  @spec handle_proven_status(list(), boolean()) :: {String.t(), DateTime.t() | nil}
  defp handle_proven_status(proven_events, fault_proofs_enabled?) do
    statuses =
      proven_events
      |> Enum.reduce_while([], fn {l1_timestamp, game}, acc ->
        # credo:disable-for-lines:16 Credo.Check.Refactor.PipeChainStart
        cond do
          is_nil(game) and fault_proofs_enabled? ->
            # here we cannot exactly determine the status `Waiting a game to resolve` or
            # `Ready for relay` or `In challenge period`
            # as we don't know the game index and address. In this case we display the `Proven` status
            {@withdrawal_status_proven, nil}

          is_nil(game) or DateTime.compare(l1_timestamp, game.created_at) == :lt ->
            # the old status determining approach
            pre_fault_proofs_status(l1_timestamp)

          true ->
            # the new status determining approach
            post_fault_proofs_status(l1_timestamp, game)
        end
        |> case do
          {@withdrawal_status_ready_for_relay, _} = status -> {:halt, [status]}
          status -> {:cont, [status | acc]}
        end
      end)

    status_priority =
      %{}
      |> Map.put(@withdrawal_status_in_challenge, 30)
      |> Map.put(@withdrawal_status_waiting_to_resolve, 20)
      |> Map.put(@withdrawal_status_proven, 10)

    statuses
    |> Enum.sort_by(
      fn {s, timestamp} ->
        {status_priority[s], if(not is_nil(timestamp), do: -DateTime.to_unix(timestamp))}
      end,
      :desc
    )
    |> List.first()
  end

  # Gets the list of WithdrawalProven events from the `op_withdrawal_events` database table
  # bound with the given withdrawal hash. The returned events are sorted by `l1_block_number`
  # in ascending order.
  #
  # ## Parameters
  # - `withdrawal_hash`: The withdrawal hash for which the function should return the events.
  #
  # ## Returns
  # - A list of `{l1_timestamp, game_address_hash, game_index}` tuples where `l1_timestamp` is the L1 block timestamp
  #   when the event appeared, `game_address_hash` is the bound dispute game contract address hash (can be `nil`),
  #   `game_index` is the bound dispute game index (can be `nil`).
  @spec proven_events_by_hash(Hash.t()) :: [{DateTime.t(), Hash.t() | nil, non_neg_integer() | nil}]
  defp proven_events_by_hash(withdrawal_hash) do
    Repo.replica().all(
      from(
        we in WithdrawalEvent,
        select: {we.l1_timestamp, we.game_address_hash, we.game_index},
        where: we.withdrawal_hash == ^withdrawal_hash and we.l1_event_type == :WithdrawalProven,
        order_by: [asc: we.l1_block_number]
      ),
      timeout: :infinity
    )
  end

  defp pre_fault_proofs_status(l1_timestamp) do
    challenge_period =
      case OptimismFinalizationPeriod.get_period() do
        nil -> 604_800
        period -> period
      end

    if DateTime.compare(l1_timestamp, DateTime.add(DateTime.utc_now(), -challenge_period)) == :lt do
      {@withdrawal_status_ready_for_relay, nil}
    else
      {@withdrawal_status_in_challenge, DateTime.add(l1_timestamp, challenge_period)}
    end
  end

  defp post_fault_proofs_status(l1_timestamp, game) do
    if game.status != @game_status_defender_wins do
      # the game status is not DEFENDER_WINS
      {@withdrawal_status_waiting_to_resolve, nil}
    else
      dispute_game_finality_delay_seconds =
        Helper.parse_integer(Constants.get_constant_value(@dispute_game_finality_delay_seconds))

      proof_maturity_delay_seconds = Helper.parse_integer(Constants.get_constant_value(@proof_maturity_delay_seconds))

      false = is_nil(dispute_game_finality_delay_seconds)
      false = is_nil(proof_maturity_delay_seconds)

      finality_delayed = DateTime.add(game.resolved_at, dispute_game_finality_delay_seconds)
      proof_delayed = DateTime.add(l1_timestamp, proof_maturity_delay_seconds)

      now = DateTime.utc_now()

      if DateTime.compare(now, finality_delayed) == :lt or DateTime.compare(now, finality_delayed) == :eq or
           DateTime.compare(now, proof_delayed) == :lt or DateTime.compare(now, proof_delayed) == :eq do
        seconds_left1 = max(DateTime.diff(finality_delayed, now), 0)
        seconds_left2 = max(DateTime.diff(proof_delayed, now), 0)
        seconds_left = max(seconds_left1, seconds_left2)

        {@withdrawal_status_in_challenge, DateTime.add(now, seconds_left)}
      else
        {@withdrawal_status_ready_for_relay, nil}
      end
    end
  end

  @doc """
    Returns a signature of the `MessagePassed` event emitted by `L2ToL1MessagePasser` contract
    in form of 0x-prefixed string.

    ## Returns
    - A 0x-prefixed string representing the signature.
  """
  @spec message_passed_event() :: String.t()
  def message_passed_event, do: @message_passed_event

  @doc """
    Returns `OptimismPortal` contract address. First, the function tries to get the address from the
    `INDEXER_OPTIMISM_L1_PORTAL_CONTRACT` env variable. If that's not defined, the address is retrieved
    from the database (constants table) where it was saved by other modules. If the address is unknown,
    the function returns `nil`.

    ## Returns
    - The OptimismPortal contract address in form of 0x-prefixed string.
    - `nil` if the address cannot be determined.
  """
  @spec portal_contract_address() :: String.t() | nil
  def portal_contract_address do
    SuperchainConfig.optimism_l1_portal_contract()
  end
end
