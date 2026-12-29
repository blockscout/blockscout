# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.ConfigController do
  use BlockScoutWeb, :controller
  use OpenApiSpex.ControllerSpecs

  use Utils.RuntimeEnvHelper,
    chain_type: [:explorer, :chain_type],
    chain_identity: [:explorer, :chain_identity]

  alias BlockScoutWeb.Notifiers.TransactionFeed
  alias Explorer.Chain.CsvExport.Helper, as: CsvHelper
  alias Explorer.Chain.SmartContract
  alias Explorer.Migrator.MigrationStatus
  alias OpenApiSpex.Schema

  plug(OpenApiSpex.Plug.CastAndValidate, json_render_error_v2: true)

  tags(["config"])

  operation :backend,
    summary: "Get backend environment configuration",
    description: "Returns non-secret backend environment variables in the snake case (e.g., chain_type).",
    parameters: base_params(),
    responses: [
      ok:
        {"Backend environment configuration.", "application/json",
         %Schema{
           type: :object,
           properties: %{
             chain_type: %Schema{type: :string, nullable: true},
             openapi_spec_folder_name: %Schema{type: :string, nullable: true},
             transaction_broadcast_type: %Schema{
               type: :string,
               enum: ["count", "transaction"],
               description:
                 "What the instance pushes about new transactions over websocket: `count` - only their number " <>
                   "(`transactions:new_transaction` and `transactions:new_pending_transaction` topics), " <>
                   "`transaction` - also the transactions themselves (`transactions:new_transaction_feed` and " <>
                   "`transactions:new_pending_transaction_feed` topics)."
             }
           }
         }},
      unprocessable_entity: JsonErrorResponse.response()
    ]

  @doc """
    Function to handle GET requests to `/api/v2/config/backend` endpoint.
  """
  @spec backend(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def backend(conn, _params) do
    chain_type = chain_type()

    conn
    |> put_status(200)
    |> json(%{
      "chain_type" => chain_type,
      "openapi_spec_folder_name" => chain_type_translate_to_openapi_spec_folder_name(),
      "transaction_broadcast_type" => to_string(TransactionFeed.broadcast_type())
    })
  end

  @spec chain_type_translate_to_openapi_spec_folder_name() :: String.t()
  defp chain_type_translate_to_openapi_spec_folder_name do
    if chain_identity() == {:optimism, :celo} do
      "optimism-celo"
    else
      chain_type() || "default"
    end
  end

  operation :backend_version,
    summary: "Get backend version",
    description: "Returns application backend version string.",
    parameters: base_params(),
    responses: [
      ok:
        {"Backend version.", "application/json",
         %Schema{type: :object, properties: %{backend_version: %Schema{type: :string, nullable: true}}}},
      unprocessable_entity: JsonErrorResponse.response()
    ]

  def backend_version(conn, _params) do
    backend_version = Application.get_env(:block_scout_web, :version)

    conn
    |> put_status(200)
    |> render(:backend_version, %{version: backend_version})
  end

  operation :csv_export,
    summary: "CSV export limits",
    description: "Returns configured limits for CSV export endpoints.",
    parameters: base_params(),
    responses: [
      ok:
        {"CSV export limits.", "application/json",
         %Schema{
           type: :object,
           properties: %{
             limit: %Schema{type: :integer},
             async_enabled: %Schema{type: :boolean},
             advanced_filters_async_enabled: %Schema{type: :boolean}
           }
         }},
      unprocessable_entity: JsonErrorResponse.response()
    ]

  def csv_export(conn, _params) do
    limit = CsvHelper.limit()
    async_enabled? = CsvHelper.async_enabled?()
    advanced_filters_async_enabled? = CsvHelper.advanced_filters_async_enabled?()

    conn
    |> put_status(200)
    |> json(%{
      limit: limit,
      async_enabled: async_enabled?,
      advanced_filters_async_enabled: advanced_filters_async_enabled?
    })
  end

  operation :indexer,
    summary: "Indexer configuration",
    description: "Returns config of indexer.",
    parameters: base_params(),
    responses: [
      ok:
        {"Indexer configuration.", "application/json",
         %Schema{
           type: :object,
           properties: %{
             indexer_enabled: %Schema{type: :boolean},
             internal_transactions_fetcher_enabled: %Schema{type: :boolean},
             pending_transactions_fetcher_enabled: %Schema{type: :boolean},
             token_instance_retry_fetcher_enabled: %Schema{type: :boolean},
             token_instance_sanitize_fetcher_enabled: %Schema{type: :boolean},
             block_reward_fetcher_enabled: %Schema{type: :boolean}
           }
         }},
      unprocessable_entity: JsonErrorResponse.response()
    ]

  def indexer(conn, _params) do
    indexer_enabled? = System.get_env("DISABLE_INDEXER") !== "true"

    internal_transactions_fetcher_enabled? =
      indexer_enabled? &&
        not Application.get_env(:indexer, Indexer.Fetcher.InternalTransaction.Supervisor)[:disabled?]

    pending_transactions_fetcher_enabled? =
      indexer_enabled? &&
        not Application.get_env(:indexer, Indexer.Fetcher.PendingTransaction.Supervisor)[:disabled?]

    block_reward_fetcher_enabled? =
      indexer_enabled? &&
        not Application.get_env(:indexer, Indexer.Fetcher.BlockReward.Supervisor)[:disabled?]

    token_instance_retry_fetcher_enabled? =
      indexer_enabled? &&
        not Application.get_env(:indexer, Indexer.Fetcher.TokenInstance.Retry.Supervisor)[:disabled?]

    token_instance_sanitize_fetcher_enabled? =
      indexer_enabled? &&
        not Application.get_env(:indexer, Indexer.Fetcher.TokenInstance.Sanitize.Supervisor)[:disabled?]

    conn
    |> put_status(200)
    |> json(%{
      indexer_enabled: indexer_enabled?,
      internal_transactions_fetcher_enabled: internal_transactions_fetcher_enabled?,
      pending_transactions_fetcher_enabled: pending_transactions_fetcher_enabled?,
      block_reward_fetcher_enabled: block_reward_fetcher_enabled?,
      token_instance_retry_fetcher_enabled: token_instance_retry_fetcher_enabled?,
      token_instance_sanitize_fetcher_enabled: token_instance_sanitize_fetcher_enabled?
    })
  end

  operation :public_metrics,
    summary: "Public metrics configuration",
    description: "Returns update period / configuration for public metrics.",
    parameters: base_params(),
    responses: [
      ok:
        {"Public metrics config.", "application/json",
         %Schema{type: :object, properties: %{update_period_hours: %Schema{type: :integer}}}},
      unprocessable_entity: JsonErrorResponse.response()
    ]

  def public_metrics(conn, _params) do
    public_metrics_update_period_hours =
      Application.get_env(:explorer, Explorer.Chain.Metrics.PublicMetrics)[:update_period_hours]

    conn
    |> put_status(200)
    |> json(%{update_period_hours: public_metrics_update_period_hours})
  end

  operation :celo,
    summary: "Celo chain configuration",
    description: "Returns Celo-specific configuration (l2 migration block).",
    parameters: base_params(),
    responses: [
      ok:
        {"Celo config.", "application/json",
         %Schema{type: :object, properties: %{l2_migration_block: %Schema{type: :integer, nullable: true}}}},
      unprocessable_entity: JsonErrorResponse.response()
    ]

  def celo(conn, _params) do
    config = Application.get_env(:explorer, :celo)

    conn
    |> put_status(200)
    |> json(%{l2_migration_block: config[:l2_migration_block]})
  end

  operation :languages_list,
    summary: "Smart contract languages list",
    description: "Returns list of smart contract languages supported by the database schema.",
    parameters: base_params(),
    responses: [
      ok:
        {"Smart contract languages.", "application/json",
         %OpenApiSpex.Schema{
           type: :object,
           properties: %{
             languages: %OpenApiSpex.Schema{
               type: :array,
               items: Schemas.SmartContract.Language
             }
           }
         }},
      unprocessable_entity: JsonErrorResponse.response()
    ]

  @doc """
    Function to handle GET requests to `/api/v2/config/smart-contracts/languages` endpoint.
  """
  @spec languages_list(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def languages_list(conn, _params) do
    conn
    |> put_status(200)
    |> json(%{languages: SmartContract.language_strings()})
  end

  operation :db_background_migrations,
    summary: "Uncompleted background migrations",
    description: "Returns list of background migrations that are not yet completed.",
    parameters: base_params(),
    responses: [
      ok:
        {"Uncompleted background migrations.", "application/json",
         %Schema{
           type: :object,
           properties: %{
             migrations: %Schema{
               type: :array,
               items: %Schema{
                 type: :object,
                 properties: %{
                   migration_name: %Schema{type: :string},
                   status: %Schema{type: :string},
                   inserted_at: %Schema{type: :string, format: "date-time"},
                   updated_at: %Schema{type: :string, format: "date-time"},
                   meta: %Schema{type: :object, nullable: true}
                 }
               }
             }
           }
         }},
      unprocessable_entity: JsonErrorResponse.response()
    ]

  @doc """
    Function to handle GET requests to `/api/v2/config/db_background_migrations` endpoint.
  """
  @spec db_background_migrations(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def db_background_migrations(conn, _params) do
    migrations = MigrationStatus.fetch_uncompleted_migrations()

    conn
    |> put_status(200)
    |> json(%{
      migrations:
        Enum.map(migrations, fn migration ->
          %{
            migration_name: migration.migration_name,
            status: migration.status,
            inserted_at: migration.inserted_at,
            updated_at: migration.updated_at,
            meta: migration.meta
          }
        end)
    })
  end
end
