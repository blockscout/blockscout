# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.UserOperation do
  @moduledoc """
  The representation of a user operation for account abstraction (EIP-4337).

  The table belongs to the `user-ops-indexer` microservice, which creates and
  fills it in the Blockscout database. The schema has only the columns
  Blockscout reads.
  """

  import Ecto.Query

  use Explorer.Schema
  alias Explorer.Chain
  alias Explorer.Chain.{Address, Data, Hash, Transaction}
  alias Explorer.Repo.StatementTimeout
  alias Explorer.Utility.Microservice

  @default_statement_timeout :timer.seconds(2)

  # The methods of the accounts that make a call, the same ones `user-ops-indexer`
  # decodes: `EXECUTE_SELECTORS` in `user-ops-indexer-logic/src/indexer/common.rs`
  # of `blockscout-rs`, as of its commit `87d8762064`. The first parameters of all
  # of them are the target, the value and the call data of the call.
  @execute_method_ids for signature <- [
                            "execute(address,uint256,bytes,uint8)",
                            "execute(address,uint256,bytes)",
                            "execute_ncC(address,uint256,bytes)",
                            "execTransactionFromEntrypoint(address,uint256,bytes)",
                            "executeAndRevert(address,uint256,bytes,uint8)",
                            "execFromEntryPoint(address,uint256,bytes)",
                            "execTransactionFromEntrypoint(address,uint256,bytes,uint8,address,address,uint256)",
                            "executeCall(address,uint256,bytes)",
                            "executeUserOp(address,uint256,bytes,uint8)",
                            "execFromEntryPointWithFee(address,uint256,bytes,(address,address,uint256))",
                            "execTransactionFromEntrypoint(address,uint256,bytes,uint8)",
                            "send(address,uint256,bytes)",
                            "execute(address,uint256,bytes,bytes)",
                            "callContract(address,uint256,bytes,bool)",
                            "exec(address,uint256,bytes)"
                          ],
                          do: signature |> ExKeccak.hash_256() |> binary_part(0, 4)

  @type api? :: {:api?, true | false}

  @typedoc """
  * `hash` - the hash of User operation.
  * `block_number` - the block number, where user operation happened.
  * `block_hash` - the block hash, where user operation happened.
  * `sender` - the account the user operation is sent from.
  * `entry_point` - the EntryPoint contract that executed the user operation.
  * `entry_point_version` - the version of the EntryPoint contract, such as `v0.7`.
  * `call_data` - the call data of the account, see `preload_call_data/2`.
  * `transaction_hash` - the hash of the bundle transaction.
  * `bundle_index` - the index of the bundle within the transaction.
  * `index` - the index of the user operation within the bundle.
  * `user_logs_start_index` - the index of the first log of the user operation.
  * `user_logs_count` - the number of the logs of the user operation.
  * `status` - whether the execution succeeded.
  * `gas_price` - the gas price paid for the user operation.
  * `gas_used` - the gas used by the user operation.
  * `transaction_index` - the index of the bundle transaction, see `sender_to_user_operations/2`.
  * `timestamp` - the block timestamp, see `sender_to_user_operations/2`.
  """
  @primary_key false
  typed_schema "user_operations" do
    field(:hash, Hash.Full, primary_key: true, null: false)
    field(:block_number, :integer, null: false)
    field(:block_hash, Hash.Full, null: false)
    field(:entry_point_version, :string, null: false)
    # it may be large, and only the summaries need it
    field(:call_data, Data, load_in_query: false, null: false)
    field(:transaction_hash, Hash.Full, null: false)
    field(:bundle_index, :integer, null: false)
    field(:index, :integer, null: false)
    field(:user_logs_start_index, :integer, null: false)
    field(:user_logs_count, :integer, null: false)
    field(:status, :boolean, null: false)
    field(:gas_price, :decimal, null: false)
    field(:gas_used, :decimal, null: false)

    field(:transaction_index, :integer, virtual: true)
    field(:timestamp, :utc_datetime_usec, virtual: true)

    belongs_to(:sender_address, Address, foreign_key: :sender, references: :hash, type: Hash.Address, null: false)

    belongs_to(:entry_point_address, Address,
      foreign_key: :entry_point,
      references: :hash,
      type: Hash.Address,
      null: false
    )

    timestamps()
  end

  def changeset(%__MODULE__{} = user_operation, attrs) do
    user_operation
    |> cast(attrs, [
      :hash,
      :block_number,
      :block_hash
    ])
    |> validate_required([:hash, :block_number, :block_hash])
  end

  @doc """
  Converts `t:Explorer.Chain.UserOperation.t/0` `hash` to the `t:Explorer.Chain.UserOperation.t/0` with that `hash`.

  Only `hash`, `block_number` and `block_hash` are loaded: the search needs no
  more, and they are in the table of any `user-ops-indexer` version.
  """
  @spec hash_to_user_operation(Hash.Full.t(), [api?]) ::
          {:ok, __MODULE__.t()} | {:error, :not_found}
  def hash_to_user_operation(%Hash{byte_count: unquote(Hash.Full.byte_count())} = hash, options \\ [])
      when is_list(options) do
    __MODULE__
    |> where(hash: ^hash)
    |> select([operation], struct(operation, [:hash, :block_number, :block_hash]))
    |> Chain.select_repo(options).one()
    |> case do
      nil ->
        {:error, :not_found}

      user_operation ->
        {:ok, user_operation}
    end
  end

  @doc """
  Returns the range of the indexes of the user operation's logs in the block. It
  is empty when the user operation has no logs.
  """
  @spec log_indexes(t()) :: Range.t()
  def log_indexes(%__MODULE__{user_logs_start_index: start_index, user_logs_count: count}),
    do: start_index..(start_index + count - 1)//1

  @doc """
  Sets `call_data` of the user operations, which the queries don't load by
  default, with one query.
  """
  @spec preload_call_data([t()], [api?]) :: [t()]
  def preload_call_data([], _options), do: []

  def preload_call_data(user_operations, options) do
    hashes = Enum.map(user_operations, & &1.hash)

    call_data =
      __MODULE__
      |> where([operation], operation.hash in ^hashes)
      |> select([operation], {operation.hash, operation.call_data})
      |> Chain.select_repo(options).all()
      |> Map.new()

    Enum.map(user_operations, fn %__MODULE__{} = user_operation ->
      %__MODULE__{user_operation | call_data: call_data[user_operation.hash]}
    end)
  end

  @doc """
  Returns the target and the call data of the call the account makes in the user
  operation, or `nil` when `call_data` is not a known method of an account that
  makes a call. `call_data` must be loaded.
  """
  @spec execute_call(t()) :: {Hash.Address.t(), Data.t()} | nil
  def execute_call(%__MODULE__{call_data: %Data{bytes: <<method_id::binary-size(4), params::binary>>}})
      when method_id in @execute_method_ids do
    with <<_padding::binary-size(12), target::binary-size(20), _value::binary-size(32), offset::256, _::binary>> <-
           params,
         <<_::binary-size(^offset), length::256, call_data::binary-size(length), _::binary>> <- params,
         {:ok, target_hash} <- Hash.Address.cast(target) do
      {target_hash, %Data{bytes: call_data}}
    else
      _ -> nil
    end
  end

  def execute_call(%__MODULE__{}), do: nil

  @doc """
  Checks whether the address has sent user operations, not counting the ones of
  the blocks that lost consensus, with the query timeout of
  `sender_to_user_operations/2`: the table has no index by the sender, so the
  check of an address without user operations may scan the whole table. Returns
  `{:ok, false}` when the microservice is disabled.
  """
  @spec sender?(Hash.Address.t(), [api? | {:statement_timeout, pos_integer()}]) ::
          {:ok, boolean()} | {:error, :statement_timeout}
  def sender?(address_hash, options \\ []) do
    if enabled?() do
      statement_timeout = Keyword.get(options, :statement_timeout, @default_statement_timeout)

      query =
        from(
          operation in __MODULE__,
          join: transaction in Transaction,
          on:
            transaction.hash == operation.transaction_hash and transaction.block_hash == operation.block_hash and
              transaction.block_consensus == true,
          where: operation.sender == ^address_hash
        )

      options
      |> Chain.select_repo()
      |> StatementTimeout.run(statement_timeout, fn repo -> repo.exists?(query) end)
    else
      {:ok, false}
    end
  end

  @doc """
  Returns the newest user operations of the sender, the failed ones too, with
  `transaction_index` and `timestamp` set. They are ordered by the block number,
  the transaction index, the bundle index and the index, descending.

  The user operations of the bundles sent by the sender itself and of the blocks
  that lost consensus are skipped.

  ## Options

  - `:limit` - the maximum number of user operations.
  - `:block_number` - return the user operations of this block only.
  - `:before_block_number` - return the user operations of the older blocks only.
  - `:statement_timeout` - the timeout of a query in milliseconds, 2 seconds by
    default. The table has no index for this order, so the database reads either
    all the user operations of the sender or the newest ones of all the senders.
    An inactive sender with about ten thousand of them or more doesn't fit in the
    timeout.
  - `:api?` - whether to use the replica.
  """
  @spec sender_to_user_operations(Hash.Address.t(), [
          api?
          | {:limit, pos_integer()}
          | {:block_number, non_neg_integer()}
          | {:before_block_number, non_neg_integer()}
          | {:statement_timeout, pos_integer()}
        ]) :: {:ok, [t()]} | {:error, :statement_timeout}
  def sender_to_user_operations(address_hash, options) do
    statement_timeout = Keyword.get(options, :statement_timeout, @default_statement_timeout)

    options
    |> Chain.select_repo()
    |> StatementTimeout.run(statement_timeout, fn repo ->
      case options[:limit] do
        nil -> address_hash |> sender_query(options) |> found_in_transactions_query(address_hash) |> repo.all()
        limit -> newest_user_operations(address_hash, limit, options, repo)
      end
    end)
  end

  # A join with the transactions costs a lookup per user operation, so only the
  # newest user operations are joined. If some of them are skipped, older ones are
  # needed instead, and all the user operations are joined to find them.
  defp newest_user_operations(address_hash, limit, options, repo) do
    sender_query = sender_query(address_hash, options)

    newest_query =
      from(
        operation in subquery(sender_query),
        order_by: [desc: operation.block_number],
        limit: ^limit,
        # the order within a block depends on the transactions, so the last block is read whole
        with_ties: true
      )

    newest_user_operations = newest_query |> transactions_query(address_hash) |> repo.all()
    found_user_operations = Enum.reject(newest_user_operations, &is_nil(&1.transaction_index))

    if Enum.count(found_user_operations) >= limit or Enum.count(newest_user_operations) < limit,
      do: Enum.take(found_user_operations, limit),
      else: sender_query |> found_in_transactions_query(address_hash) |> limit(^limit) |> repo.all()
  end

  defp sender_query(address_hash, options) do
    __MODULE__
    |> where([operation], operation.sender == ^address_hash)
    |> where(^block_condition(options))
  end

  # `transaction_index` is `nil` for the user operations to skip.
  defp transactions_query(query, address_hash) do
    from(
      operation in subquery(query),
      left_join: transaction in Transaction,
      as: :transaction,
      on:
        transaction.hash == operation.transaction_hash and transaction.block_hash == operation.block_hash and
          transaction.block_consensus == true and transaction.from_address_hash != ^address_hash,
      order_by: [
        desc: operation.block_number,
        desc: transaction.index,
        desc: operation.bundle_index,
        desc: operation.index
      ],
      select_merge: %{transaction_index: transaction.index, timestamp: transaction.block_timestamp}
    )
  end

  # `OFFSET 0` makes the database find the user operations of the sender before the
  # join. Without it, the database may walk the index by the block number through
  # the user operations of all the senders, joining each of them.
  defp found_in_transactions_query(query, address_hash) do
    query
    |> offset(0)
    |> transactions_query(address_hash)
    |> where([transaction: transaction], not is_nil(transaction.index))
  end

  defp block_condition(options) do
    cond do
      block_number = options[:block_number] -> dynamic([operation], operation.block_number == ^block_number)
      block_number = options[:before_block_number] -> dynamic([operation], operation.block_number < ^block_number)
      true -> dynamic(true)
    end
  end

  def enabled? do
    Microservice.check_enabled(Explorer.MicroserviceInterfaces.AccountAbstraction) == :ok
  end
end
