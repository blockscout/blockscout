# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.PendingOperationsHelper do
  @moduledoc false

  import Ecto.Query

  alias Explorer.Chain.{Block, Hash, PendingBlockOperation, PendingTransactionOperation, Transaction}
  alias Explorer.Chain.Cache.BlockNumber
  alias Explorer.{Helper, Repo}
  alias Indexer.Fetcher.InternalTransaction, as: InternalTransactionFetcher

  defp transactions_batch_size,
    do:
      Application.get_env(:explorer, Explorer.Chain.PendingOperationsHelper)[:transactions_batch_size] ||
        1000

  defp blocks_batch_size,
    do: Application.get_env(:explorer, Explorer.Chain.PendingOperationsHelper)[:blocks_batch_size] || 10

  defp pending_head_tolerance,
    do:
      Application.get_env(:explorer, Explorer.Chain.PendingOperationsHelper)[
        :internal_transactions_pending_head_tolerance
      ] || 0

  @doc """
  Returns the upper bound of the block range to check for pending internal transactions,
  ignoring pending blocks at the chain head for ranges reaching the head.

  Internal transactions are fetched asynchronously, so on chains with a short block time the
  most recent blocks are practically always pending. When the requested range reaches the
  chain head (`max_block_number` is `nil` or at or above the head), the last
  `internal_transactions_pending_head_tolerance` blocks are therefore cut off the range;
  otherwise every such request would permanently report pending internal transactions. A
  `max_block_number` below the head is returned unchanged, because the requested range is
  then really bounded and the response really is incomplete. With the tolerance set to `0`
  the bound is always returned unchanged.
  """
  @spec head_tolerant_max_block_number(non_neg_integer() | nil) :: non_neg_integer() | nil
  def head_tolerant_max_block_number(max_block_number) do
    tolerance = pending_head_tolerance()

    if tolerance == 0 do
      max_block_number
    else
      head_block_number = BlockNumber.get_max()

      if is_nil(max_block_number) or max_block_number >= head_block_number do
        max(head_block_number - tolerance, 0)
      else
        max_block_number
      end
    end
  end

  def pending_operations_type do
    if Application.get_env(:explorer, :json_rpc_named_arguments)[:variant] in [
         EthereumJSONRPC.Geth,
         EthereumJSONRPC.Anvil
       ] and
         !Application.get_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth)[:block_traceable?],
       do: "transactions",
       else: "blocks"
  end

  @doc """
  Deletes all entities from `PendingTransactionOperation` related to provided `transaction_hashes`.
  """
  @spec delete_related_transaction_operations([Hash.Full.t()]) :: {non_neg_integer(), nil}
  def delete_related_transaction_operations(transaction_hashes) do
    pending_operations_query =
      from(
        pto in PendingTransactionOperation,
        where: pto.transaction_hash in ^transaction_hashes,
        order_by: [asc: :transaction_hash],
        lock: "FOR UPDATE"
      )

    Repo.delete_all(
      from(
        pto in PendingTransactionOperation,
        join: s in subquery(pending_operations_query),
        on: pto.transaction_hash == s.transaction_hash
      )
    )
  end

  def actual_entity do
    case pending_operations_type() do
      "blocks" -> PendingBlockOperation
      "transactions" -> PendingTransactionOperation
    end
  end

  def maybe_transfuse_data do
    case {pending_operations_type(), data_exists?(PendingBlockOperation), data_exists?(PendingTransactionOperation)} do
      {"blocks", _blocks_data_exists?, true} -> do_transfuse(&from_transactions_to_blocks_function/0)
      {"transactions", true, _transactions_data_exists?} -> do_transfuse(&from_blocks_to_transactions_function/0)
      {_entity, _blocks_data_exists?, _transactions_data_exists?} -> :ok
    end
  end

  defp data_exists?(entity) do
    entity
    |> select([_], 1)
    |> limit(1)
    |> Repo.one()
    |> is_nil()
    |> Kernel.not()
  end

  defp do_transfuse(transfuse_function) do
    case Repo.transaction(transfuse_function) do
      {:ok, :finish} ->
        :ok

      {:ok, {:continue, {block_numbers, transactions}}} ->
        async_fetch_internal_transactions(block_numbers, transactions)
        do_transfuse(transfuse_function)
    end
  end

  @spec async_fetch_internal_transactions([Block.block_number()], [map()]) :: :ok
  defp async_fetch_internal_transactions(block_numbers, transactions) do
    if is_nil(Process.whereis(InternalTransactionFetcher)) do
      :ok
    else
      InternalTransactionFetcher.async_fetch(block_numbers, transactions, false)
    end
  end

  # Moves a batch of pending transaction operations into pending block operations.
  #
  # Every batch is bounded by `transactions_batch_size` rows of `pending_transaction_operations`
  # and touches only those rows: pending block operations are derived from them and then exactly
  # those rows are deleted by primary key. Operations whose transaction has no block yet
  # (`block_hash IS NULL`) produce no pending block operation and are simply dropped, the pending
  # block operation will be created when the block is imported.
  defp from_transactions_to_blocks_function do
    batch_size = transactions_batch_size()

    batch_query =
      from(
        pto in PendingTransactionOperation,
        join: t in assoc(pto, :transaction),
        select: %{
          transaction_hash: pto.transaction_hash,
          block_hash: t.block_hash,
          block_number: t.block_number,
          priority: pto.priority
        },
        limit: ^batch_size
      )

    case Repo.all(batch_query) do
      [] ->
        :finish

      batch ->
        pbo_params =
          batch
          |> Enum.reject(&is_nil(&1.block_hash))
          |> Enum.group_by(& &1.block_hash)
          |> Enum.map(fn {block_hash, [%{block_number: block_number} | _] = rows} ->
            %{block_hash: block_hash, block_number: block_number, priority: Enum.find_value(rows, & &1.priority)}
          end)
          |> Helper.add_timestamps()

        Repo.insert_all(PendingBlockOperation, pbo_params,
          on_conflict: default_pbo_on_conflict(),
          conflict_target: [:block_hash]
        )

        transaction_hashes = Enum.map(batch, & &1.transaction_hash)

        PendingTransactionOperation
        |> where([pto], pto.transaction_hash in ^transaction_hashes)
        |> Repo.delete_all()

        {:continue, {pbo_params |> Enum.map(& &1.block_number) |> Enum.uniq(), []}}
    end
  end

  defp from_blocks_to_transactions_function do
    from_blocks_to_transactions_function(blocks_batch_size())
  end

  defp from_blocks_to_transactions_function(blocks_batch_size) do
    pbo_block_numbers_query =
      PendingBlockOperation
      |> limit(^blocks_batch_size)
      |> select([pbo], pbo.block_number)

    case Repo.all(pbo_block_numbers_query) do
      [] ->
        :finish

      pbo_block_numbers ->
        transactions =
          Transaction
          |> where([t], t.block_number in ^pbo_block_numbers)
          |> select([t], %{block_number: t.block_number, hash: t.hash, index: t.index, type: t.type})
          |> Repo.all()
          |> Transaction.filter_non_traceable_transactions()

        pto_params =
          transactions
          |> Enum.map(&%{transaction_hash: &1.hash})
          |> Helper.add_timestamps()

        case insert_pending_transaction_operations(pto_params) do
          :ok ->
            delete_pending_block_operations(pbo_block_numbers)

            {:continue, {[], transactions}}

          {:error, :too_many_parameters} when blocks_batch_size > 1 ->
            from_blocks_to_transactions_function(max(div(blocks_batch_size, 2), 1))

          {:error, :too_many_parameters} ->
            Repo.safe_insert_all(PendingTransactionOperation, pto_params, on_conflict: :nothing)
            delete_pending_block_operations(pbo_block_numbers)

            {:continue, {[], transactions}}
        end
    end
  end

  defp insert_pending_transaction_operations([]), do: :ok

  defp insert_pending_transaction_operations(pto_params) do
    Repo.insert_all(PendingTransactionOperation, pto_params, on_conflict: :nothing)
    :ok
  rescue
    error in Postgrex.QueryError ->
      if too_many_parameters_error?(error) do
        {:error, :too_many_parameters}
      else
        reraise error, __STACKTRACE__
      end
  end

  defp delete_pending_block_operations(pbo_block_numbers) do
    PendingBlockOperation
    |> where([pbo], pbo.block_number in ^pbo_block_numbers)
    |> Repo.delete_all()
  end

  defp too_many_parameters_error?(%Postgrex.QueryError{message: message}) when is_binary(message) do
    Regex.match?(~r/postgresql protocol can not handle \d+ parameters, the maximum is \d+/i, message)
  end

  defp too_many_parameters_error?(_), do: false

  @doc """
  Generates a query to find pending block operations that match any of the given block hashes.

  ## Parameters

    - `block_hashes`: A list of block hashes to filter the pending block operations.

  ## Returns

    - An Ecto query that can be executed to retrieve the matching pending block operations.
  """
  @spec block_hash_in_query([Hash.Full.t()]) :: Ecto.Query.t()
  def block_hash_in_query(block_hashes) do
    from(
      pending_ops in PendingBlockOperation,
      where: pending_ops.block_hash in ^block_hashes
    )
  end

  @doc """
  Generates a query to find pending block operations that match any of the given block numbers.
  """
  @spec block_number_in_query([non_neg_integer()]) :: Ecto.Query.t()
  def block_number_in_query(block_numbers) do
    from(
      pending_ops in PendingBlockOperation,
      where: pending_ops.block_number in ^block_numbers
    )
  end

  @doc """
  Generates a query to find pending transaction operations that match any of the given transaction hashes.
  """
  @spec transaction_hash_in_query([Hash.Full.t()]) :: Ecto.Query.t()
  def transaction_hash_in_query(transaction_hashes) do
    from(
      pending_ops in PendingTransactionOperation,
      where: pending_ops.transaction_hash in ^transaction_hashes
    )
  end

  @doc """
  Checks if a block with the given hash is pending.
  A block is considered pending if there exists a corresponding entry in the `PendingBlockOperation` table.
  """
  @spec block_pending?(Hash.Full.t()) :: boolean()
  def block_pending?(block_hash) do
    [block_hash]
    |> block_hash_in_query()
    |> Repo.exists?()
  end

  @doc """
  Checks if at least one block number from the provided list is pending.
  """
  @spec block_numbers_pending?([non_neg_integer()]) :: boolean()
  def block_numbers_pending?([]), do: false

  def block_numbers_pending?(block_numbers) do
    block_numbers
    |> block_number_in_query()
    |> Repo.exists?()
  end

  @doc """
  Checks if at least one transaction hash from the provided list is pending.
  """
  @spec transaction_hashes_pending?([Hash.Full.t()]) :: boolean()
  def transaction_hashes_pending?([]), do: false

  def transaction_hashes_pending?(transaction_hashes) do
    transaction_hashes
    |> transaction_hash_in_query()
    |> Repo.exists?()
  end

  # Generates a query to find pending block operations within a specified range of block numbers.
  @spec block_range_in_query(non_neg_integer() | nil, non_neg_integer() | nil) :: Ecto.Query.t()
  defp block_range_in_query(min_block_number, max_block_number)
       when is_integer(min_block_number) and is_integer(max_block_number) do
    from(
      pending_ops in PendingBlockOperation,
      where: pending_ops.block_number >= ^min_block_number and pending_ops.block_number <= ^max_block_number
    )
  end

  defp block_range_in_query(min_block_number, max_block_number)
       when is_nil(min_block_number) and is_nil(max_block_number) do
    from(pending_ops in PendingBlockOperation)
  end

  defp block_range_in_query(min_block_number, max_block_number) when is_nil(min_block_number) do
    from(
      pending_ops in PendingBlockOperation,
      where: pending_ops.block_number <= ^max_block_number
    )
  end

  defp block_range_in_query(min_block_number, max_block_number) when is_nil(max_block_number) do
    from(
      pending_ops in PendingBlockOperation,
      where: pending_ops.block_number >= ^min_block_number
    )
  end

  @spec transaction_block_range_in_query(non_neg_integer() | nil, non_neg_integer() | nil) :: Ecto.Query.t()
  defp transaction_block_range_in_query(min_block_number, max_block_number)
       when is_integer(min_block_number) and is_integer(max_block_number) do
    from(
      pending_ops in PendingTransactionOperation,
      join: t in assoc(pending_ops, :transaction),
      where: t.block_number >= ^min_block_number and t.block_number <= ^max_block_number
    )
  end

  defp transaction_block_range_in_query(min_block_number, max_block_number)
       when is_nil(min_block_number) and is_nil(max_block_number) do
    from(pending_ops in PendingTransactionOperation)
  end

  defp transaction_block_range_in_query(min_block_number, max_block_number) when is_nil(min_block_number) do
    from(
      pending_ops in PendingTransactionOperation,
      join: t in assoc(pending_ops, :transaction),
      where: t.block_number <= ^max_block_number
    )
  end

  defp transaction_block_range_in_query(min_block_number, max_block_number) when is_nil(max_block_number) do
    from(
      pending_ops in PendingTransactionOperation,
      join: t in assoc(pending_ops, :transaction),
      where: t.block_number >= ^min_block_number
    )
  end

  @doc """
  Checks if there are any pending blocks within the specified range of block numbers.
  A block is considered pending if there exists a corresponding entry in the `PendingBlockOperation`
  table.
  """
  @spec blocks_pending?(non_neg_integer() | nil, non_neg_integer() | nil) :: boolean()
  def blocks_pending?(min_block_number, max_block_number) do
    min_block_number
    |> block_range_in_query(max_block_number)
    |> Repo.exists?()
  end

  @doc """
    Inserts pending operations for the given block numbers.
  """
  @spec insert_pending_operations([integer()], integer() | nil) :: {[integer()], [Explorer.Chain.Transaction.t()]}
  def insert_pending_operations(block_numbers, priority \\ nil) do
    case pending_operations_type() do
      "transactions" ->
        default_on_conflict = default_pto_on_conflict()
        transactions = Transaction.get_transactions_of_block_numbers(block_numbers)

        pto_params =
          transactions
          |> Transaction.filter_non_traceable_transactions()
          |> Enum.map(&%{transaction_hash: &1.hash, priority: priority})
          |> Helper.add_timestamps()

        Repo.insert_all(PendingTransactionOperation, pto_params,
          on_conflict: default_on_conflict,
          conflict_target: [:transaction_hash]
        )

        {[], transactions}

      "blocks" ->
        default_on_conflict = default_pbo_on_conflict()

        pbo_params =
          Block
          |> where([b], b.number in ^block_numbers)
          |> where([b], b.consensus == true)
          |> select([b], %{block_hash: b.hash, block_number: b.number})
          |> Repo.all()
          |> add_priority(priority)
          |> Helper.add_timestamps()

        {_total, inserted} =
          Repo.insert_all(PendingBlockOperation, pbo_params,
            on_conflict: default_on_conflict,
            conflict_target: [:block_hash],
            returning: [:block_number]
          )

        {Enum.map(inserted, & &1.block_number), []}
    end
  end

  defp default_pbo_on_conflict do
    from(
      pending_block_operation in PendingBlockOperation,
      update: [
        set: [
          priority: fragment("EXCLUDED.priority"),
          inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", pending_block_operation.inserted_at),
          updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", pending_block_operation.updated_at)
        ]
      ],
      where: is_nil(pending_block_operation.priority) and fragment("EXCLUDED.priority IS NOT NULL")
    )
  end

  defp default_pto_on_conflict do
    from(
      pending_transaction_operation in PendingTransactionOperation,
      update: [
        set: [
          priority: fragment("EXCLUDED.priority"),
          inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", pending_transaction_operation.inserted_at),
          updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", pending_transaction_operation.updated_at)
        ]
      ],
      where: is_nil(pending_transaction_operation.priority) and fragment("EXCLUDED.priority IS NOT NULL")
    )
  end

  defp add_priority(params, priority) do
    Enum.map(params, &Map.merge(&1, %{priority: priority}))
  end

  @doc """
  Checks if there are any pending transactions within the specified block range.
  """
  @spec transactions_pending_in_block_range?(non_neg_integer() | nil, non_neg_integer() | nil) :: boolean()
  def transactions_pending_in_block_range?(min_block_number, max_block_number) do
    min_block_number
    |> transaction_block_range_in_query(max_block_number)
    |> Repo.exists?()
  end

  @doc """
  Checks if there are any pending block or transaction operations within the specified block range.
  """
  @spec pending_operations_in_block_range?(non_neg_integer() | nil, non_neg_integer() | nil) :: boolean()
  def pending_operations_in_block_range?(min_block_number, max_block_number) do
    blocks_pending?(min_block_number, max_block_number) ||
      transactions_pending_in_block_range?(min_block_number, max_block_number)
  end

  @doc """
  Checks if there are any pending block or transaction operations in the system.
  """
  @spec any_pending_operations?() :: boolean()
  def any_pending_operations? do
    Repo.exists?(PendingBlockOperation) || Repo.exists?(PendingTransactionOperation)
  end

  @doc """
  Checks if there are pending operations for any of the provided block numbers or transaction hashes.
  """
  @spec pending_operations_for_blocks_or_transactions?([non_neg_integer()], [Hash.Full.t()]) :: boolean()
  def pending_operations_for_blocks_or_transactions?(block_numbers, transaction_hashes) do
    block_numbers_pending?(block_numbers) || transaction_hashes_pending?(transaction_hashes)
  end

  @doc """
  Checks if there are pending operations in a block-number range or among provided transaction hashes.
  """
  @spec pending_operations_for_block_range_or_transactions?(
          non_neg_integer() | nil,
          non_neg_integer() | nil,
          [Hash.Full.t()]
        ) :: boolean()
  def pending_operations_for_block_range_or_transactions?(min_block_number, max_block_number, transaction_hashes) do
    pending_operations_in_block_range?(min_block_number, max_block_number) ||
      transaction_hashes_pending?(transaction_hashes)
  end

  @doc """
  Checks if there are pending operations for a single transaction scope.
  """
  @spec pending_operations_for_transaction?(Hash.Full.t(), non_neg_integer() | nil) :: boolean()
  def pending_operations_for_transaction?(transaction_hash, block_number \\ nil) do
    transaction_hashes_pending?([transaction_hash]) ||
      if(is_nil(block_number), do: false, else: blocks_pending?(block_number, block_number))
  end
end
