# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.UserOperationHelper do
  @moduledoc """
  Sets up user operations in the tests. The `user_operations` table belongs to
  the `user-ops-indexer` microservice, so the migrations don't create it.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]
  import Explorer.Factory, only: [insert: 2]

  alias Explorer.Chain.{Transaction, UserOperation}
  alias Explorer.MicroserviceInterfaces.AccountAbstraction
  alias Explorer.Repo

  @doc """
  Creates the table within the transaction of the test and enables the
  microservice. To be used as an ExUnit setup function.
  """
  @spec setup_user_operations(map()) :: :ok
  def setup_user_operations(_context) do
    Repo.query!("""
    CREATE TABLE user_operations (
      hash bytea PRIMARY KEY,
      sender bytea NOT NULL,
      entry_point bytea NOT NULL,
      entry_point_version text NOT NULL,
      call_data bytea NOT NULL,
      transaction_hash bytea NOT NULL,
      block_number int NOT NULL,
      block_hash bytea NOT NULL,
      bundle_index int NOT NULL,
      index int NOT NULL,
      user_logs_start_index int NOT NULL,
      user_logs_count int NOT NULL,
      status bool NOT NULL,
      gas_price numeric(100) NOT NULL,
      gas_used numeric(100) NOT NULL,
      inserted_at timestamp NOT NULL,
      updated_at timestamp NOT NULL
    )
    """)

    initial_config = Application.get_env(:explorer, AccountAbstraction)
    on_exit(fn -> Application.put_env(:explorer, AccountAbstraction, initial_config || []) end)
    put_account_abstraction_config(enabled: true, service_url: "http://localhost:8050")
  end

  @doc """
  Merges the given values into the config of the microservice.
  """
  @spec put_account_abstraction_config(keyword()) :: :ok
  def put_account_abstraction_config(config) do
    initial_config = Application.get_env(:explorer, AccountAbstraction) || []
    Application.put_env(:explorer, AccountAbstraction, Keyword.merge(initial_config, config))
  end

  @doc """
  Makes each read of the table, which must not be empty, take at least three
  seconds. A lock can't be used for that: the table exists only within the
  transaction of the test.
  """
  @spec slow_down_user_operations() :: :ok
  def slow_down_user_operations do
    Repo.query!("ALTER TABLE user_operations RENAME TO user_operations_table")

    Repo.query!(
      "CREATE VIEW user_operations AS SELECT user_operations_table.* FROM user_operations_table, pg_sleep(3) AS sleep"
    )

    :ok
  end

  @doc """
  Inserts a user operation executed in the given transaction.
  """
  @spec insert_user_operation(Transaction.t(), keyword()) :: UserOperation.t()
  def insert_user_operation(%Transaction{} = transaction, attrs) do
    insert(
      :user_operation,
      Keyword.merge(
        [
          transaction_hash: transaction.hash,
          block_hash: transaction.block_hash,
          block_number: transaction.block_number
        ],
        attrs
      )
    )
  end
end
