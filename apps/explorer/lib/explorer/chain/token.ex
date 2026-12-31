# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Token.Schema do
  @moduledoc false
  use Utils.CompileTimeEnvHelper, bridged_tokens_enabled: [:explorer, [Explorer.Chain.BridgedToken, :enabled]]

  alias Explorer.Chain.{Address, Address.Reputation, Hash}
  alias Explorer.Chain.Token.FiatValue

  if @bridged_tokens_enabled do
    @bridged_field [
      quote do
        field(:bridged, :boolean)
      end
    ]
  else
    @bridged_field []
  end

  defmacro generate do
    quote do
      @primary_key false
      typed_schema "tokens" do
        field(:name, :string)
        field(:symbol, :string)
        field(:total_supply, :decimal)
        field(:decimals, :decimal)
        field(:type, :string, null: false)
        field(:cataloged, :boolean)
        field(:holder_count, :integer)
        field(:skip_metadata, :boolean)
        field(:total_supply_updated_at_block, :integer)
        field(:metadata_updated_at, :utc_datetime_usec)
        field(:fiat_value, FiatValue)
        field(:circulating_market_cap, FiatValue)
        field(:icon_url, :string)
        field(:is_verified_via_admin_panel, :boolean)
        field(:volume_24h, FiatValue)
        field(:circulating_supply, :decimal)
        field(:transfer_count, :integer)
        field(:counters_updated_at, :integer)
        field(:ui_multiplier, :decimal)
        field(:new_ui_multiplier, :decimal)
        field(:ui_multiplier_effective_at, :utc_datetime_usec)

        belongs_to(
          :contract_address,
          Address,
          foreign_key: :contract_address_hash,
          primary_key: true,
          references: :hash,
          type: Hash.Address,
          null: false
        )

        has_one(:reputation, Reputation, foreign_key: :address_hash, references: :contract_address_hash)

        unquote_splicing(@bridged_field)

        timestamps()
      end
    end
  end
end

