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
  alias Explorer.Chain.{Address, Hash, Transaction}
  alias Explorer.Repo.StatementTimeout
  alias Explorer.Utility.Microservice

  @default_statement_timeout :timer.seconds(2)

  @type api? :: {:api?, true | false}

  @typedoc """
  * `hash` - the hash of User operation.
  * `block_number` - the block number, where user operation happened.
  * `block_hash` - the block hash, where user operation happened.
  * `sender` - the account the user operation is sent from.
  * `entry_point` - the EntryPoint contract that executed the user operation.
  * `entry_point_version` - the version of the EntryPoint contract, such as `v0.7`.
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
  """
  @spec hash_to_user_operation(Hash.Full.t(), [api?]) ::
          {:ok, __MODULE__.t()} | {:error, :not_found}
  def hash_to_user_operation(%Hash{byte_count: unquote(Hash.Full.byte_count())} = hash, options \\ [])
      when is_list(options) do
    __MODULE__
    |> where(hash: ^hash)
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
  Checks whether the address has sent user operations. Returns `false` when the
  microservice is disabled.
  """
  @spec sender?(Hash.Address.t(), [api?]) :: boolean()
  def sender?(address_hash, options \\ []) do
    enabled?() and __MODULE__ |> where(sender: ^address_hash) |> Chain.select_repo(options).exists?()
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
  - `:statement_timeout` - the timeout of the query in milliseconds, 2 seconds by
    default. The table has no index for this order, so all the user operations
    of the sender are read, and a sender with tens of thousands of them doesn't
    fit in the timeout.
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
    query = sender_query(address_hash, options)

    options
    |> Chain.select_repo()
    |> StatementTimeout.run(statement_timeout, & &1.all(query))
  end

  defp sender_query(address_hash, options) do
    # `OFFSET 0` makes the database find the user operations of the sender first.
    # Without it, the database may walk the index by the block number through the
    # user operations of all the senders.
    sender_operations =
      __MODULE__
      |> where([operation], operation.sender == ^address_hash)
      |> where(^block_condition(options))
      |> offset(0)

    query =
      from(
        operation in subquery(sender_operations),
        inner_join: transaction in Transaction,
        on: transaction.hash == operation.transaction_hash and transaction.block_hash == operation.block_hash,
        where: transaction.block_consensus == true and transaction.from_address_hash != ^address_hash,
        order_by: [
          desc: operation.block_number,
          desc: transaction.index,
          desc: operation.bundle_index,
          desc: operation.index
        ],
        select_merge: %{transaction_index: transaction.index, timestamp: transaction.block_timestamp}
      )

    case options[:limit] do
      nil -> query
      limit -> limit(query, ^limit)
    end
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
