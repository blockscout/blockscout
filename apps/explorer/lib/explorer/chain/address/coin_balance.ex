# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Address.CoinBalance do
  @moduledoc """
  The `t:Explorer.Chain.Wei.t/0` `value` of `t:Explorer.Chain.Address.t/0` at the end of a `t:Explorer.Chain.Block.t/0`
  `t:Explorer.Chain.Block.block_number/0`.
  """

  use Explorer.Schema

  use Utils.RuntimeEnvHelper,
    chain_type: [:explorer, :chain_type],
    arc_native_token_address: [:indexer, [:arc, :arc_native_token_address]]

  alias Explorer.{Chain, Helper, PagingOptions, Repo}
  alias Explorer.Chain.{Address, Block, Hash, InternalTransaction, TokenTransfer, Transaction, Wei}
  alias Explorer.Chain.Address.CoinBalance

  @optional_fields ~w(value value_fetched_at)a
  @required_fields ~w(address_hash block_number)a
  @allowed_fields @optional_fields ++ @required_fields

  @typedoc """
   * `address` - the `t:Explorer.Chain.Address.t/0` with `value` at end of `block_number`.
   * `address_hash` - foreign key for `address`.
   * `block_number` - the `t:Explorer.Chain.Block.block_number/0` for the `t:Explorer.Chain.Block.t/0` at the end of
       which `address` had `value`.  When `block_number` is the greatest `t:Explorer.Chain.Block.block_number/0` for a
       given `address`, the `t:Explorer.Chain.Address.t/0` `fetched_coin_balance_block_number` will match this value.
   * `inserted_at` - When the balance was first inserted into the database.
   * `updated_at` - When the balance was last updated.
   * `value` - the value of `address` at the end of the `t:Explorer.Chain.Block.block_number/0` for the
       `t:Explorer.Chain.Block.t/0`.  When `block_number` is the greatest `t:Explorer.Chain.Block.block_number/0` for a
       given `address`, the `t:Explorer.Chain.Address.t/0` `fetched_coin_balance` will match this value.
   * `value_fetched_at` - when `value` was fetched.
  """
  @primary_key false
  typed_schema "address_coin_balances" do
    field(:block_number, :integer) :: Block.block_number()
    field(:value, Wei)
    field(:value_fetched_at, :utc_datetime_usec)
    field(:delta, Wei, virtual: true)
    field(:transaction_hash, Hash.Full, virtual: true)
    field(:block_timestamp, :utc_datetime_usec, virtual: true)

    timestamps()

    belongs_to(:address, Address, foreign_key: :address_hash, references: :hash, type: Hash.Address, null: false)
  end

  @doc """
  Builds a query to fetch the timestamp and value of the most recent coin balance for a given address.

  This function constructs a query that retrieves the latest coin balance record
  for the specified address and joins it with block information to get the
  timestamp when that balance was recorded. The query ensures that only
  consensus blocks (not uncle blocks) are considered for the balance data.

  ## Parameters
  - `address_hash`: The address hash to look up the most recent coin balance for

  ## Returns
  - An Ecto query that when executed returns a map with:
    - `timestamp`: The timestamp when the block containing the latest balance was mined
    - `value`: The coin balance value in Wei at that block
  """
  @spec last_coin_balance_timestamp(Hash.Address.t()) :: Ecto.Query.t()
  def last_coin_balance_timestamp(address_hash) do
    coin_balance_query =
      CoinBalance
      |> where([cb], cb.address_hash == ^address_hash)
      |> last(:block_number)
      |> select([cb, b], %{block_number: cb.block_number, value: cb.value})

    from(
      cb in subquery(coin_balance_query),
      inner_join: block in Block,
      on: cb.block_number == block.number,
      where: block.consensus == true,
      select: %{timestamp: block.timestamp, value: cb.value}
    )
  end

  def changeset(%__MODULE__{} = balance, params) do
    balance
    |> cast(params, @allowed_fields)
    |> validate_required(@required_fields)
    |> unique_constraint(:block_number, name: :address_coin_balances_address_hash_block_number_index)
  end

  @doc """
  Query to fetch latest coin balance for the given address
  """
  @spec latest_coin_balance_query(Hash.Address.t(), non_neg_integer()) :: Ecto.Query.t()
  def latest_coin_balance_query(address_hash, stale_balance_window) do
    from(
      cb in __MODULE__,
      where: cb.address_hash == ^address_hash,
      where: cb.block_number >= ^stale_balance_window,
      where: is_nil(cb.value_fetched_at),
      order_by: [desc: :block_number],
      limit: 1
    )
  end

  @doc """
  Returns a stream of unfetched `t:Explorer.Chain.Address.CoinBalance.t/0`.

  When there are addresses, the `reducer` is called for each `t:Explorer.Chain.Address.t/0` `hash` and all
  `t:Explorer.Chain.Block.t/0` `block_number` that address is mentioned.

  | Address Hash Schema                        | Address Hash Field              | Block Number Schema                | Block Number Field |
  |--------------------------------------------|---------------------------------|------------------------------------|--------------------|
  | `t:Explorer.Chain.Block.t/0`               | `miner_hash`                    | `t:Explorer.Chain.Block.t/0`       | `number`           |
  | `t:Explorer.Chain.Transaction.t/0`         | `from_address_hash`             | `t:Explorer.Chain.Transaction.t/0` | `block_number`     |
  | `t:Explorer.Chain.Transaction.t/0`         | `to_address_hash`               | `t:Explorer.Chain.Transaction.t/0` | `block_number`     |
  | `t:Explorer.Chain.Log.t/0`                 | `address_hash`                  | `t:Explorer.Chain.Transaction.t/0` | `block_number`     |
  | `t:Explorer.Chain.InternalTransaction.t/0` | `created_contract_address_hash` | `t:Explorer.Chain.Transaction.t/0` | `block_number`     |
  | `t:Explorer.Chain.InternalTransaction.t/0` | `from_address_hash`             | `t:Explorer.Chain.Transaction.t/0` | `block_number`     |
  | `t:Explorer.Chain.InternalTransaction.t/0` | `to_address_hash`               | `t:Explorer.Chain.Transaction.t/0` | `block_number`     |

  Pending `t:Explorer.Chain.Transaction.t/0` `from_address_hash` and `to_address_hash` aren't returned because they
  don't have an associated block number.

  When there are no addresses, the `reducer` is never called and the `initial` is returned in an `:ok` tuple.

  When an `t:Explorer.Chain.Address.t/0` `hash` is used multiple times, all unique `t:Explorer.Chain.Block.t/0` `number`
  will be returned.
  """
  @spec stream_unfetched_balances(
          initial :: accumulator,
          reducer ::
            (entry :: %{address_hash: Hash.Address.t(), block_number: Block.block_number()}, accumulator -> accumulator),
          limited? :: boolean()
        ) :: {:ok, accumulator}
        when accumulator: term()
  def stream_unfetched_balances(initial, reducer, limited? \\ false) when is_function(reducer, 2) do
    # Balances at non-traceable block numbers are skipped by the catch-up fetcher
    # (see `Indexer.Fetcher.CoinBalance.Helper.run/3`), so they must be excluded
    # here as well. Otherwise they are never marked as fetched and, once their
    # count reaches the init query limit, they shadow all fetchable balances.
    query =
      from(
        balance in CoinBalance,
        where: is_nil(balance.value_fetched_at),
        where: ^Helper.traceable_block_numbers_dynamic(:block_number),
        select: %{address_hash: balance.address_hash, block_number: balance.block_number}
      )

    query
    |> add_coin_balances_fetcher_limit(limited?)
    |> Repo.stream_reduce(initial, reducer)
  end

  @doc """
  Retrieves the most recent coin balance for an address at or before a specified block number.

  This function queries the coin balance records for the given address hash,
  filtering for balances at or before the specified block number. It returns
  the most recent balance record, including calculated delta values and block
  timestamps. The query uses a subquery approach to efficiently find the
  latest balance while computing the difference from the previous balance.

  ## Parameters
  - `address_hash`: Hash.Address.t() - The address hash to query balances for
  - `block_number`: Block.block_number() - The maximum block number to consider
  - `options`: keyword() - Query options including `:api?` for replica selection

  ## Returns
  - `t() | nil` - The coin balance record with delta and timestamp fields, or
    `nil` if no balance exists for the address at or before the block number
  """
  @spec get_coin_balance(Hash.Address.t(), Block.block_number(), keyword()) :: t() | nil
  def get_coin_balance(address_hash, block_number, options \\ []) do
    query = fetch_coin_balance(address_hash, block_number)

    case Chain.select_repo(options).one(query) do
      nil ->
        nil

      balance ->
        [balance] = preload_transactions([balance], options)
        balance
    end
  end

  @doc """
  Returns the lowest consensus block of the given block range that does not
  have the coin balance of its miner, or `nil` when every consensus block of
  the range has it.

  The block itself and its coin balances are written by different stages of an
  import, in separate database transactions, so a block can exist for a while
  (or for good, if the indexer stops in between) without its coin balances. The
  coin balances of a block are all written in one transaction, and the one of
  the block miner is always among them. So the coin balance of the miner at the
  block number tells that the coin balances of that block are imported, as long
  as the block has not been through `delete_unchanged/3` yet, which can delete
  it.

  Only the miner's row is taken as the evidence, not any row at the block
  number: a coin balance of another address can be written at any block by the
  on-demand fetcher, independently of the block import.

  A block that was left without coin balances for good looks the same as a
  block that is still being imported. With the `:updated_since` option only the
  blocks written at or after that moment are looked at: an import of a block
  moves its `updated_at` forward, unless it was written within the last hour
  and nothing in it changes (see `Explorer.Chain.Import.Runner.Blocks`), so a
  block that was not written for much longer than that is not being imported.

  ## Parameters
  - `from_block_number`: the lowest block number of the range, inclusive.
  - `to_block_number`: the highest block number of the range, inclusive.
  - `options`: `:updated_since` is the `t:DateTime.t/0` the blocks updated
    before which are ignored. All the blocks are looked at by default.

  ## Returns
  - The lowest block number without the coin balance of its miner, or `nil`.
  """
  @spec min_block_number_without_miner_coin_balance(Block.block_number(), Block.block_number(), keyword()) ::
          Block.block_number() | nil
  def min_block_number_without_miner_coin_balance(from_block_number, to_block_number, options \\ [])
      when is_integer(from_block_number) and is_integer(to_block_number) do
    updated_since_filter =
      case Keyword.get(options, :updated_since) do
        nil -> true
        updated_since -> dynamic([block], block.updated_at >= ^updated_since)
      end

    query =
      from(block in Block,
        as: :block,
        where: block.consensus == true,
        where: block.number >= ^from_block_number and block.number <= ^to_block_number,
        where: ^updated_since_filter,
        where:
          not exists(
            from(cb in CoinBalance,
              where: cb.block_number == parent_as(:block).number and cb.address_hash == parent_as(:block).miner_hash,
              select: 1
            )
          ),
        select: min(block.number)
      )

    Repo.one(query, timeout: :infinity)
  end

  @doc """
  Deletes the coin balances of the given block range whose value is the same as
  in the previous coin balance of the address, so that the table keeps only
  balance changes.

  A coin balance is written for every block an address is touched in, whether or
  not its balance changes there. Such a row can be deleted once no row can show
  up between it and the previous one anymore: a row that arrives later with
  another value would otherwise become the latest known balance for the deleted
  block. So a row is left in place when

    * it is the latest row of the address: the latest observation of an address
      stays, so that `last_coin_balance_timestamp/1` and the readers of the
      latest row keep seeing the block the balance was last checked at;
    * the previous row is not fetched yet;
    * a missing block range overlaps the blocks between the two rows;
    * a block between the two rows has a pending block operation: its internal
      transactions are not fetched, and they can bring a balance change that is
      not known yet;
    * a transaction of a block below the row has a pending transaction
      operation. Those operations carry no block number of their own, so
      instead of probing the blocks between the two rows for every row, the
      lowest block with such a transaction is found once per statement and
      every row above it is left in place.

  The pending operations are checked regardless of whether the internal
  transactions fetcher is enabled: they are the only evidence that the balance
  changes of a block are all known.

  A missing block range `[to_number, from_number]` overlaps the blocks between
  the rows either when its upper bound is among them, or when it starts among
  them and ends at or above the row. Both cases are probed through the
  `from_number` index with bounds on both sides. The second probe looks only at
  the lowest range at or above the row, which is enough because the ranges do
  not overlap.

  The caller is responsible for passing only the blocks at and below which
  every block is either fully imported or recorded as missing: head blocks are
  imported concurrently and out of order, and a block that is still being
  imported has neither coin balances, nor a pending block operation, nor
  necessarily a missing block range yet. See
  `min_block_number_without_miner_coin_balance/3` and
  `Indexer.Fetcher.CoinBalance.Compactor`.

  ## Parameters
  - `from_block_number`: the lowest block number of the range, inclusive.
  - `to_block_number`: the highest block number of the range, inclusive.
  - `options`: `:timeout` of the statement, `:infinity` by default.

  ## Returns
  - The number of the deleted rows.
  """
  @spec delete_unchanged(Block.block_number(), Block.block_number(), keyword()) :: non_neg_integer()
  def delete_unchanged(from_block_number, to_block_number, options \\ [])
      when is_integer(from_block_number) and is_integer(to_block_number) do
    # The statement is a literal: the block numbers are passed as parameters.
    # Enforce CoinBalance ShareLocks order (see docs: sharelocks.md)
    %{num_rows: deleted_count} =
      Repo.query!(
        """
        WITH pending_transactions AS MATERIALIZED (
          SELECT min(t.block_number) AS min_block_number
          FROM pending_transaction_operations AS pto
          INNER JOIN transactions AS t ON t.hash = pto.transaction_hash
        ),
        unchanged AS (
          SELECT cb.address_hash, cb.block_number
          FROM address_coin_balances AS cb
          CROSS JOIN LATERAL (
            SELECT p.block_number, p.value
            FROM address_coin_balances AS p
            WHERE p.address_hash = cb.address_hash AND p.block_number < cb.block_number
            ORDER BY p.block_number DESC
            LIMIT 1
          ) AS previous
          WHERE cb.block_number BETWEEN $1 AND $2
            AND cb.value IS NOT NULL
            AND previous.value = cb.value
            AND EXISTS (
              SELECT 1 FROM address_coin_balances AS following
              WHERE following.address_hash = cb.address_hash AND following.block_number > cb.block_number
            )
            AND NOT COALESCE((
              SELECT pending_transactions.min_block_number < cb.block_number FROM pending_transactions
            ), FALSE)
            AND NOT EXISTS (
              SELECT 1 FROM missing_block_ranges AS mbr
              WHERE mbr.from_number > previous.block_number AND mbr.from_number < cb.block_number
            )
            AND NOT COALESCE((
              SELECT mbr.to_number < cb.block_number FROM missing_block_ranges AS mbr
              WHERE mbr.from_number >= cb.block_number
              ORDER BY mbr.from_number ASC
              LIMIT 1
            ), FALSE)
            AND NOT EXISTS (
              SELECT 1 FROM pending_block_operations AS pbo
              WHERE pbo.block_number > previous.block_number AND pbo.block_number < cb.block_number
            )
          ORDER BY cb.address_hash ASC, cb.block_number ASC
          FOR UPDATE OF cb
        )
        DELETE FROM address_coin_balances AS cb
        USING unchanged
        WHERE cb.address_hash = unchanged.address_hash AND cb.block_number = unchanged.block_number
        """,
        [from_block_number, to_block_number],
        timeout: Keyword.get(options, :timeout, :infinity)
      )

    deleted_count
  end

  @doc """
  Retrieves paginated coin balance records for a given address hash with timestamp interpolation.

  Fetches coin balance history for an address, applying pagination and performing
  timestamp calculations for blocks. Returns an empty list immediately when the
  paging key is `{0}`, avoiding unnecessary database queries.

  ## Parameters
  - `address_hash`: `Hash.Address.t()` - The address hash to fetch coin balances for.
  - `options`: keyword list with paging and API mode options.

  ## Returns
  - `[t()]` - List of coin balance records sorted by block number in descending
    order, with interpolated timestamps, or empty list if paging key is `{0}` or
    no balances exist.
  """
  @spec address_hash_to_coin_balances(Hash.Address.t(), [Chain.paging_options() | Chain.api?()]) :: [t()]
  def address_hash_to_coin_balances(address_hash, options) do
    paging_options = Keyword.get(options, :paging_options, PagingOptions.default_paging_options())

    case paging_options do
      %PagingOptions{key: {0}} ->
        []

      _ ->
        address_hash_to_coin_balances_internal(address_hash, options, paging_options)
    end
  end

  defp address_hash_to_coin_balances_internal(address_hash, options, paging_options) do
    balances_raw =
      address_hash
      |> fetch_coin_balances(paging_options)
      |> Chain.select_repo(options).all()
      |> preload_transactions(options)

    if Enum.empty?(balances_raw) do
      balances_raw
    else
      balances_raw_filtered =
        balances_raw
        |> Enum.filter(fn balance -> balance.value end)

      min_block_number =
        balances_raw_filtered
        |> Enum.min_by(fn balance -> balance.block_number end, fn -> %{} end)
        |> Map.get(:block_number)

      max_block_number =
        balances_raw_filtered
        |> Enum.max_by(fn balance -> balance.block_number end, fn -> %{} end)
        |> Map.get(:block_number)

      min_block_timestamp = find_block_timestamp(min_block_number, options)
      max_block_timestamp = find_block_timestamp(max_block_number, options)

      min_block_unix_timestamp =
        min_block_timestamp
        |> Timex.to_unix()

      max_block_unix_timestamp =
        max_block_timestamp
        |> Timex.to_unix()

      blocks_delta = max_block_number - min_block_number

      balances_with_dates =
        if blocks_delta > 0 do
          add_block_timestamp_to_balances(
            balances_raw_filtered,
            min_block_number,
            min_block_unix_timestamp,
            max_block_unix_timestamp,
            blocks_delta
          )
        else
          add_min_block_timestamp_to_balances(balances_raw_filtered, min_block_unix_timestamp)
        end

      balances_with_dates
      |> Enum.sort(fn balance1, balance2 -> balance1.block_number >= balance2.block_number end)
    end
  end

  # Here we fetch from DB one transaction per one coin balance. It's much more faster than LEFT OUTER JOIN which was before.
  defp preload_transactions(balances, options) do
    tasks =
      Enum.map(balances, fn balance ->
        Task.async(fn -> preload_transactions_task(balance, options) end)
      end)

    tasks
    |> Task.yield_many(120_000)
    |> Enum.zip(balances)
    |> Enum.map(fn {{task, res}, balance} ->
      case res do
        {:ok, hash} ->
          put_transaction_hash(hash, balance)

        {:exit, _reason} ->
          balance

        nil ->
          Task.shutdown(task, :brutal_kill)
          balance
      end
    end)
  end

  defp preload_transactions_task(balance, options) do
    transaction_hash =
      balance
      |> preload_transaction_query()
      |> Chain.select_repo(options).one()

    if is_nil(transaction_hash) do
      if chain_type() == :arc do
        balance
        |> preload_arc_native_token_transfer_query()
        |> Chain.select_repo(options).one()
      else
        balance
        |> preload_internal_transaction_query()
        |> Chain.select_repo(options).one()
      end
    else
      transaction_hash
    end
  end

  # On Arc, native-coin movement is emitted via EIP-7708 / NativeCoin* logs that
  # don't show up in transaction `value` or internal transactions; the indexer
  # normalizes them into `TokenTransfer` rows under the synthetic native token.
  defp preload_arc_native_token_transfer_query(balance) do
    {:ok, native_token_address_hash} = Chain.string_to_address_hash(arc_native_token_address())

    TokenTransfer
    |> where(
      [tt],
      tt.block_number == ^balance.block_number and
        tt.token_contract_address_hash == ^native_token_address_hash and
        (tt.from_address_hash == ^balance.address_hash or tt.to_address_hash == ^balance.address_hash)
    )
    |> select([tt], tt.transaction_hash)
    |> limit(1)
  end

  defp preload_transaction_query(balance) do
    Transaction
    |> where(
      [transaction],
      transaction.block_number == ^balance.block_number and
        (transaction.value > ^0 or (transaction.gas_price > ^0 and transaction.gas_used > ^0)) and
        (transaction.to_address_hash == ^balance.address_hash or
           transaction.from_address_hash == ^balance.address_hash)
    )
    |> select([transaction], transaction.hash)
    |> limit(1)
  end

  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp preload_internal_transaction_query(balance) do
    InternalTransaction
    |> InternalTransaction.join_transaction_query()
    |> InternalTransaction.join_address_mapping_query(:from_address)
    |> InternalTransaction.join_address_mapping_query(:to_address)
    |> InternalTransaction.join_address_mapping_query(:created_contract_address)
    |> where(
      [internal_transaction],
      internal_transaction.block_number == ^balance.block_number and
        internal_transaction.type in ~w(call create create2 selfdestruct)a and
        (is_nil(coalesce(type(internal_transaction.call_type_enum, :string), internal_transaction.call_type)) or
           coalesce(type(internal_transaction.call_type_enum, :string), internal_transaction.call_type) == ^"call") and
        internal_transaction.value > ^0 and is_nil(internal_transaction.error_id) and
        (as(:to_address_mapping).address_hash == ^balance.address_hash or
           as(:from_address_mapping).address_hash == ^balance.address_hash or
           as(:created_contract_address_mapping).address_hash == ^balance.address_hash)
    )
    |> select([_internal_transaction, transaction], transaction.hash)
    |> limit(1)
  end

  defp put_transaction_hash(hash, %CoinBalance{} = coin_balance),
    do: if(hash, do: %CoinBalance{coin_balance | transaction_hash: hash}, else: coin_balance)

  defp add_block_timestamp_to_balances(
         balances_raw_filtered,
         min_block_number,
         min_block_unix_timestamp,
         max_block_unix_timestamp,
         blocks_delta
       ) do
    balances_raw_filtered
    |> Enum.map(fn balance ->
      date =
        trunc(
          min_block_unix_timestamp +
            (balance.block_number - min_block_number) * (max_block_unix_timestamp - min_block_unix_timestamp) /
              blocks_delta
        )

      add_date_to_balance(balance, date)
    end)
  end

  defp add_min_block_timestamp_to_balances(balances_raw_filtered, min_block_unix_timestamp) do
    balances_raw_filtered
    |> Enum.map(fn balance ->
      date = min_block_unix_timestamp

      add_date_to_balance(balance, date)
    end)
  end

  defp add_date_to_balance(balance, date) do
    formatted_date = Timex.from_unix(date)
    %{balance | block_timestamp: formatted_date}
  end

  defp page_coin_balances(query, %PagingOptions{key: nil}), do: query

  defp page_coin_balances(query, %PagingOptions{key: {block_number}}) do
    where(query, [coin_balance], coin_balance.block_number < ^block_number)
  end

  defp find_block_timestamp(number, options) do
    Block
    |> where([block], block.number == ^number)
    |> select([block], block.timestamp)
    |> limit(1)
    |> Chain.select_repo(options).one()
  end

  defp fetch_coin_balance(address_hash, block_number) do
    latest_balances_query =
      from(
        cb in CoinBalance,
        where: cb.address_hash == ^address_hash,
        where: cb.block_number <= ^block_number,
        order_by: [desc: :block_number],
        limit: ^2
      )

    coin_balance_subquery =
      from(
        cb in subquery(latest_balances_query),
        inner_join: b in Block,
        on: cb.block_number == b.number,
        select_merge: %{block_timestamp: b.timestamp}
      )

    from(
      cb in subquery(coin_balance_subquery),
      limit: ^1,
      order_by: [desc: :block_number],
      select_merge: %{delta: fragment("value - coalesce(lag(value, 1) over (order by block_number), 0)")}
    )
  end

  @doc """
  Builds a query returning up to `page_size` coin balance changes (rows whose
  `delta` against the previous fetched balance is non-zero) for `address_hash`,
  newest first, starting below the paging key.

  The paging key is applied in the same query that computes `delta`, so it
  filters rows before the window function runs. Each row's `delta` depends only
  on older rows, so the result is the same as filtering afterwards, but a
  condition outside the subquery cannot be pushed below the window function and
  every next page would rescan the address history from the latest block.
  """
  @spec fetch_coin_balances(Hash.Address.t(), PagingOptions.t()) :: Ecto.Query.t()
  def fetch_coin_balances(address_hash, %PagingOptions{page_size: page_size} = paging_options) do
    base_query =
      from(
        cb in CoinBalance,
        where: cb.address_hash == ^address_hash,
        where: not is_nil(cb.value),
        order_by: [desc: :block_number],
        select_merge: %{
          delta: fragment("? - coalesce(lead(?, 1) over (order by ? desc), 0)", cb.value, cb.value, cb.block_number)
        }
      )

    query = page_coin_balances(base_query, paging_options)

    from(balance in subquery(query),
      where: balance.delta != 0,
      order_by: [desc: balance.block_number],
      limit: ^page_size,
      select_merge: %{
        transaction_hash: nil
      }
    )
  end

  @doc false
  def balances_by_day(address_hash, block_timestamp \\ nil) do
    days_to_consider =
      Application.get_env(:block_scout_web, BlockScoutWeb.Chain.Address.CoinBalance)[:coin_balance_history_days]

    CoinBalance
    |> join(:inner, [cb], block in Block, on: cb.block_number == block.number)
    |> where([cb], cb.address_hash == ^address_hash)
    |> limit_time_interval(days_to_consider, block_timestamp)
    |> group_by([cb, block], fragment("date_trunc('day', ?)", block.timestamp))
    |> order_by([cb, block], fragment("date_trunc('day', ?)", block.timestamp))
    |> select([cb, block], %{date: type(fragment("date_trunc('day', ?)", block.timestamp), :date), value: max(cb.value)})
  end

  defp limit_time_interval(query, days_to_consider, nil) do
    query
    |> where(
      [cb, block],
      block.timestamp >=
        fragment("date_trunc('day', now() - CAST(? AS INTERVAL))", ^%Postgrex.Interval{days: days_to_consider})
    )
  end

  defp limit_time_interval(query, days_to_consider, %{timestamp: timestamp}) do
    query
    |> where(
      [cb, block],
      block.timestamp >=
        fragment(
          "(? AT TIME ZONE ?) - CAST(? AS INTERVAL)",
          ^timestamp,
          ^"Etc/UTC",
          ^%Postgrex.Interval{days: days_to_consider}
        )
    )
  end

  defp add_coin_balances_fetcher_limit(query, false), do: query

  defp add_coin_balances_fetcher_limit(query, true) do
    coin_balances_fetcher_limit = Application.get_env(:indexer, :coin_balances_fetcher_init_limit)

    limit(query, ^coin_balances_fetcher_limit)
  end
end