defmodule Explorer.Chain.Token do
  @moduledoc """
  Represents a token.

  ## Token Indexing

  The following types of tokens are indexed:

  * ERC-20
  * ERC-721
  * ERC-1155
  * ERC-404
  * ERC-7984
  * ERC-8056

  ## Token Specifications

  * [ERC-20](https://github.com/ethereum/EIPs/blob/master/EIPS/eip-20.md)
  * [ERC-721](https://github.com/ethereum/EIPs/blob/master/EIPS/eip-721.md)
  * [ERC-777](https://github.com/ethereum/EIPs/blob/master/EIPS/eip-777.md)
  * [ERC-1155](https://github.com/ethereum/EIPs/blob/master/EIPS/eip-1155.md)
  * [ERC-404](https://github.com/Pandora-Labs-Org/erc404)
  * [ERC-7984](https://github.com/ethereum/ERCs/blob/39197cde3e32d8fc7fde74c7d0ce5e67ad4de409/ERCS/erc-7984.md)
  * [ERC-8056](https://eips.ethereum.org/EIPS/eip-8056)
  """

  use Explorer.Schema

  require Explorer.Chain.Token.Schema

  import Ecto.{Changeset, Query}

  alias Ecto.{Changeset, Multi}
  alias Explorer.{Chain, PagingOptions, SortingHelper}
  alias Explorer.Chain.{Address, BridgedToken, Hash, Search, Token}
  alias Explorer.Chain.Cache.BackgroundMigrations
  alias Explorer.Chain.Cache.Counters.TokenCounters
  alias Explorer.Chain.Import.Runner
  alias Explorer.Helper, as: ExplorerHelper
  alias Explorer.Repo
  alias Explorer.SmartContract.Helper

  @default_sorting [
    desc_nulls_last: :circulating_market_cap,
    desc_nulls_last: :fiat_value,
    desc_nulls_last: :holder_count,
    asc: :name,
    asc: :contract_address_hash
  ]

  # The exact reverse of `@default_sorting`
  @reversed_default_sorting [
    asc_nulls_first: :circulating_market_cap,
    asc_nulls_first: :fiat_value,
    asc_nulls_first: :holder_count,
    desc: :name,
    desc: :contract_address_hash
  ]

  @derive {JSON.Encoder,
           except: [
             :__meta__,
             :contract_address,
             :inserted_at,
             :updated_at,
             :metadata_updated_at
           ]}

  @typedoc """
  * `name` - Name of the token
  * `symbol` - Trading symbol of the token
  * `total_supply` - The total supply of the token
  * `decimals` - Number of decimal places the token can be subdivided to
  * `type` - Type of token
  * `cataloged` - Flag for if token information has been cataloged
  * `contract_address` - The `t:Address.t/0` of the token's contract
  * `contract_address_hash` - Address hash foreign key
  * `holder_count` - the number of `t:Explorer.Chain.Address.t/0` (except the burn address) that have a
    `t:Explorer.Chain.CurrentTokenBalance.t/0` `value > 0`.  Can be `nil` when data not migrated.
  * `transfer_count` - the number of token transfers for `t:Explorer.Chain.Address.t/0` token
  * `fiat_value` - The price of a token in a configured currency (USD by default).
  * `circulating_market_cap` - The circulating market cap of a token in a configured currency (USD by default).
  * `icon_url` - URL of the token's icon.
  * `is_verified_via_admin_panel` - is token verified via admin panel.
  * `ui_multiplier` - ERC-8056 multiplier currently in effect, with 18 decimals
    of precision. `nil` for tokens that do not implement ERC-8056.
  * `new_ui_multiplier` - ERC-8056 multiplier scheduled to replace
    `ui_multiplier` at `ui_multiplier_effective_at`.
  * `ui_multiplier_effective_at` - moment `new_ui_multiplier` takes effect. Use
    `effective_ui_multiplier/2` instead of reading `ui_multiplier` directly, as
    the switch happens with no on-chain event to index.
  """
  Explorer.Chain.Token.Schema.generate()

  @required_attrs ~w(contract_address_hash type)a
  @optional_attrs ~w(cataloged decimals name symbol total_supply skip_metadata total_supply_updated_at_block metadata_updated_at updated_at fiat_value circulating_market_cap circulating_supply icon_url is_verified_via_admin_panel volume_24h ui_multiplier new_ui_multiplier ui_multiplier_effective_at)a

  @doc """
    Returns the **ordered** list of allowed NFT type labels.
  """
  @spec allowed_nft_type_labels() :: [String.t()]
  def allowed_nft_type_labels,
    do: [
      "ERC-721",
      "ERC-1155",
      "ERC-404"
    ]

  @doc """
  Returns the [ERC-8056](https://eips.ethereum.org/EIPS/eip-8056) multiplier the
  amounts of the token have to be displayed with at `at` (now by default), or
  `nil` for tokens that do not implement ERC-8056.
  """
  @spec effective_ui_multiplier(t(), DateTime.t()) :: Decimal.t() | nil
  def effective_ui_multiplier(token, at \\ DateTime.utc_now())

  def effective_ui_multiplier(%__MODULE__{ui_multiplier: nil}, _at), do: nil

  def effective_ui_multiplier(%__MODULE__{new_ui_multiplier: nil} = token, _at), do: token.ui_multiplier

  def effective_ui_multiplier(%__MODULE__{ui_multiplier_effective_at: nil} = token, _at), do: token.ui_multiplier

  def effective_ui_multiplier(%__MODULE__{} = token, at) do
    if Timex.before?(at, token.ui_multiplier_effective_at) do
      token.ui_multiplier
    else
      token.new_ui_multiplier
    end
  end

  @doc false
  def changeset(%Token{} = token, params \\ %{}) do
    additional_attrs = if BridgedToken.enabled?(), do: [:bridged], else: []

    token
    |> cast(params, @required_attrs ++ @optional_attrs ++ additional_attrs)
    |> validate_required(@required_attrs)
    |> trim_name()
    |> sanitize_token_input(:name)
    |> sanitize_token_input(:symbol)
    |> unique_constraint(:contract_address_hash)
  end

  defp trim_name(%Changeset{valid?: false} = changeset), do: changeset

  defp trim_name(%Changeset{valid?: true} = changeset) do
    case get_change(changeset, :name) do
      nil -> changeset
      name -> put_change(changeset, :name, String.trim(name))
    end
  end

  defp sanitize_token_input(%Changeset{valid?: false} = changeset, _), do: changeset

  defp sanitize_token_input(%Changeset{valid?: true} = changeset, key) do
    case get_change(changeset, key) do
      nil ->
        changeset

      property ->
        put_change(changeset, key, Helper.escape_minimal(property))
    end
  end

  @doc """
  Builds an `Ecto.Query` to fetch the cataloged tokens.

  These are tokens with cataloged field set to true, skip_metadata is not true and metadata_updated_at is earlier or equal than 48 hours ago.
  """
  def cataloged_tokens(minutes \\ 2880) do
    date_now = DateTime.utc_now()
    some_time_ago_date = DateTime.add(date_now, -:timer.minutes(minutes), :millisecond)

    from(
      token in __MODULE__,
      where: token.cataloged == true,
      where: is_nil(token.metadata_updated_at) or token.metadata_updated_at <= ^some_time_ago_date,
      where: is_nil(token.skip_metadata) or token.skip_metadata == false
    )
  end

  @doc """
  Streams a list of tokens that have been cataloged for their metadata update.
  """
  @spec stream_cataloged_tokens(
          initial :: accumulator,
          reducer :: (entry :: __MODULE__.t(), accumulator -> accumulator),
          some_time_ago_updated :: integer(),
          limited? :: boolean()
        ) :: {:ok, accumulator}
        when accumulator: term()
  def stream_cataloged_tokens(initial, reducer, some_time_ago_updated \\ 2880, limited? \\ false)
      when is_function(reducer, 2) do
    some_time_ago_updated
    |> cataloged_tokens()
    |> Chain.add_fetcher_limit(limited?)
    |> order_by(asc_nulls_first: :metadata_updated_at)
    |> Repo.stream_reduce(initial, reducer)
  end

  @doc """
  Streams cataloged tokens with their current counter values (holders and
  transfers counts) for the periodic counters export. Tokens whose counters
  were never consolidated (`counters_updated_at IS NULL`) are skipped rather
  than exported as zeros.
  """
  @spec stream_cataloged_tokens_for_counters(
          initial :: accumulator,
          reducer :: (entry :: __MODULE__.t(), accumulator -> accumulator),
          limited? :: boolean()
        ) :: {:ok, accumulator}
        when accumulator: term()
  def stream_cataloged_tokens_for_counters(initial, reducer, limited? \\ false) when is_function(reducer, 2) do
    __MODULE__
    |> where([token], token.cataloged == true and not is_nil(token.counters_updated_at))
    |> select([token], struct(token, [:contract_address_hash, :holder_count, :transfer_count]))
    |> Chain.add_fetcher_limit(limited?)
    |> order_by(asc: :contract_address_hash)
    |> Repo.stream_reduce(initial, reducer)
  end

  @doc """
  Update a new `t:Token.t/0` record.

  As part of updating token, an additional record is inserted for
  naming the address for reference if a name is provided for a token.
  """
  @spec update(__MODULE__.t(), map(), boolean(), :base | :metadata_update) ::
          {:ok, __MODULE__.t()} | {:error, Ecto.Changeset.t()}
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def update(
        %__MODULE__{contract_address_hash: address_hash} = token,
        params \\ %{},
        info_from_admin_panel? \\ false,
        operation_type \\ :base
      ) do
    filtered_params = for({key, value} <- params, value !== "" && !is_nil(value), do: {key, value}) |> Enum.into(%{})

    token_changeset =
      token
      |> __MODULE__.changeset(
        filtered_params
        |> Map.put(:updated_at, DateTime.utc_now())
      )
      |> (&if(token.is_verified_via_admin_panel && !info_from_admin_panel?,
            do: &1 |> Changeset.delete_change(:symbol) |> Changeset.delete_change(:name),
            else: &1
          )).()
      |> clear_total_supply_block_on_unpinned_change(filtered_params)

    address_name_changeset =
      Address.Name.changeset(%Address.Name{}, Map.put(filtered_params, :address_hash, address_hash))

    stale_error_field = :contract_address_hash
    stale_error_message = "is up to date"

    on_conflict =
      if operation_type == :metadata_update do
        token_metadata_update_on_conflict()
      else
        Runner.Tokens.default_on_conflict()
      end

    token_opts = [
      on_conflict: on_conflict,
      conflict_target: :contract_address_hash,
      stale_error_field: stale_error_field,
      stale_error_message: stale_error_message
    ]

    address_name_opts = [on_conflict: :nothing, conflict_target: [:address_hash, :name]]

    # Enforce ShareLocks tables order (see docs: sharelocks.md)
    insert_result =
      Multi.new()
      |> Multi.run(
        :address_name,
        fn repo, _ ->
          {:ok, repo.insert(address_name_changeset, address_name_opts)}
        end
      )
      |> Multi.run(:token, fn repo, _ ->
        {token_changeset, newer_stored_supply} =
          drop_outdated_pinned_total_supply(repo, token_changeset, filtered_params)

        case repo.update(token_changeset, token_opts) do
          {:ok, updated_token} ->
            {:ok, struct(updated_token, newer_stored_supply)}

          {:error, %Changeset{errors: [{^stale_error_field, {^stale_error_message, [_]}}]}} ->
            # the original token passed into `update/2` as stale error means it is unchanged
            {:ok, token}

          error ->
            error
        end
      end)
      |> Repo.transaction()

    case insert_result do
      {:ok, %{token: token}} ->
        {:ok, token}

      {:error, :token, changeset, _} ->
        {:error, changeset}
    end
  end

  # `total_supply_updated_at_block` is the block at which `total_supply` was
  # read, so the two are always written together, in the same UPDATE. A caller
  # that pinned its `totalSupply()` call to a block passes that block. A new
  # `total_supply` from an unpinned read (at "latest") clears the block: keeping
  # the previous one could pair the new value with a block it was not read at,
  # for instance a block stored meanwhile by a pinned read of another process.
  # A pinned read always writes both, even when one of them equals the loaded
  # token, which may be older than the row. An unpinned read that returns the
  # loaded value changes neither.
  defp clear_total_supply_block_on_unpinned_change(changeset, params) do
    case params do
      %{total_supply: _, total_supply_updated_at_block: _} ->
        changeset
        |> Changeset.force_change(:total_supply, Changeset.get_field(changeset, :total_supply))
        |> Changeset.force_change(
          :total_supply_updated_at_block,
          Changeset.get_field(changeset, :total_supply_updated_at_block)
        )

      %{total_supply: _} ->
        if Changeset.changed?(changeset, :total_supply),
          do: Changeset.force_change(changeset, :total_supply_updated_at_block, nil),
          else: changeset

      _ ->
        changeset
    end
  end

  # A pinned `total_supply` must not replace one read at a later block: two
  # pinned reads of the same token can finish out of order, for instance a slow
  # on-demand refresh after a periodic update. The row is locked with the lock
  # the following UPDATE takes anyway, and when its stored block is newer than
  # the pinned one, `total_supply` and its block are left out of the update.
  #
  # Returns the changeset to apply and the stored `total_supply` fields to put
  # on the returned token when they were kept, `%{}` otherwise. Must be called
  # inside the transaction of the update.
  @spec drop_outdated_pinned_total_supply(module(), Changeset.t(), map()) :: {Changeset.t(), map()}
  defp drop_outdated_pinned_total_supply(
         repo,
         %Changeset{data: %__MODULE__{contract_address_hash: contract_address_hash}} = changeset,
         %{total_supply: _, total_supply_updated_at_block: pinned_block}
       ) do
    stored_supply_query =
      from(token in __MODULE__,
        where: token.contract_address_hash == ^contract_address_hash,
        select: map(token, [:total_supply, :total_supply_updated_at_block]),
        lock: "FOR NO KEY UPDATE"
      )

    case repo.one(stored_supply_query) do
      %{total_supply_updated_at_block: stored_block} = stored_supply
      when is_integer(stored_block) and stored_block > pinned_block ->
        changeset_without_supply =
          changeset
          |> Changeset.delete_change(:total_supply)
          |> Changeset.delete_change(:total_supply_updated_at_block)

        {changeset_without_supply, stored_supply}

      _ ->
        {changeset, %{}}
    end
  end

  defp drop_outdated_pinned_total_supply(_repo, changeset, _params), do: {changeset, %{}}

  defp token_metadata_update_on_conflict do
    from(
      token in Token,
      update: [
        set: [
          name: fragment("COALESCE(EXCLUDED.name, ?)", token.name),
          symbol: fragment("COALESCE(EXCLUDED.symbol, ?)", token.symbol),
          total_supply: fragment("COALESCE(EXCLUDED.total_supply, ?)", token.total_supply),
          decimals: fragment("COALESCE(EXCLUDED.decimals, ?)", token.decimals),
          ui_multiplier: fragment("COALESCE(EXCLUDED.ui_multiplier, ?)", token.ui_multiplier),
          new_ui_multiplier: fragment("COALESCE(EXCLUDED.new_ui_multiplier, ?)", token.new_ui_multiplier),
          ui_multiplier_effective_at:
            fragment("COALESCE(EXCLUDED.ui_multiplier_effective_at, ?)", token.ui_multiplier_effective_at),
          updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", token.updated_at),
          metadata_updated_at: fragment("GREATEST(?, EXCLUDED.metadata_updated_at)", token.metadata_updated_at)
        ]
      ],
      where:
        fragment(
          "(EXCLUDED.name, EXCLUDED.symbol, EXCLUDED.total_supply, EXCLUDED.decimals, EXCLUDED.ui_multiplier, EXCLUDED.new_ui_multiplier, EXCLUDED.ui_multiplier_effective_at) IS DISTINCT FROM (?, ?, ?, ?, ?, ?, ?)",
          token.name,
          token.symbol,
          token.total_supply,
          token.decimals,
          token.ui_multiplier,
          token.new_ui_multiplier,
          token.ui_multiplier_effective_at
        )
    )
  end

  def tokens_by_contract_address_hashes(contract_address_hashes) do
    from(token in __MODULE__, where: token.contract_address_hash in ^contract_address_hashes)
  end

  @doc """
  Locks the tokens with the given contract address hashes in the Token ShareLocks order (see docs: sharelocks.md).
  Statements updating tokens take their locks with this query, as a subquery or in advance, so that the order is
  the same everywhere.
  """
  @spec lock_query([Hash.Address.t() | binary()]) :: Ecto.Query.t()
  def lock_query(contract_address_hashes) do
    from(
      token in __MODULE__,
      where: token.contract_address_hash in ^contract_address_hashes,
      select: token.contract_address_hash,
      order_by: token.contract_address_hash,
      lock: "FOR NO KEY UPDATE"
    )
  end

  def base_token_query(type, sorting) do
    query = from(t in Token, preload: [:contract_address])

    query |> apply_filter(type) |> SortingHelper.apply_sorting(sorting, default_sorting(sorting))
  end

  @doc """
  Returns the sorting which completes the one requested by the client.

  The columns the client did not sort by break the ties in the direction of the
  requested sorting: an ascending sorting is completed by the reversed default
  one. This way the ascending order of the list is the exact reverse of the
  descending one, and both are read from the same index of the `tokens` table
  (`tokens_no_market_data_holder_count_name_hash_index`), forward or backward. With
  the ties broken in the opposite direction, the index does not give the order of
  the list sorted by the holders count ascending, and the tokens which share a
  holders count (there are hundreds of thousands of tokens with no holders) are
  sorted on each request.

  ## Parameters
  - `sorting`: The sorting requested by the client, `[]` if there is none.

  ## Returns
  - The sorting params to pass to `Explorer.SortingHelper` as the default ones.
  """
  @spec default_sorting(SortingHelper.sorting_params()) :: SortingHelper.sorting_params()
  def default_sorting(sorting \\ [])

  def default_sorting([{order, _field} | _]) when order in [:asc, :asc_nulls_first, :asc_nulls_last],
    do: @reversed_default_sorting

  def default_sorting(_sorting), do: @default_sorting

  @doc """
  Lists the top `t:__MODULE__.t/0`'s'.

  `filter` narrows the list down: a `0x`-prefixed address hash matches the token
  with that contract address only, any other string is full-text searched in the
  tokens' names and symbols.

  The list which is not searched in is read in two parts, the tokens which have
  market data and the ones which do not, see `list_top_split_by_market_data/4`.
  """
  @spec list_top(String.t() | nil, [
          Chain.paging_options()
          | {:sorting, SortingHelper.sorting_params()}
          | {:token_type, [String.t()]}
          | {:necessity_by_association, map()}
          | Chain.show_scam_tokens?()
        ]) :: [__MODULE__.t()]
  def list_top(filter, options \\ []) do
    paging_options = Keyword.get(options, :paging_options, Chain.default_paging_options())
    token_type = Keyword.get(options, :token_type, nil)
    sorting = Keyword.get(options, :sorting, [])

    if split_by_market_data?(filter, paging_options) do
      list_top_split_by_market_data(token_type, sorting, paging_options, options)
    else
      options
      |> list_top_base_query()
      |> apply_filter(token_type)
      |> apply_search_filter(filter)
      |> SortingHelper.apply_sorting(sorting, default_sorting(sorting))
      |> SortingHelper.page_with_sorting(paging_options, sorting, default_sorting(sorting))
      |> Chain.select_repo(options).all()
    end
  end

  defp list_top_base_query(options) do
    necessity_by_association =
      Keyword.get(options, :necessity_by_association, %{
        :contract_address => :optional
      })

    Token
    |> Chain.join_associations(necessity_by_association)
    |> ExplorerHelper.maybe_hide_scam_addresses_with_select(:contract_address_hash, options)
  end

  # The split needs a page size, since each part of the list is cut to it, and both
  # partial indexes: without them each part is a scan of the whole table. A searched
  # list is short already, the search index narrows it down.
  defp split_by_market_data?(filter, %PagingOptions{page_size: page_size}) when is_integer(page_size) do
    (not is_binary(filter) or String.trim(filter) == "") and
      BackgroundMigrations.get_heavy_indexes_create_tokens_no_market_data_holder_count_name_hash_index_finished() and
      BackgroundMigrations.get_heavy_indexes_create_tokens_market_data_partial_index_finished()
  end

  defp split_by_market_data?(_filter, _paging_options), do: false

  # Reads a page of the tokens list in two parts: the tokens which have a market cap
  # or a fiat value, and the tokens which have neither.
  #
  # The second part is almost the whole table. Its tokens do not differ in the market
  # columns, so in any sorting they go by the holders count, the name and the address
  # hash, and `tokens_no_market_data_holder_count_name_hash_index` gives them in that
  # order. The first part is a few thousand tokens at most, found by
  # `tokens_market_data_partial_index` and sorted on each request. A single query over
  # the whole table would need an index of all the tokens per sorting instead.
  #
  # Each part is ordered and cut to the page size on its own, then the two pages are
  # merged into one. The second part is ordered by the columns of its index only: the
  # planner does not conclude that the market columns are constant there, and does not
  # take the index for the full `ORDER BY`. The page of each part still starts after
  # the paging key in the full sorting, since the key may belong to the other part.
  #
  # The first query finds the address hashes of the page, the second one loads the tokens.
  @spec list_top_split_by_market_data([String.t()] | nil, SortingHelper.sorting_params(), PagingOptions.t(), keyword()) ::
          [__MODULE__.t()]
  defp list_top_split_by_market_data(
         token_type,
         sorting,
         %PagingOptions{page_size: page_size} = paging_options,
         options
       ) do
    default_sorting = default_sorting(sorting)

    no_market_data_sorting =
      (sorting ++ default_sorting)
      |> Enum.uniq_by(fn {_order, field} -> field end)
      |> Enum.filter(fn {_order, field} -> field in [:holder_count, :name, :contract_address_hash] end)

    part = fn market_data_condition, part_sorting, part_default_sorting ->
      from(token in Token)
      |> ExplorerHelper.maybe_hide_scam_addresses(:contract_address_hash, options)
      |> apply_filter(token_type)
      |> where(^market_data_condition)
      |> SortingHelper.apply_sorting(part_sorting, part_default_sorting)
      |> SortingHelper.page_with_sorting(paging_options, sorting, default_sorting)
      |> select([token], %{
        contract_address_hash: token.contract_address_hash,
        circulating_market_cap: token.circulating_market_cap,
        fiat_value: token.fiat_value,
        holder_count: token.holder_count,
        name: token.name
      })
    end

    with_market_data =
      part.(
        dynamic([token], not is_nil(token.circulating_market_cap) or not is_nil(token.fiat_value)),
        sorting,
        default_sorting
      )

    without_market_data =
      part.(
        dynamic([token], is_nil(token.circulating_market_cap) and is_nil(token.fiat_value)),
        no_market_data_sorting,
        no_market_data_sorting
      )

    parts =
      from(token in subquery(with_market_data), union_all: ^from(token in subquery(without_market_data)))

    contract_address_hashes =
      from(token in subquery(parts), select: token.contract_address_hash)
      |> SortingHelper.apply_sorting(sorting, default_sorting)
      |> limit(^page_size)
      |> Chain.select_repo(options).all()

    tokens_by_hash =
      options
      |> list_top_base_query()
      |> where([token], token.contract_address_hash in ^contract_address_hashes)
      |> Chain.select_repo(options).all()
      |> Map.new(&{&1.contract_address_hash, &1})

    Enum.flat_map(contract_address_hashes, &List.wrap(tokens_by_hash[&1]))
  end

  defp apply_search_filter(query, filter) when is_binary(filter) do
    filter = String.trim(filter)

    # `Chain.string_to_address_hash/1` also accepts any 20-byte binary as raw
    # hash bytes, so only 42-byte `0x`-prefixed input is treated as an address,
    # otherwise a 20-character name would never be full-text searched
    with "0x" <> _ when byte_size(filter) == 42 <- filter,
         {:ok, address_hash} <- Chain.string_to_address_hash(filter) do
      where(query, [token], token.contract_address_hash == ^address_hash)
    else
      _ ->
        case Search.prepare_search_term(filter) do
          {:some, filter_term} -> apply_fts_filter(query, filter_term)
          :none -> query
        end
    end
  end

  defp apply_search_filter(query, _filter), do: query

  @doc """
  Applies full-text search filtering to a token query.

  This function handles tokens with and without symbols differently:
  - For tokens with a symbol, it searches across both symbol and name.
  - For tokens without a symbol (e.g., ERC-1155), it searches only the name field.

  The `simple` text search configuration is used once the corresponding indexes
  are built: it doesn't stem the words, so a longer prefix of a word never matches
  less than a shorter one (the `english` configuration stems the searched term
  and the indexed words independently, so the stem of `entity` is not a prefix of
  the stem of `EntityManager`). Until then, the `english` configuration is used
  in order to utilize the legacy indexes.

  ## Parameters
  - `query`: The Ecto query to filter.
  - `filter_term`: The prepared search term (from Search.prepare_search_term/1).

  ## Returns
  - An Ecto query with FTS filtering applied.
  """
  @spec apply_fts_filter(Ecto.Query.t(), String.t()) :: Ecto.Query.t()
  def apply_fts_filter(query, filter_term) do
    cond do
      BackgroundMigrations.get_heavy_indexes_create_tokens_symbol_name_simple_fts_index_finished() and
          BackgroundMigrations.get_heavy_indexes_create_tokens_name_partial_simple_fts_index_finished() ->
        apply_simple_fts_filter(query, filter_term)

      BackgroundMigrations.get_heavy_indexes_create_tokens_name_partial_fts_index_finished() ->
        apply_english_fts_filter(query, filter_term)

      true ->
        where(
          query,
          [token],
          fragment("to_tsvector('english', ? || ' ' || ?) @@ to_tsquery(?)", token.symbol, token.name, ^filter_term)
        )
    end
  end

  defp apply_simple_fts_filter(query, filter_term) do
    where(
      query,
      [token],
      (not is_nil(token.symbol) and
         fragment(
           "to_tsvector('simple', ? || ' ' || ?) @@ to_tsquery('simple', ?)",
           token.symbol,
           token.name,
           ^filter_term
         )) or
        (is_nil(token.symbol) and
           fragment("to_tsvector('simple', ?) @@ to_tsquery('simple', ?)", token.name, ^filter_term))
    )
  end

  defp apply_english_fts_filter(query, filter_term) do
    where(
      query,
      [token],
      (not is_nil(token.symbol) and
         fragment(
           "to_tsvector('english', ? || ' ' || ?) @@ to_tsquery(?)",
           token.symbol,
           token.name,
           ^filter_term
         )) or
        (is_nil(token.symbol) and fragment("to_tsvector('english', ?) @@ to_tsquery(?)", token.name, ^filter_term))
    )
  end

  defp apply_filter(query, empty_type) when empty_type in [nil, []], do: query

  defp apply_filter(query, token_types) when is_list(token_types) do
    from(t in query, where: t.type in ^token_types)
  end

  def get_by_contract_address_hash(hash, options) do
    necessity_by_association = Keyword.get(options, :necessity_by_association, %{})

    __MODULE__
    |> where([t], t.contract_address_hash == ^hash)
    |> Chain.join_associations(necessity_by_association)
    |> Chain.select_repo(options).one()
  end

  @doc """
    Gets tokens with given contract address hashes.
  """
  @spec get_by_contract_address_hashes([Hash.Address.t()], [Chain.api?() | Chain.necessity_by_association_option()]) ::
          [__MODULE__.t()]
  def get_by_contract_address_hashes(hashes, options) do
    necessity_by_association = Keyword.get(options, :necessity_by_association, %{})

    __MODULE__
    |> where([t], t.contract_address_hash in ^hashes)
    |> Chain.join_associations(necessity_by_association)
    |> Chain.select_repo(options).all()
  end

  @doc """
    For usage in Indexer.Fetcher.TokenInstance.SanitizeERC721
  """
  @spec ordered_erc_721_token_address_hashes_list_query(integer(), Hash.Address.t() | nil) :: Ecto.Query.t()
  def ordered_erc_721_token_address_hashes_list_query(limit, last_address_hash \\ nil) do
    query =
      __MODULE__
      |> order_by([token], asc: token.contract_address_hash)
      |> where([token], token.type == "ERC-721")
      |> limit(^limit)
      |> select([token], token.contract_address_hash)

    (last_address_hash && where(query, [token], token.contract_address_hash > ^last_address_hash)) || query
  end

  @doc """
  Drops token info for the given token:
  Sets is_verified_via_admin_panel to false, icon_url to nil, symbol to nil, name to nil.
  Don't forget to set/update token's symbol and name after this function.
  """
  @spec drop_token_info(t()) :: {:ok, t()} | {:error, Changeset.t()}
  def drop_token_info(token) do
    token
    |> Changeset.change(%{is_verified_via_admin_panel: false, icon_url: nil, symbol: nil, name: nil})
    |> Repo.update()
  end

  @doc """
  Returns query for token by contract address hash
  """
  @spec token_by_contract_address_hash_query(binary() | Hash.Address.t()) :: Ecto.Query.t()
  def token_by_contract_address_hash_query(contract_address_hash) do
    __MODULE__
    |> where([token], token.contract_address_hash == ^contract_address_hash)
  end

  @doc """
  Checks if a token with the given contract address hash exists.

  ## Parameters

    - hash: The contract address hash to check for.
    - options: Options to select the repository.

  ## Returns

  - `true` if a token with the given contract address hash exists.
  - `false` otherwise.
  """
  @spec by_contract_address_hash_exists?(Hash.Address.t() | String.t(), [Chain.api?()]) :: boolean()
  def by_contract_address_hash_exists?(hash, options) do
    query =
      from(
        t in __MODULE__,
        where: t.contract_address_hash == ^hash
      )

    Chain.select_repo(options).exists?(query)
  end

  @doc """
  Fetches the token counters (transfers count and holders count) for a given
  token.

  The transfers count is served from the incremental counter cache
  (`Explorer.Chain.Cache.Counters.TokenCounters`) falling back to the
  `transfer_count` column; the holders count comes straight from the
  `holder_count` column, which is maintained live by the import-time deltas.
  No aggregates run in the calling process — a token whose counters were never
  calculated reports zeros and is marked for consolidation.

  ## Parameters
  - `token`: The token to fetch the counters for

  ## Returns
  - A tuple `{transfers_count, holders_count}` of non-negative integers
  """
  @spec fetch_token_counters(t()) :: {non_neg_integer(), non_neg_integer()}
  def fetch_token_counters(%__MODULE__{} = token) do
    transfers_count = TokenCounters.fetch(token)
    holders_count = token.holder_count || 0

    if is_nil(token.counters_updated_at) or is_nil(token.holder_count) do
      TokenCounters.mark_dirty_at_max_block(token.contract_address_hash)
    end

    {transfers_count, holders_count}
  end

  @doc """
  Checks if a `t:Explorer.Chain.Token.t/0` with the given `hash` exists.

  Returns `:ok` if found

      iex> address = insert(:address)
      iex> insert(:token, contract_address: address)
      iex> Explorer.Chain.Token.check_token_exists(address.hash)
      :ok

  Returns `:not_found` if not found

      iex> {:ok, hash} = Explorer.Chain.string_to_address_hash("0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed")
      iex> Explorer.Chain.Token.check_token_exists(hash)
      :not_found
  """
  @spec check_token_exists(Hash.Address.t()) :: :ok | :not_found
  def check_token_exists(hash) do
    hash
    |> token_exists?()
    |> Chain.boolean_to_check_result()
  end

  # Checks if a `t:Explorer.Chain.Token.t/0` with the given `hash` exists.

  # Returns `true` if found

  #     iex> address = insert(:address)
  #     iex> insert(:token, contract_address: address)
  #     iex> Explorer.Chain.token_exists?(address.hash)
  #     true

  # Returns `false` if not found

  #     iex> {:ok, hash} = Explorer.Chain.string_to_address_hash("0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed")
  #     iex> Explorer.Chain.token_exists?(hash)
  #     false
  @spec token_exists?(Hash.Address.t()) :: boolean()
  defp token_exists?(hash) do
    query =
      from(
        token in Token,
        where: token.contract_address_hash == ^hash
      )

    Repo.exists?(query)
  end

  @doc """
  Gets the token type for a given contract address hash.
  """
  @spec get_token_type(Hash.Address.t()) :: String.t() | nil
  def get_token_type(hash) do
    query =
      from(
        token in __MODULE__,
        where: token.contract_address_hash == ^hash,
        select: token.type
      )

    Repo.one(query)
  end

  @doc """
  Gets the token types for a list of contract address hashes.
  """
  @spec get_token_types([Hash.Address.t()]) :: [{Hash.Address.t(), String.t()}]
  def get_token_types(hashes) do
    query =
      from(
        token in __MODULE__,
        where: token.contract_address_hash in ^hashes,
        select: {token.contract_address_hash, token.type}
      )

    Repo.all(query)
  end
end
