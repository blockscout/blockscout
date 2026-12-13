# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Import.Runner.Tokens do
  @moduledoc """
  Bulk imports `t:Explorer.Chain.Token.t/0`.
  """
  use Utils.CompileTimeEnvHelper, bridged_tokens_enabled: [:explorer, [Explorer.Chain.BridgedToken, :enabled]]

  require Ecto.Query

  import Ecto.Query, only: [from: 2]

  alias Ecto.{Multi, Repo}
  alias Explorer.Chain.{Hash, Import, Token}
  alias Explorer.Prometheus.Instrumenter

  @behaviour Import.Runner

  # milliseconds
  @timeout 60_000

  @type imported :: [Token.t()]

  @type token_holder_count_delta :: %{contract_address_hash: Hash.Address.t(), delta: neg_integer() | pos_integer()}
  @type holder_count :: non_neg_integer()
  @type token_holder_count :: %{contract_address_hash: Hash.Address.t(), count: holder_count()}

  def update_holder_counts_with_deltas(repo, token_holder_count_deltas, %{
        timeout: timeout,
        timestamps: %{updated_at: updated_at}
      }) do
    {hashes, deltas} =
      token_holder_count_deltas
      |> Enum.map(fn %{contract_address_hash: contract_address_hash, delta: delta} ->
        {:ok, contract_address_hash_bytes} = Hash.Address.dump(contract_address_hash)
        {contract_address_hash_bytes, delta}
      end)
      |> Enum.unzip()

    query =
      from(
        token in Token,
        join:
          deltas in fragment(
            "(SELECT unnest(?::bytea[]) as contract_address_hash, unnest(?::bigint[]) as delta)",
            ^hashes,
            ^deltas
          ),
        on: token.contract_address_hash == deltas.contract_address_hash,
        where: token.contract_address_hash in subquery(Token.lock_query(hashes)),
        where: not is_nil(token.holder_count),
        update: [
          set: [
            holder_count: fragment("LEAST(GREATEST(? + ?, 0), 2147483647)", token.holder_count, deltas.delta),
            updated_at: ^updated_at
          ]
        ],
        select: %{
          contract_address_hash: token.contract_address_hash,
          holder_count: token.holder_count
        }
      )

    {_total, result} = repo.update_all(query, [], timeout: timeout)

    {:ok, result}
  end

  @impl Import.Runner
  def ecto_schema_module, do: Token

  @impl Import.Runner
  def option_key, do: :tokens

  @impl Import.Runner
  def imported_table_row do
    %{
      value_type: "[#{ecto_schema_module()}.t()]",
      value_description: "List of `t:#{ecto_schema_module()}.t/0`s"
    }
  end

  if @bridged_tokens_enabled do
    @default_fields_to_replace [:name, :symbol, :total_supply, :decimals, :type, :cataloged, :bridged, :skip_metadata]
  else
    @default_fields_to_replace [:name, :symbol, :total_supply, :decimals, :type, :cataloged, :skip_metadata]
  end

  @impl Import.Runner
  def run(multi, changes_list, %{timestamps: timestamps} = options) do
    insert_options =
      options
      |> Map.get(option_key(), %{})
      |> Map.take(~w(on_conflict timeout)a)
      |> Map.put_new(:timeout, @timeout)
      |> Map.put(:timestamps, timestamps)

    # Bind only what the Multi closures need: `options` carries every runner's raw params,
    # and capturing it copies all of them into each import task.
    fields_to_update = options[option_key()][:fields_to_update] || @default_fields_to_replace

    multi
    |> Multi.run(:filter_token_params, fn repo, _ ->
      Instrumenter.block_import_stage_runner(
        fn ->
          filter_token_params(
            repo,
            changes_list,
            fields_to_update
          )
        end,
        :block_referencing,
        :tokens,
        :filter_token_params
      )
    end)
    |> Multi.run(:tokens, fn repo, %{filter_token_params: filtered_changes_list} ->
      Instrumenter.block_import_stage_runner(
        fn -> insert(repo, filtered_changes_list, insert_options) end,
        :block_referencing,
        :tokens,
        :tokens
      )
    end)
  end

  @impl Import.Runner
  def timeout, do: @timeout

  @impl Import.Runner
  def runner_specific_options, do: [:fields_to_update]

  @spec insert(Repo.t(), [map()], %{
          required(:on_conflict) => Import.Runner.on_conflict(),
          required(:timeout) => timeout(),
          required(:timestamps) => Import.timestamps()
        }) :: {:ok, [Token.t()]}
  def insert(repo, changes_list, %{timeout: timeout, timestamps: timestamps} = options) when is_list(changes_list) do
    on_conflict = Map.get_lazy(options, :on_conflict, &default_on_conflict/0)

    ordered_changes_list =
      changes_list
      # brand new tokens start with no holders and transfers
      # set cataloged: nil, if not set before, to get proper COALESCE result
      # if don't set it, cataloged will default to false (as in DB schema)
      # and COALESCE in on_conflict will return false
      |> Stream.map(fn token ->
        token |> Map.put_new(:holder_count, 0) |> Map.put_new(:transfer_count, 0) |> Map.put_new(:cataloged, nil)
      end)
      # Enforce Token ShareLocks order (see docs: sharelocks.md)
      |> Enum.sort_by(& &1.contract_address_hash)

    {:ok, _} =
      Import.insert_changes_list(
        repo,
        ordered_changes_list,
        conflict_target: :contract_address_hash,
        on_conflict: on_conflict,
        for: Token,
        returning: true,
        timeout: timeout,
        timestamps: timestamps
      )
  end

  defp filter_token_params(repo, changes_list, fields_to_replace) do
    existing_token_map =
      changes_list
      |> Enum.map(& &1[:contract_address_hash])
      |> Enum.uniq()
      |> Token.tokens_by_contract_address_hashes()
      |> repo.all()
      |> Map.new(&{&1.contract_address_hash, &1})

    filtered_tokens =
      Enum.filter(changes_list, fn token ->
        existing_token = existing_token_map[token[:contract_address_hash]]
        should_update?(token, existing_token, fields_to_replace)
      end)

    {:ok, filtered_tokens}
  end

  if @bridged_tokens_enabled do
    def default_on_conflict do
      from(
        token in Token,
        update: [
          set: [
            name: fragment("COALESCE(EXCLUDED.name, ?)", token.name),
            symbol: fragment("COALESCE(EXCLUDED.symbol, ?)", token.symbol),
            total_supply: fragment("COALESCE(EXCLUDED.total_supply, ?)", token.total_supply),
            decimals: fragment("COALESCE(EXCLUDED.decimals, ?)", token.decimals),
            # the block fetcher derives the type from the one it read before the
            # import, so it may still be the legacy type of a token retyped to
            # ERC-404 meanwhile, see `Explorer.Chain.Token.Erc404`
            type:
              fragment(
                "CASE WHEN ? = 'ERC-404' AND EXCLUDED.type IN ('ERC-20', 'ERC-721') THEN ? ELSE COALESCE(EXCLUDED.type, ?) END",
                token.type,
                token.type,
                token.type
              ),
            cataloged: fragment("COALESCE(EXCLUDED.cataloged, ?)", token.cataloged),
            bridged: fragment("COALESCE(EXCLUDED.bridged, ?)", token.bridged),
            skip_metadata: fragment("COALESCE(EXCLUDED.skip_metadata, ?)", token.skip_metadata),
            # `holder_count`, `transfer_count` and `counters_updated_at` are not updated: pre-existing tokens are maintained by
            #   the incremental counters machinery (import-time holder deltas and the token counters consolidator)
            # Don't update `contract_address_hash` as it is the primary key and used for the conflict target
            inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", token.inserted_at),
            updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", token.updated_at)
          ]
        ],
        where:
          fragment(
            "(EXCLUDED.name, EXCLUDED.symbol, EXCLUDED.total_supply, EXCLUDED.decimals, EXCLUDED.type, EXCLUDED.cataloged, EXCLUDED.bridged, EXCLUDED.skip_metadata) IS DISTINCT FROM (?, ?, ?, ?, ?, ?, ?, ?)",
            token.name,
            token.symbol,
            token.total_supply,
            token.decimals,
            token.type,
            token.cataloged,
            token.bridged,
            token.skip_metadata
          )
      )
    end
  else
    def default_on_conflict do
      from(
        token in Token,
        update: [
          set: [
            name: fragment("COALESCE(EXCLUDED.name, ?)", token.name),
            symbol: fragment("COALESCE(EXCLUDED.symbol, ?)", token.symbol),
            total_supply: fragment("COALESCE(EXCLUDED.total_supply, ?)", token.total_supply),
            decimals: fragment("COALESCE(EXCLUDED.decimals, ?)", token.decimals),
            # the block fetcher derives the type from the one it read before the
            # import, so it may still be the legacy type of a token retyped to
            # ERC-404 meanwhile, see `Explorer.Chain.Token.Erc404`
            type:
              fragment(
                "CASE WHEN ? = 'ERC-404' AND EXCLUDED.type IN ('ERC-20', 'ERC-721') THEN ? ELSE COALESCE(EXCLUDED.type, ?) END",
                token.type,
                token.type,
                token.type
              ),
            cataloged: fragment("COALESCE(EXCLUDED.cataloged, ?)", token.cataloged),
            skip_metadata: fragment("COALESCE(EXCLUDED.skip_metadata, ?)", token.skip_metadata),
            # `holder_count`, `transfer_count` and `counters_updated_at` are not updated: pre-existing tokens are maintained by
            #   the incremental counters machinery (import-time holder deltas and the token counters consolidator)
            # Don't update `contract_address_hash` as it is the primary key and used for the conflict target
            inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", token.inserted_at),
            updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", token.updated_at)
          ]
        ],
        where:
          fragment(
            "(EXCLUDED.name, EXCLUDED.symbol, EXCLUDED.total_supply, EXCLUDED.decimals, EXCLUDED.type, EXCLUDED.cataloged, EXCLUDED.skip_metadata) IS DISTINCT FROM (?, ?, ?, ?, ?, ?, ?)",
            token.name,
            token.symbol,
            token.total_supply,
            token.decimals,
            token.type,
            token.cataloged,
            token.skip_metadata
          )
      )
    end
  end

  def market_data_on_conflict do
    from(
      token in Token,
      update: [
        set: [
          name: fragment("COALESCE(?, EXCLUDED.name)", token.name),
          symbol: fragment("COALESCE(?, EXCLUDED.symbol)", token.symbol),
          type: token.type,
          fiat_value: fragment("COALESCE(EXCLUDED.fiat_value, ?)", token.fiat_value),
          circulating_market_cap:
            fragment("COALESCE(EXCLUDED.circulating_market_cap, ?)", token.circulating_market_cap),
          volume_24h: fragment("COALESCE(EXCLUDED.volume_24h, ?)", token.volume_24h),
          circulating_supply: fragment("COALESCE(EXCLUDED.circulating_supply, ?)", token.circulating_supply),
          icon_url: fragment("COALESCE(?, EXCLUDED.icon_url)", token.icon_url),
          decimals: fragment("COALESCE(?, EXCLUDED.decimals)", token.decimals),
          inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", token.inserted_at),
          updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", token.updated_at)
        ]
      ],
      where:
        fragment(
          "(EXCLUDED.name, EXCLUDED.symbol, EXCLUDED.type, EXCLUDED.fiat_value, EXCLUDED.circulating_market_cap, EXCLUDED.volume_24h, EXCLUDED.circulating_supply, EXCLUDED.icon_url, EXCLUDED.decimals) IS DISTINCT FROM (?, ?, ?, ?, ?, ?, ?, ?, ?)",
          token.name,
          token.symbol,
          token.type,
          token.fiat_value,
          token.circulating_market_cap,
          token.volume_24h,
          token.circulating_supply,
          token.icon_url,
          token.decimals
        )
    )
  end

  @doc """
  Returns a list of market data fields that should be updated.

  This function provides the standard set of fields that require updates when
  processing market data operations.

  `:total_supply` is deliberately excluded: it holds the raw on-chain
  `totalSupply()` value maintained by the token total supply fetchers, not
  market data.

  ## Returns
  - List of atoms representing the market data fields to update: `:name`,
    `:symbol`, `:type`, `:fiat_value`, `:circulating_market_cap`,
    `:volume_24h`, `:circulating_supply` and `:decimals`
  """
  @spec market_data_fields_to_update() :: [
          :name
          | :symbol
          | :type
          | :fiat_value
          | :circulating_market_cap
          | :volume_24h
          | :circulating_supply
          | :decimals
        ]
  def market_data_fields_to_update do
    [
      :name,
      :symbol,
      :type,
      :fiat_value,
      :circulating_market_cap,
      :volume_24h,
      :circulating_supply,
      :decimals
    ]
  end

  @doc """
  Returns an Ecto query that defines the conflict resolution strategy when importing tokens from a token list
  """
  @spec token_list_on_conflict() :: Ecto.Query.t()
  def token_list_on_conflict do
    from(
      token in Token,
      update: [
        set: [
          name: fragment("COALESCE(?, EXCLUDED.name)", token.name),
          symbol: fragment("COALESCE(?, EXCLUDED.symbol)", token.symbol),
          decimals: fragment("COALESCE(?, EXCLUDED.decimals)", token.decimals),
          icon_url:
            fragment(
              "CASE WHEN ? THEN ? ELSE COALESCE(EXCLUDED.icon_url, ?) END",
              token.is_verified_via_admin_panel,
              token.icon_url,
              token.icon_url
            ),
          inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", token.inserted_at),
          updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", token.updated_at)
        ]
      ],
      where:
        fragment(
          """
          (COALESCE(?, EXCLUDED.name), COALESCE(?, EXCLUDED.symbol), COALESCE(?, EXCLUDED.decimals),
           CASE WHEN ? THEN ? ELSE COALESCE(EXCLUDED.icon_url, ?) END)
          IS DISTINCT FROM (?, ?, ?, ?)
          """,
          token.name,
          token.symbol,
          token.decimals,
          token.is_verified_via_admin_panel,
          token.icon_url,
          token.icon_url,
          token.name,
          token.symbol,
          token.decimals,
          token.icon_url
        )
    )
  end

  @doc """
  Returns a list of token fields that should be updated when importing from a token list.
  """
  @spec token_list_fields_to_update() :: [:name | :symbol | :decimals | :icon_url]
  def token_list_fields_to_update do
    [:name, :symbol, :decimals, :icon_url]
  end

  defp should_update?(_new_token, nil, _fields_to_replace), do: true

  defp should_update?(new_token, existing_token, fields_to_replace) do
    new_token_params = Map.take(new_token, fields_to_replace)

    Enum.reduce_while(new_token_params, false, fn {key, value}, _acc ->
      if Map.get(existing_token, key) == value do
        {:cont, false}
      else
        {:halt, true}
      end
    end)
  end
end
