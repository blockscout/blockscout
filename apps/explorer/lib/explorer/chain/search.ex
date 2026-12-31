# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Search do
  @moduledoc """
    Search-related functions
  """
  import Ecto.Query
  import Explorer.Chain, only: [select_repo: 1]
  import Explorer.MicroserviceInterfaces.BENS, only: [ens_domain_name_lookup: 1]

  import Explorer.PagingOptions,
    only: [
      default_paging_options: 0
    ]

  import Explorer.SortingHelper, only: [apply_sorting: 3, page_with_sorting: 4]

  alias Explorer.{Chain, PagingOptions}
  alias Explorer.Chain.Cache.BackgroundMigrations
  alias Explorer.Helper, as: ExplorerHelper
  alias Explorer.Tags.{AddressTag, AddressToTag}

  alias Explorer.Chain.{
    Address,
    Beacon.Blob,
    Block,
    DenormalizationHelper,
    Hash,
    SmartContract,
    Token,
    Transaction,
    UserOperation
  }

  alias Explorer.MicroserviceInterfaces.{ContractsInfo, Metadata, TACOperationLifecycle}

  use Utils.CompileTimeEnvHelper, chain_type: [:explorer, :chain_type]

  @min_query_length 3

  @token_sorting [
    {:desc_nulls_last, :circulating_market_cap, :token},
    {:desc_nulls_last, :fiat_value, :token},
    {:desc_nulls_last, :is_verified_via_admin_panel, :token},
    {:desc_nulls_last, :holder_count, :token},
    {:asc, :name, :token},
    {:desc, :inserted_at, :token}
  ]

  @contract_sorting [
    {:desc_nulls_last, :certified, :smart_contract},
    {:asc, :name, :smart_contract},
    {:desc, :inserted_at, :smart_contract}
  ]

  @label_sorting [{:asc, :display_name, :address_tag}, {:desc, :inserted_at, :address_to_tag}]

  defp search_result(nil, _paging_options, _query_string, _options), do: {[], nil}

  defp search_result({:address_hash, address_hash}, paging_options, query_string, options) do
    tac_operation_task = Task.async(fn -> search_tac_operations(query_string, paging_options) end)

    addresses_and_tokens = address_hash_search_if_first_page(paging_options, address_hash, options)

    %{items: tac_operation_results, next_page_params: tac_operation_next_page_params} =
      await_task_with_paging(tac_operation_task)

    trim_list_and_prepare_next_page_params(
      addresses_and_tokens ++ tac_operation_results,
      paging_options,
      query_string,
      %{},
      !is_nil(tac_operation_next_page_params)
    )
  end

  defp search_result({:ton_address, _ton_address}, paging_options, query_string, _options) do
    tac_operation_task = Task.async(fn -> search_tac_operations(query_string, paging_options) end)

    %{items: tac_operation_results, next_page_params: tac_operation_next_page_params} =
      await_task_with_paging(tac_operation_task)

    trim_list_and_prepare_next_page_params(
      tac_operation_results,
      paging_options,
      query_string,
      %{},
      !is_nil(tac_operation_next_page_params)
    )
  end

  if @chain_type == :filecoin do
    defp search_result({:filecoin, filecoin_address}, _paging_options, _query_string, options) do
      {filecoin_address
       |> address_by_filecoin_id_or_robust()
       |> select_repo(options).all(), nil}
    end
  end

  defp search_result({:full_hash, full_hash}, paging_options, query_string, options) do
    tac_operation_task = Task.async(fn -> search_tac_operations(query_string, paging_options) end)
    pool_task = run_pool_task_if_first_page(paging_options, full_hash)
    results = full_hash_search_if_first_page(paging_options, full_hash, options)

    %{items: tac_operation_results, next_page_params: tac_operation_next_page_params} =
      await_task_with_paging(tac_operation_task)

    pool_results = (pool_task && await_task(pool_task)) || []

    trim_list_and_prepare_next_page_params(
      results ++ pool_results ++ tac_operation_results,
      paging_options,
      query_string,
      %{},
      !is_nil(tac_operation_next_page_params)
    )
  end

  defp search_result({:number, block_number}, _paging_options, _query_string, options) do
    {block_number
     |> search_block_by_number_query()
     |> select_repo(options).all(), nil}
  end

  defp search_result([{:number, block_number}, {:text, prepared_term}], paging_options, query_string, options) do
    prepared_term
    |> search_by_string(paging_options, [], options)
    |> union_all(^search_block_by_number_query(block_number))
    |> order_and_page_text_search_result(paging_options)
    |> select_repo(options).all()
    |> trim_list_and_prepare_next_page_params(paging_options, query_string, %{}, false)
  end

  defp search_result({:text, prepared_term}, paging_options, query_string, options) do
    ens_task = run_ens_task_if_first_page(paging_options, query_string, options)

    %{items: metadata_tags, next_page_params: metadata_next_page_params} =
      maybe_fetch_metadata_tags(
        query_string,
        parse_possible_nil(paging_options.key[:metadata_tag]["metadata_next_page_params"]),
        ExplorerHelper.parse_boolean(paging_options.key[:metadata_tag]["end_of_tags"])
      )

    paginated_metadata_tags = page_metadata_tags(metadata_tags, paging_options)

    items =
      prepared_term
      |> search_by_string(paging_options, paginated_metadata_tags, options)
      |> order_and_page_text_search_result(paging_options)
      |> select_repo(options).all()

    ens_result = (ens_task && await_task(ens_task)) || []

    (ens_result ++ items)
    |> trim_list_and_prepare_next_page_params(
      paging_options,
      query_string,
      %{
        metadata_next_page_params: metadata_next_page_params
      },
      !is_nil(metadata_next_page_params)
    )
  end

  @doc """
  Search function used in web interface and API v2. Returns paginated search results
  """
  @spec joint_search(PagingOptions.t(), binary(), [Chain.api?() | Chain.show_scam_tokens?()]) :: {list(), map() | nil}
  def joint_search(paging_options, query_string, options \\ []) do
    query_string = String.trim(query_string)

    {search_results, next_page_params} =
      query_string
      |> prepare_search_query(prepare_search_term(query_string))
      |> search_result(paging_options, query_string, options)

    prepared_results =
      search_results
      |> Enum.map(fn result ->
        result
        |> compose_result_checksummed_address_hash()
        |> format_timestamp()
      end)

    {prepared_results, next_page_params}
  end

  defp address_hash_search_if_first_page(%PagingOptions{key: nil}, address_hash, options) do
    address_hash
    |> search_token_by_address_hash_query(options)
    |> union_all(
      ^(address_hash
        |> search_address_by_address_hash_query())
    )
    |> select_repo(options).all()
  end

  defp address_hash_search_if_first_page(_, _address_hash, _options), do: []

  defp full_hash_search_if_first_page(%PagingOptions{key: nil}, full_hash, options) do
    transaction_block_query =
      full_hash
      |> search_transaction_query()
      |> union_all(^search_block_by_hash_query(full_hash))

    transaction_block_op_query =
      if UserOperation.enabled?() do
        user_operation_query = search_user_operation_query(full_hash)

        transaction_block_query
        |> union_all(^user_operation_query)
      else
        transaction_block_query
      end

    result_query =
      if Application.get_env(:explorer, :chain_type) == :ethereum do
        blob_query = search_blob_query(full_hash)

        transaction_block_op_query
        |> union_all(^blob_query)
      else
        transaction_block_op_query
      end

    select_repo(options).all(result_query)
  end

  defp full_hash_search_if_first_page(_, _full_hash, _options), do: []

  defp order_and_page_text_search_result(query, paging_options) do
    query
    |> subquery()
    |> order_by([item],
      desc: item.priority,
      desc_nulls_last: item.certified,
      desc_nulls_last: item.circulating_market_cap,
      desc_nulls_last: item.exchange_rate,
      desc_nulls_last: item.is_verified_via_admin_panel,
      desc_nulls_last: item.holder_count,
      asc: item.order,
      asc: item.name,
      desc: item.inserted_at
    )
    |> limit(^paging_options.page_size)
  end

  defp maybe_fetch_metadata_tags(query_string, next_page_params, false) do
    metadata_task = Task.async(fn -> Metadata.search_tags_by_name(query_string, next_page_params) end)

    await_task_with_paging(metadata_task)
  end

  defp maybe_fetch_metadata_tags(_query_string, _next_page_params, true) do
    %{items: [], next_page_params: nil}
  end

  defp page_metadata_tags(tags, paging_options) do
    case (paging_options.key || %{})[:metadata_tag] do
      %{"addresses_index" => addresses_index} ->
        Enum.drop(tags, ExplorerHelper.parse_integer(addresses_index))

      _ ->
        tags
    end
  end

  defp prepare_results(query) do
    %{
      address_hash_result: Chain.string_to_address_hash(query),
      ton_address_result: Ton.parse_address(query),
      filecoin_address_result: maybe_parse_filecoin_address(query),
      full_hash_result: Chain.string_to_full_hash(query),
      non_negative_integer_result: ExplorerHelper.safe_parse_non_negative_integer(query),
      query_length: String.length(query)
    }
  end

  @type base_search_results ::
          {:address_hash, Hash.Address.t()}
          | {:ton_address, Ton.Address.t()}
          | {:full_hash, Hash.t()}
          | {:number, non_neg_integer()}
          | [{:number, non_neg_integer()}, {:text, binary()}]
          | {:text, binary()}
          | nil

  case @chain_type do
    :filecoin ->
      @type search_results :: base_search_results() | {:filecoin, any()}

    _ ->
      @type search_results :: base_search_results()
  end

  @spec match_search_result(map(), binary()) :: search_results()
  defp match_search_result(%{address_hash_result: {:ok, address_hash}}, _prepared_term),
    do: {:address_hash, address_hash}

  defp match_search_result(%{ton_address_result: {:ok, ton_address}}, _prepared_term), do: {:ton_address, ton_address}

  if @chain_type == :filecoin do
    defp match_search_result(%{filecoin_address_result: {:ok, filecoin_address}}, _prepared_term),
      do: {:filecoin, filecoin_address}
  end

  defp match_search_result(%{full_hash_result: {:ok, hash}}, _prepared_term), do: {:full_hash, hash}

  defp match_search_result(%{non_negative_integer_result: {:ok, block_number}, query_length: ql}, _prepared_term)
       when ql < @min_query_length,
       do: {:number, block_number}

  defp match_search_result(%{non_negative_integer_result: {:ok, block_number}, query_length: ql}, prepared_term)
       when ql >= @min_query_length,
       do: [{:number, block_number}, {:text, prepared_term}]

  defp match_search_result(%{query_length: ql}, prepared_term) when ql >= @min_query_length,
    do: {:text, prepared_term}

  defp match_search_result(_, _), do: nil

  @spec prepare_search_query(binary(), {:some, binary()} | :none) :: search_results()
  defp prepare_search_query(query, {:some, prepared_term}) do
    results = prepare_results(query)

    match_search_result(results, prepared_term)
  end

  defp prepare_search_query(_query, _) do
    nil
  end

  defp search_by_string(term, paging_options, metadata_tags, options) do
    tokens_query_certified =
      term
      |> search_token_query_certified(paging_options, options)

    tokens_query_not_certified =
      term
      |> search_token_query_not_certified(paging_options, options)

    metadata_tags_addresses_query = join_metadata_tags_with_addresses(metadata_tags, options)

    contracts_query = term |> search_contract_query(paging_options, options)

    labels_query = search_label_query(term, paging_options)

    from(
      tokens in subquery(tokens_query_certified),
      union_all: ^tokens_query_not_certified,
      union_all: ^metadata_tags_addresses_query,
      union_all: ^contracts_query,
      union_all: ^labels_query
    )
  end

  defp run_ens_task_if_first_page(%PagingOptions{key: nil}, query_string, options) do
    Task.async(fn -> search_ens_name(query_string, options) end)
  end

  defp run_ens_task_if_first_page(_, _query_string, _options), do: nil

  defp run_pool_task_if_first_page(%PagingOptions{key: nil}, full_hash) do
    Task.async(fn -> search_pools(to_string(full_hash)) end)
  end

  defp run_pool_task_if_first_page(_, _full_hash), do: nil

  @spec balanced_unpaginated_search_result(
          search_results(),
          PagingOptions.t(),
          binary(),
          [Chain.api?() | Chain.show_scam_tokens?()]
        ) :: list()
  defp balanced_unpaginated_search_result(nil, _paging_options, _query_string, _options), do: []

  defp balanced_unpaginated_search_result({:address_hash, address_hash}, paging_options, query_string, options) do
    tac_operation_task = Task.async(fn -> search_tac_operations(query_string, paging_options) end)

    addresses_and_tokens = address_hash_search_if_first_page(paging_options, address_hash, options)

    %{items: tac_operation_results} = await_task_with_paging(tac_operation_task)

    [addresses_and_tokens, tac_operation_results]
  end

  defp balanced_unpaginated_search_result({:ton_address, _ton_address}, paging_options, query_string, _options) do
    tac_operation_task = Task.async(fn -> search_tac_operations(query_string, paging_options) end)

    %{items: tac_operation_results} =
      await_task_with_paging(tac_operation_task)

    [tac_operation_results]
  end

  if @chain_type == :filecoin do
    defp balanced_unpaginated_search_result({:filecoin, filecoin_address}, _paging_options, _query_string, options) do
      [
        filecoin_address
        |> address_by_filecoin_id_or_robust()
        |> select_repo(options).all()
      ]
    end
  end

  defp balanced_unpaginated_search_result({:full_hash, full_hash}, paging_options, query_string, options) do
    tac_operation_task = Task.async(fn -> search_tac_operations(query_string, paging_options) end)
    pool_task = run_pool_task_if_first_page(paging_options, full_hash)
    results = full_hash_search_if_first_page(paging_options, full_hash, options)
    %{items: tac_operation_results} = await_task_with_paging(tac_operation_task)
    pool_results = (pool_task && await_task(pool_task)) || []

    [results, pool_results, tac_operation_results]
  end

  defp balanced_unpaginated_search_result({:number, block_number}, _paging_options, _query_string, options) do
    [
      block_number
      |> search_block_by_number_query()
      |> select_repo(options).all()
    ]
  end

  defp balanced_unpaginated_search_result(
         [{:number, block_number}, {:text, prepared_term}],
         paging_options,
         _query_string,
         options
       ) do
    [
      block_number |> search_block_by_number_query() |> select_repo(options).all()
      | search_by_string_balanced(prepared_term, paging_options, options, nil)
    ]
  end

  defp balanced_unpaginated_search_result({:text, prepared_term}, paging_options, query_string, options) do
    search_by_string_balanced(prepared_term, paging_options, options, query_string)
  end

  @doc """
    Search function. Differences from joint_search/4:
      1. Returns all the found categories (amount of results up to `paging_options.page_size`).
          For example if was found 50 tokens, 50 smart-contracts, 50 labels, 1 address, 1 transaction and 2 blocks (impossible, just example) and page_size=50. Then function will return:
            [1 address, 1 transaction, 2 blocks, 16 tokens, 15 smart-contracts, 15 labels]
      2. Results couldn't be paginated

    `balanced_unpaginated_search` function is used at api/v2/search/quick endpoint.
  """
  @spec balanced_unpaginated_search(PagingOptions.t(), binary(), [Chain.api?() | Chain.show_scam_tokens?()]) :: list
  def balanced_unpaginated_search(paging_options, query_string, options \\ []) do
    query_string = String.trim(query_string)
    ens_task = Task.async(fn -> search_ens_name(query_string, options) end)

    results =
      query_string
      |> prepare_search_query(prepare_search_term(query_string))
      |> balanced_unpaginated_search_result(paging_options, query_string, options)

    ens_result = await_task(ens_task)

    non_empty_lists =
      [
        ens_result | results
      ]
      |> Enum.filter(fn list -> not Enum.empty?(list) end)
      |> Enum.sort_by(fn list -> Enum.count(list) end, :asc)

    to_take =
      non_empty_lists
      |> Enum.map(fn list -> Enum.count(list) end)
      |> take_all_categories(List.duplicate(0, Enum.count(non_empty_lists)), paging_options.page_size)

    non_empty_lists
    |> Enum.zip_reduce(to_take, [], fn x, y, acc -> acc ++ Enum.take(x, y) end)
    |> Enum.map(fn result ->
      result
      |> compose_result_checksummed_address_hash()
      |> format_timestamp()
    end)
    |> Enum.sort_by(fn item -> item.priority end, :desc)
  end

  defp search_by_string_balanced(term, paging_options, options, query_string) do
    metadata_task = if query_string, do: Task.async(fn -> Metadata.search_tags_by_name(query_string, %{}) end)

    tokens_results =
      (term
       |> search_token_query_certified(paging_options, options)
       |> select_repo(options).all()) ++
        (term
         |> search_token_query_not_certified(paging_options, options)
         |> select_repo(options).all())

    contracts_results =
      term
      |> search_contract_query(paging_options, options)
      |> select_repo(options).all()

    labels_results = term |> search_label_query(paging_options) |> select_repo(options).all()

    %{items: metadata_tags} = (metadata_task && await_task_with_paging(metadata_task)) || %{items: []}

    metadata_tags_addresses =
      metadata_tags
      |> join_metadata_tags_with_addresses(options)
      |> order_by([metadata_tag: item], asc: item.id)
      |> select_repo(options).all()

    [tokens_results, contracts_results, labels_results, metadata_tags_addresses]
  end

  defp await_task(task) do
    case Task.yield(task, 5000) || Task.shutdown(task) do
      {:ok, result} ->
        result

      _ ->
        []
    end
  end

  defp await_task_with_paging(task) do
    case Task.yield(task, 5000) || Task.shutdown(task) do
      {:ok, {:ok, result}} ->
        result

      _ ->
        %{items: [], next_page_params: nil}
    end
  end

  def prepare_search_term(string) do
    case Regex.scan(~r/[a-zA-Z0-9]+/, string) do
      [_ | _] = words ->
        term_final =
          words
          |> Enum.map_join(" & ", fn [word] -> word <> ":*" end)

        {:some, term_final}

      _ ->
        :none
    end
  end

  defp search_label_query(term, paging_options) do
    label_search_fields =
      search_fields()
      |> Map.put(:address_hash, dynamic([address_to_tag: att], att.address_hash))
      |> Map.put(:type, "label")
      |> Map.put(:name, dynamic([address_tag: at], at.display_name))
      |> Map.put(:inserted_at, dynamic([address_to_tag: att], att.inserted_at))
      |> Map.put(:verified, dynamic([smart_contract: smart_contract], not is_nil(smart_contract)))
      |> Map.put(:is_smart_contract_address, dynamic([address: address], not is_nil(address.contract_code)))
      |> Map.put(:priority, 3)

    inner_query =
      from(tag in AddressTag,
        where: fragment("to_tsvector('simple', ?) @@ to_tsquery('simple', ?)", tag.display_name, ^term),
        select: tag
      )

    base_query =
      from(att in AddressToTag,
        as: :address_to_tag,
        inner_join: at in subquery(inner_query),
        as: :address_tag,
        on: att.tag_id == at.id,
        left_join: smart_contract in SmartContract,
        as: :smart_contract,
        on: att.address_hash == smart_contract.address_hash,
        left_join: address in Address,
        as: :address,
        on: att.address_hash == address.hash,
        select: ^label_search_fields
      )

    base_query
    |> apply_sorting([], @label_sorting)
    |> page_search_results(paging_options, "label")
  end

  defp search_token_query_not_certified(term, paging_options, options) do
    term
    |> search_token_by_symbol_or_name_query(paging_options, options)
    |> where([smart_contract: smart_contract], is_nil(smart_contract.certified) or not smart_contract.certified)
  end

  defp search_token_query_certified(term, paging_options, options) do
    term
    |> search_token_by_symbol_or_name_query(paging_options, options)
    |> where([smart_contract: smart_contract], smart_contract.certified)
  end

  defp search_token_by_symbol_or_name_query(term, paging_options, options) do
    base_query =
      from(token in Token,
        as: :token,
        left_join: smart_contract in SmartContract,
        as: :smart_contract,
        on: token.contract_address_hash == smart_contract.address_hash
      )

    base_query
    |> Token.apply_fts_filter(term)
    |> apply_sorting([], @token_sorting)
    |> page_search_results(paging_options, "token")
    |> ExplorerHelper.maybe_hide_scam_addresses_for_search(:contract_address_hash, options)
    |> select(^(token_search_fields() |> add_reputation_to_search_fields(options)))
  end

  defp search_token_by_address_hash_query(address_hash, options) do
    query =
      from(token in Token,
        as: :token,
        left_join: smart_contract in SmartContract,
        as: :smart_contract,
        on: token.contract_address_hash == smart_contract.address_hash,
        where: token.contract_address_hash == ^address_hash
      )

    query
    |> ExplorerHelper.maybe_hide_scam_addresses_for_search(:contract_address_hash, options)
    |> select(^(token_search_fields() |> add_reputation_to_search_fields(options)))
  end

  # Filters smart contracts by name with a prefix full-text search.
  #
  # The `simple` text search configuration is used once the corresponding index is
  # built: it doesn't stem the words, so a longer prefix of a word never matches
  # less than a shorter one (the `english` configuration stems the searched term
  # and the indexed words independently, so the stem of `entity` is not a prefix of
  # the stem of `EntityManager`). Until then, the `english` configuration is used
  # in order to utilize the legacy index.
  @spec apply_contract_name_fts_filter(Ecto.Query.t(), String.t()) :: Ecto.Query.t()
  defp apply_contract_name_fts_filter(query, term) do
    if BackgroundMigrations.get_heavy_indexes_create_smart_contracts_name_simple_fts_index_finished() do
      where(
        query,
        [smart_contract: smart_contract],
        fragment("to_tsvector('simple', ?) @@ to_tsquery('simple', ?)", smart_contract.name, ^term)
      )
    else
      where(
        query,
        [smart_contract: smart_contract],
        fragment("to_tsvector('english', ?) @@ to_tsquery(?)", smart_contract.name, ^term)
      )
    end
  end

  defp search_contract_query(term, paging_options, options) do
    contract_search_fields =
      search_fields()
      |> Map.put(:address_hash, dynamic([smart_contract: smart_contract], smart_contract.address_hash))
      |> Map.put(:type, "contract")
      |> Map.put(:name, dynamic([smart_contract: smart_contract], smart_contract.name))
      |> Map.put(:inserted_at, dynamic([smart_contract: smart_contract], smart_contract.inserted_at))
      |> Map.put(:certified, dynamic([smart_contract: smart_contract], smart_contract.certified))
      |> Map.put(:verified, true)
      |> Map.put(:is_smart_contract_address, true)
      |> Map.put(:priority, 0)
      |> add_reputation_to_search_fields(options)

    base_query = from(smart_contract in SmartContract, as: :smart_contract)

    base_query
    |> apply_contract_name_fts_filter(term)
    |> ExplorerHelper.maybe_hide_scam_addresses_for_search(:address_hash, options)
    |> select(^contract_search_fields)
    |> apply_sorting([], @contract_sorting)
    |> page_search_results(paging_options, "contract")
  end

  defp search_address_by_address_hash_query(address_hash) do
    address_search_fields =
      search_fields()
      |> Map.put(:address_hash, dynamic([address: address], address.hash))
      |> Map.put(:type, "address")
      |> Map.put(:name, dynamic([address_name: address_name], address_name.name))
      |> Map.put(:inserted_at, dynamic([address: address], address.inserted_at))
      |> Map.put(:verified, dynamic([address: address], address.verified))
      |> Map.put(:certified, dynamic([smart_contract: smart_contract], smart_contract.certified))
      |> Map.put(:is_smart_contract_address, dynamic([address: address], not is_nil(address.contract_code)))

    base_address_query()
    |> where([address: address], address.hash == ^address_hash)
    |> join(
      :left,
      [address: address],
      address_name in subquery(
        from(name in Address.Name,
          where: name.address_hash == ^address_hash,
          order_by: [desc: name.primary],
          limit: 1
        )
      ),
      on: address.hash == address_name.address_hash,
      as: :address_name
    )
    |> select(^address_search_fields)
  end

  defp base_address_query do
    from(address in Address,
      as: :address,
      left_join: smart_contract in SmartContract,
      as: :smart_contract,
      on: address.hash == smart_contract.address_hash
    )
  end

  defp search_transaction_query(hash) do
    if DenormalizationHelper.transactions_denormalization_finished?() do
      transaction_search_fields =
        search_fields()
        |> Map.put(:transaction_hash, dynamic([transaction: transaction], transaction.hash))
        |> Map.put(:block_hash, dynamic([transaction: transaction], transaction.block_hash))
        |> Map.put(:type, "transaction")
        |> Map.put(:block_number, dynamic([transaction: transaction], transaction.block_number))
        |> Map.put(:inserted_at, dynamic([transaction: transaction], transaction.inserted_at))
        |> Map.put(:timestamp, dynamic([transaction: transaction], transaction.block_timestamp))

      from(transaction in Transaction,
        as: :transaction,
        where: transaction.hash == ^hash,
        select: ^transaction_search_fields
      )
    else
      transaction_search_fields =
        search_fields()
        |> Map.put(:transaction_hash, dynamic([transaction: transaction], transaction.hash))
        |> Map.put(:block_hash, dynamic([transaction: transaction], transaction.block_hash))
        |> Map.put(:type, "transaction")
        |> Map.put(:block_number, dynamic([transaction: transaction], transaction.block_number))
        |> Map.put(:inserted_at, dynamic([transaction: transaction], transaction.inserted_at))
        |> Map.put(:timestamp, dynamic([block: block], block.timestamp))

      from(transaction in Transaction,
        as: :transaction,
        left_join: block in Block,
        as: :block,
        on: transaction.block_hash == block.hash,
        where: transaction.hash == ^hash,
        select: ^transaction_search_fields
      )
    end
  end

  defp search_user_operation_query(term) do
    user_operation_search_fields =
      search_fields()
      |> Map.put(:user_operation_hash, dynamic([user_operation: user_operation], user_operation.hash))
      |> Map.put(:block_hash, dynamic([user_operation: user_operation], user_operation.block_hash))
      |> Map.put(:type, "user_operation")
      |> Map.put(:inserted_at, dynamic([user_operation: user_operation], user_operation.inserted_at))
      |> Map.put(:block_number, dynamic([user_operation: user_operation], user_operation.block_number))
      |> Map.put(:timestamp, dynamic([block: block], block.timestamp))

    from(user_operation in UserOperation,
      as: :user_operation,
      left_join: block in Block,
      as: :block,
      on: user_operation.block_hash == block.hash,
      where: user_operation.hash == ^term,
      select: ^user_operation_search_fields
    )
  end

  defp search_blob_query(term) do
    blob_search_fields =
      search_fields()
      |> Map.put(:blob_hash, dynamic([blob: blob], blob.hash))
      |> Map.put(:type, "blob")
      |> Map.put(:inserted_at, dynamic([blob: blob], blob.inserted_at))

    from(blob in Blob,
      as: :blob,
      where: blob.hash == ^term,
      select: ^blob_search_fields
    )
  end

  defp search_block_by_hash_query(hash) do
    search_block_base_query()
    |> where([block: block], block.hash == ^hash)
  end

  defp search_block_by_number_query(number) do
    search_block_base_query()
    |> where([block: block], block.number == ^number)
  end

  defp search_block_base_query do
    block_search_fields =
      search_fields()
      |> Map.put(:block_hash, dynamic([block: block], block.hash))
      |> Map.put(:type, "block")
      |> Map.put(:block_number, dynamic([block: block], block.number))
      |> Map.put(:inserted_at, dynamic([block: block], block.inserted_at))
      |> Map.put(:timestamp, dynamic([block: block], block.timestamp))
      |> Map.put(:priority, 3)

    from(block in Block,
      as: :block,
      select: ^block_search_fields
    )
  end

  defp join_metadata_tags_with_addresses(metadata_tags, options) do
    address_base_query = from(address in Address, as: :address)

    prepared_tags =
      metadata_tags
      |> Enum.with_index()
      |> Enum.map(fn {tag, index} -> {index, tag.hash.bytes, tag.metadata, tag.addresses_index} end)

    address_base_query
    |> join(
      :right,
      [address: address],
      tag in ^subquery(
        from(tag in fragment("unnest(?::metadata_tag_record[])", ^prepared_tags),
          select: %{
            id: tag.id,
            address_hash: tag.address_hash,
            metadata: tag.metadata,
            addresses_index: tag.addresses_index
          }
        )
      ),
      as: :metadata_tag,
      on: address.hash == tag.address_hash
    )
    |> ExplorerHelper.maybe_hide_scam_addresses_for_search(:hash, options)
    |> select(^(metadata_tags_search_fields() |> add_reputation_to_search_fields(options)))
  end

  defp page_search_results(
         query,
         %PagingOptions{
           key: %{
             label: %{
               "name" => name,
               "inserted_at" => inserted_at
             }
           },
           page_size: page_size
         },
         "label"
       ) do
    query
    |> page_with_sorting(
      %PagingOptions{
        key: %{
          display_name: name,
          inserted_at: inserted_at
        },
        page_size: page_size
      },
      [],
      [{:asc, :display_name, :address_tag}, {:desc, :inserted_at, :address_to_tag}]
    )
  end

  defp page_search_results(
         query,
         %PagingOptions{
           key: %{
             contract: %{
               "certified" => certified,
               "name" => name,
               "inserted_at" => inserted_at
             }
           },
           page_size: page_size
         },
         "contract"
       ) do
    query
    |> page_with_sorting(
      %PagingOptions{
        key: %{
          certified: parse_possible_nil(certified),
          name: parse_possible_nil(name),
          inserted_at: inserted_at
        },
        page_size: page_size
      },
      [],
      [
        {:desc_nulls_last, :certified, :smart_contract},
        {:asc, :name, :smart_contract},
        {:desc, :inserted_at, :smart_contract}
      ]
    )
  end

  defp page_search_results(
         query,
         %PagingOptions{
           key: %{
             token: %{
               "circulating_market_cap" => circulating_market_cap,
               "fiat_value" => fiat_value,
               "is_verified_via_admin_panel" => is_verified_via_admin_panel,
               "holder_count" => holders_count,
               "name" => name,
               "inserted_at" => inserted_at
             }
           },
           page_size: page_size
         },
         "token"
       ) do
    query
    |> page_with_sorting(
      %PagingOptions{
        key: %{
          circulating_market_cap: parse_possible_nil(circulating_market_cap),
          fiat_value: parse_possible_nil(fiat_value),
          is_verified_via_admin_panel: parse_possible_nil(is_verified_via_admin_panel),
          holder_count: parse_possible_nil(holders_count),
          name: name,
          inserted_at: inserted_at
        },
        page_size: page_size
      },
      [],
      [
        {:desc_nulls_last, :circulating_market_cap, :token},
        {:desc_nulls_last, :fiat_value, :token},
        {:desc_nulls_last, :is_verified_via_admin_panel, :token},
        {:desc_nulls_last, :holder_count, :token},
        {:asc, :name, :token},
        {:desc, :inserted_at, :token}
      ]
    )
  end

  defp page_search_results(query, %PagingOptions{page_size: page_size}, _query_type),
    do: limit(query, ^page_size)

  defp take_all_categories([], taken_lengths, _remained), do: taken_lengths

  defp take_all_categories(lengths, taken_lengths, remained) do
    non_zero_count = count_non_zero(lengths)

    target = if(remained < non_zero_count, do: 1, else: div(remained, non_zero_count))

    {lengths_updated, %{result: taken_lengths_reversed}} =
      Enum.map_reduce(lengths, %{result: [], sum: 0}, fn el, acc ->
        taken =
          cond do
            acc[:sum] >= remained ->
              0

            el < target ->
              el

            true ->
              target
          end

        {el - taken, %{result: [taken | acc[:result]], sum: acc[:sum] + taken}}
      end)

    taken_lengths =
      taken_lengths
      |> Enum.zip_reduce(Enum.reverse(taken_lengths_reversed), [], fn x, y, acc -> [x + y | acc] end)
      |> Enum.reverse()

    remained = remained - Enum.sum(taken_lengths_reversed)

    if remained > 0 and count_non_zero(lengths_updated) > 0 do
      take_all_categories(lengths_updated, taken_lengths, remained)
    else
      taken_lengths
    end
  end

  defp count_non_zero(list) do
    Enum.reduce(list, 0, fn el, acc -> acc + if el > 0, do: 1, else: 0 end)
  end

  defp compose_result_checksummed_address_hash(result) do
    if result.address_hash do
      result
      |> Map.put(:address_hash, Address.checksum(result.address_hash))
    else
      result
    end
  end

  # For some reasons timestamp for blocks and transactions returns as ~N[2023-06-25 19:39:47.339493]
  defp format_timestamp(result) do
    if result.timestamp do
      result
      |> Map.put(:timestamp, DateTime.from_naive!(result.timestamp, "Etc/UTC"))
    else
      result
    end
  end

  defp search_ens_name(search_query, options) do
    case search_ens_name_in_bens(search_query) do
      {ens_result, nil} ->
        [
          merge_address_search_result_with_ens_info(nil, ens_result)
        ]

      {ens_result, address_hash} ->
        [
          address_hash
          |> search_address_by_address_hash_query()
          |> select_repo(options).all()
          |> merge_address_search_result_with_ens_info(ens_result)
        ]

      _ ->
        []
    end
  end

  defp search_tac_operations(search_query, paging_options) do
    case paging_options do
      %PagingOptions{key: %{tac_operation: nil}} -> {:ok, %{items: [], next_page_params: nil}}
      %PagingOptions{key: %{tac_operation: page_params}} -> do_search_tac_operations(search_query, page_params)
      _ -> do_search_tac_operations(search_query, nil)
    end
  end

  defp do_search_tac_operations(search_query, page_params) do
    case TACOperationLifecycle.get_operations_by_id_or_sender_or_transaction_hash(search_query, page_params) do
      {:ok, %{items: operations, next_page_params: next_page_params}} ->
        {:ok,
         %{
           items:
             Enum.map(operations, fn operation ->
               search_fields()
               |> Map.merge(%{
                 type: "tac_operation",
                 tac_operation: operation,
                 address_hash: nil,
                 timestamp: nil
               })
             end),
           next_page_params: next_page_params
         }}

      error ->
        error
    end
  end

  defp search_pools(pool_id) do
    case ContractsInfo.get_pools_by_id(pool_id) do
      {:ok, pools} ->
        Enum.map(pools, fn pool ->
          search_fields()
          |> Map.merge(%{
            type: "pool",
            pool: pool,
            address_hash: nil,
            timestamp: nil
          })
        end)

      _ ->
        []
    end
  end

  @doc """
  Try to resolve ENS domain via BENS
  """
  @spec search_ens_name_in_bens(binary()) ::
          nil
          | {%{
               address_hash: binary() | nil,
               expiry_date: any(),
               name: any(),
               names_count: non_neg_integer(),
               protocol: any(),
               protocol_dapp_url: binary() | nil,
               protocol_dapp_logo: binary() | nil
             }, Hash.Address.t() | nil}
  def search_ens_name_in_bens(search_query) do
    trimmed_query = String.trim(search_query)

    with true <- trimmed_query != "",
         true <- String.length(trimmed_query) >= @min_query_length,
         true <- Regex.match?(~r/[A-Za-z0-9-]+/, trimmed_query),
         %{address_hash: address_hash_string_or_nil} = result <- ens_domain_name_lookup(trimmed_query),
         address_hash <- address_hash_string_or_nil && Chain.string_to_address_hash_or_nil(address_hash_string_or_nil) do
      {result, address_hash}
    else
      _ ->
        nil
    end
  end

  defp merge_address_search_result_with_ens_info(nil, ens_info) do
    search_fields()
    |> Map.put(:address_hash, nil)
    |> Map.put(:type, "ens_domain")
    |> Map.put(:ens_info, ens_info)
    |> Map.put(:timestamp, nil)
    |> Map.put(:priority, 4)
  end

  defp merge_address_search_result_with_ens_info([], ens_info) do
    search_fields()
    |> Map.put(:address_hash, ens_info[:address_hash])
    |> Map.put(:type, "ens_domain")
    |> Map.put(:ens_info, ens_info)
    |> Map.put(:timestamp, nil)
    |> Map.put(:priority, 4)
  end

  defp merge_address_search_result_with_ens_info([address], ens_info) do
    address
    |> compose_result_checksummed_address_hash()
    |> Map.put(:type, "ens_domain")
    |> Map.put(:ens_info, ens_info)
    |> Map.put(:priority, 4)
  end

  defp search_fields do
    %{
      address_hash: dynamic(type(^nil, :binary)),
      transaction_hash: dynamic(type(^nil, :binary)),
      user_operation_hash: dynamic(type(^nil, :binary)),
      blob_hash: dynamic(type(^nil, :binary)),
      block_hash: dynamic(type(^nil, :binary)),
      type: nil,
      name: nil,
      symbol: nil,
      holder_count: nil,
      inserted_at: nil,
      block_number: 0,
      icon_url: nil,
      token_type: nil,
      timestamp: dynamic(type(^nil, :utc_datetime_usec)),
      verified: nil,
      certified: nil,
      exchange_rate: nil,
      total_supply: nil,
      circulating_market_cap: nil,
      priority: 0,
      is_verified_via_admin_panel: nil,
      order: 0,
      metadata: dynamic(type(^nil, :map)),
      addresses_index: 0,
      reputation: "ok",
      is_smart_contract_address: nil
    }
  end

  defp token_search_fields do
    search_fields()
    |> Map.put(:address_hash, dynamic([token: token], token.contract_address_hash))
    |> Map.put(:type, "token")
    |> Map.put(:name, dynamic([token: token], token.name))
    |> Map.put(:symbol, dynamic([token: token], token.symbol))
    |> Map.put(:holder_count, dynamic([token: token], token.holder_count))
    |> Map.put(:inserted_at, dynamic([token: token], token.inserted_at))
    |> Map.put(:icon_url, dynamic([token: token], token.icon_url))
    |> Map.put(:token_type, dynamic([token: token], token.type))
    |> Map.put(:exchange_rate, dynamic([token: token], token.fiat_value))
    |> Map.put(:total_supply, dynamic([token: token], token.total_supply))
    |> Map.put(:circulating_market_cap, dynamic([token: token], token.circulating_market_cap))
    |> Map.put(:is_verified_via_admin_panel, dynamic([token: token], token.is_verified_via_admin_panel))
    |> Map.put(:verified, dynamic([smart_contract: smart_contract], not is_nil(smart_contract)))
    |> Map.put(:certified, dynamic([smart_contract: smart_contract], smart_contract.certified))
    |> Map.put(:is_smart_contract_address, true)
    |> Map.put(:priority, 2)
  end

  defp metadata_tags_search_fields do
    search_fields()
    |> Map.put(:address_hash, dynamic([metadata_tag: tag], tag.address_hash))
    |> Map.put(:metadata, dynamic([metadata_tag: tag], tag.metadata))
    |> Map.put(:type, "metadata_tag")
    |> Map.put(:inserted_at, dynamic([address: address], address.inserted_at))
    |> Map.put(:order, dynamic([metadata_tag: tag], tag.id))
    |> Map.put(:addresses_index, dynamic([metadata_tag: tag], tag.addresses_index))
    |> Map.put(:verified, dynamic([address: address], address.verified))
    |> Map.put(:is_smart_contract_address, dynamic([address: address], not is_nil(address.contract_code)))
    |> Map.put(:priority, 1)
  end

  defp add_reputation_to_search_fields(search_fields, options) do
    if ExplorerHelper.force_show_scam_addresses?(options) do
      search_fields
      |> Map.put(
        :reputation,
        dynamic([sabm: sabm], fragment("CASE WHEN ? THEN ? ELSE ? END", is_nil(sabm.address_hash), "ok", "scam"))
      )
    else
      search_fields
    end
  end

  @paginated_types [
    "label",
    "contract",
    "token",
    "metadata_tag",
    "tac_operation",
    :label,
    :contract,
    :token,
    :metadata_tag,
    :tac_operation
  ]

  defp trim_list_and_prepare_next_page_params(
         items,
         %PagingOptions{page_size: page_size, key: prev_options},
         query,
         metadata_tags_params,
         microservice_task_next_page?
       )
       when length(items) > page_size - 1 or microservice_task_next_page? do
    {items, first_element_of_the_next_page} =
      case Enum.split(items, page_size - 1) do
        {items, [first_element_of_the_next_page | _]} -> {items, first_element_of_the_next_page}
        {items, []} -> {items, nil}
      end

    prev_options = prev_options || %{}

    base_params =
      Map.merge(
        %{next_page_params_type: "search", q: query},
        prev_options
      )

    {paging_options, _types} =
      items
      |> Enum.reverse()
      |> Enum.reduce_while({base_params, @paginated_types}, fn
        _item, {_paging_options, []} = acc ->
          {:halt, acc}

        item, {paging_options, types} = acc ->
          if item.type in types do
            {:cont,
             {Map.put(
                paging_options,
                item.type,
                paging_params(
                  item,
                  Map.put(metadata_tags_params, :first_element_of_the_next_page, first_element_of_the_next_page)
                )
              ), List.delete(types, item.type)}}
          else
            {:cont, acc}
          end
      end)

    {items, paging_options}
  end

  defp trim_list_and_prepare_next_page_params(
         items,
         _paging_options,
         _query,
         _metadata_tags_params,
         _metadata_tags_next_page?
       ),
       do: {items, nil}

  defp paging_params(
         %{
           name: name,
           inserted_at: inserted_at,
           type: "label"
         },
         _
       ) do
    inserted_at_datetime = DateTime.to_iso8601(inserted_at)

    %{
      name: name,
      inserted_at: inserted_at_datetime
    }
  end

  defp paging_params(
         %{
           circulating_market_cap: circulating_market_cap,
           exchange_rate: exchange_rate,
           is_verified_via_admin_panel: is_verified_via_admin_panel,
           holder_count: holders_count,
           name: name,
           inserted_at: inserted_at,
           type: "token"
         },
         _
       ) do
    inserted_at_datetime = DateTime.to_iso8601(inserted_at)

    %{
      circulating_market_cap: circulating_market_cap,
      fiat_value: exchange_rate,
      is_verified_via_admin_panel: is_verified_via_admin_panel,
      holder_count: holders_count,
      name: name,
      inserted_at: inserted_at_datetime
    }
  end

  defp paging_params(
         %{
           certified: certified,
           name: name,
           inserted_at: inserted_at,
           type: "contract"
         },
         _
       ) do
    inserted_at_datetime = DateTime.to_iso8601(inserted_at)

    %{
      certified: certified,
      name: name,
      inserted_at: inserted_at_datetime
    }
  end

  defp paging_params(
         %{
           address_hash: address_hash,
           type: "metadata_tag",
           addresses_index: addresses_index,
           metadata: %{"slug" => slug}
         },
         %{
           metadata_next_page_params: metadata_next_page_params,
           first_element_of_the_next_page: first_element_of_the_next_page
         }
       ) do
    next_page_params =
      if(metadata_tag?(first_element_of_the_next_page),
        do: metadata_tag_to_paging_params(first_element_of_the_next_page),
        else: metadata_next_page_params
      )

    %{
      address_hash: address_hash,
      metadata_next_page_params:
        if(metadata_tag?(first_element_of_the_next_page),
          do: metadata_tag_to_paging_params(first_element_of_the_next_page),
          else: metadata_next_page_params
        ),
      end_of_tags: is_nil(next_page_params),
      addresses_index:
        if(metadata_tag?(first_element_of_the_next_page) && first_element_of_the_next_page[:metadata]["slug"] == slug,
          do: addresses_index + 1,
          else: 0
        )
    }
  end

  defp paging_params(
         %{type: "tac_operation", tac_operation: %{"timestamp" => timestamp}},
         _
       ) do
    %{page_token: timestamp |> DateTime.from_iso8601() |> elem(1) |> DateTime.to_unix()}
  end

  defp metadata_tag_to_paging_params(%{metadata: metadata}) do
    %{page_token: "#{metadata["ordinal"]},#{metadata["slug"]},#{metadata["tagType"]}", page_size: 50}
  end

  defp metadata_tag?(%{type: "metadata_tag"}), do: true
  defp metadata_tag?(_), do: false

  @doc """
  Parses paging options from the given parameters when the `next_page_params_type` is "search".

  ## Parameters

    - paging_params: A map containing the paging parameters, including "next_page_params_type".

  ## Returns

  A keyword list with paging options, where key is the map with the parsed paging options.
  """
  @spec parse_paging_options(map()) :: [paging_options: PagingOptions.t()]
  def parse_paging_options(%{next_page_params_type: "search"} = paging_params) do
    key =
      Enum.reduce(@paginated_types, %{}, fn type, acc ->
        if Map.has_key?(paging_params, type) do
          Map.put(acc, type, paging_options(paging_params[type]))
        else
          acc
        end
      end)

    [paging_options: %{default_paging_options() | key: key}]
  end

  def parse_paging_options(_) do
    [paging_options: default_paging_options()]
  end

  defp paging_options(paging_options) when is_map(paging_options) do
    paging_options
  end

  defp paging_options(_), do: nil

  defp parse_possible_nil(""), do: nil
  defp parse_possible_nil("null"), do: nil
  defp parse_possible_nil(other), do: other

  @spec maybe_parse_filecoin_address(binary()) ::
          :ignore
          | {:ok, Explorer.Chain.Filecoin.IDAddress.t()}
          | {:ok, Explorer.Chain.Filecoin.NativeAddress.t()}
          | :error
  def maybe_parse_filecoin_address(string)

  if @chain_type == :filecoin do
    def maybe_parse_filecoin_address(string) do
      # credo:disable-for-lines:2 Credo.Check.Design.AliasUsage
      id_address_result = Explorer.Chain.Filecoin.IDAddress.cast(string)
      native_address_result = Explorer.Chain.Filecoin.NativeAddress.cast(string)

      cond do
        match?({:ok, _id_address}, id_address_result) ->
          id_address_result

        match?({:ok, _native_address}, native_address_result) ->
          native_address_result

        true ->
          :error
      end
    end
  else
    def maybe_parse_filecoin_address(_), do: :ignore
  end

  @spec address_by_filecoin_id_or_robust(
          Explorer.Chain.Filecoin.IDAddress.t()
          | Explorer.Chain.Filecoin.NativeAddress.t()
        ) :: Ecto.Query.t() | nil
  def address_by_filecoin_id_or_robust(address)

  if @chain_type == :filecoin do
    def address_by_filecoin_id_or_robust(%Explorer.Chain.Filecoin.IDAddress{} = id) do
      base_filecoin_address_query()
      |> where([address], address.filecoin_id == ^id)
    end

    def address_by_filecoin_id_or_robust(%Explorer.Chain.Filecoin.NativeAddress{} = robust) do
      base_filecoin_address_query()
      |> where([address], address.filecoin_robust == ^robust)
    end

    defp base_filecoin_address_query do
      address_search_fields =
        search_fields()
        |> Map.put(:address_hash, dynamic([address: address], address.hash))
        |> Map.put(:type, "address")
        |> Map.put(:name, dynamic([address_name: address_name], address_name.name))
        |> Map.put(:inserted_at, dynamic([address: address], address.inserted_at))
        |> Map.put(:verified, dynamic([address: address], address.verified))
        |> Map.put(:certified, dynamic([smart_contract: smart_contract], smart_contract.certified))
        |> Map.put(:is_smart_contract_address, dynamic([address: address], not is_nil(address.contract_code)))

      base_address_query()
      |> join(
        :left,
        [address: address],
        address_name in Address.Name,
        on: address.hash == address_name.address_hash,
        as: :address_name
      )
      |> select(^address_search_fields)
    end
  else
    def address_by_filecoin_id_or_robust(_), do: nil
  end
end
