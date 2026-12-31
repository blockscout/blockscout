# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.SmartContract.Proxy.Models.Implementation do
  @moduledoc """
  The representation of proxy smart-contract implementation.
  """

  require Logger

  use Explorer.Schema
  use Utils.CompileTimeEnvHelper, chain_type: [:explorer, :chain_type]

  import Ecto.Query,
    only: [
      from: 2,
      select: 3,
      where: 3
    ]

  alias Explorer.{Chain, Repo}
  alias Explorer.Chain.{Address, Hash, SmartContract}
  alias Explorer.Chain.Cache.Counters.AverageBlockTime
  alias Explorer.Chain.SmartContract.Proxy
  alias Explorer.Chain.SmartContract.Proxy.{CloneWithImmutableArguments, EIP1167, EIP7702, ERC7760, MinimalProxy}
  alias Timex.Duration

  @proxy_types [
    :eip1167,
    :eip1967,
    :eip1822,
    :eip1967_oz,
    :eip1967_beacon,
    :master_copy,
    :basic_implementation,
    :basic_get_implementation,
    :comptroller,
    :eip2535,
    :clone_with_immutable_arguments,
    :eip7702,
    :resolved_delegate_proxy,
    :erc7760,
    :minimal_proxy,
    :erc8167
  ]

  # Proxy types whose implementation address is embedded into the proxy bytecode,
  # so that it's resolved without requests to the JSON RPC node. The order must
  # match the order of the resolvers in `Explorer.Chain.SmartContract.Proxy`.
  # EIP-7702 is not here: see `upsert_eip7702_implementations/1`.
  @bytecode_resolvers [
    {EIP1167, :eip1167},
    {CloneWithImmutableArguments, :clone_with_immutable_arguments},
    {MinimalProxy, :minimal_proxy}
  ]

  @bytecode_proxy_types Enum.map(@bytecode_resolvers, &elem(&1, 1))

  @typedoc """
  * `proxy_address_hash` - proxy `smart_contract` address hash.
  * `proxy_type` - type of the proxy.
  * `address_hashes` - array of implementation `smart_contract` address hashes. Proxy can contain multiple implementations at once.
  * `names` - array of implementation `smart_contract` names.
  * `conflicting_proxy_types` - other proxy types detected at the same address.
  * `conflicting_address_hashes` - arrays of implementation address hashes, one per conflicting proxy type. The shorter
    ones are padded with `nil`s, because a multidimensional array in the DB must be rectangular.
  """
  @primary_key false
  typed_schema "proxy_implementations" do
    field(:proxy_address_hash, Hash.Address, primary_key: true, null: false)

    # the order matches order of enum values in the DB
    field(:proxy_type, Ecto.Enum, values: @proxy_types, null: true)

    field(:address_hashes, {:array, Hash.Address}, null: false)
    field(:names, {:array, :string}, null: false)
    field(:conflicting_proxy_types, {:array, Ecto.Enum}, values: @proxy_types, null: true)
    field(:conflicting_address_hashes, {:array, {:array, Hash.Address}}, null: true)

    has_many(:addresses, Address, foreign_key: :hash, references: :address_hashes)
    has_many(:smart_contracts, SmartContract, foreign_key: :address_hash, references: :address_hashes)
    has_many(:conflicting_addresses, Address, foreign_key: :hash, references: :conflicting_address_hashes)

    belongs_to(
      :address,
      Address,
      foreign_key: :proxy_address_hash,
      references: :hash,
      define_field: false
    )

    timestamps()
  end

  def changeset(%__MODULE__{} = proxy_implementation, attrs) do
    proxy_implementation
    |> cast(attrs, [
      :proxy_address_hash,
      :proxy_type,
      :address_hashes,
      :names,
      :conflicting_proxy_types,
      :conflicting_address_hashes
    ])
    |> validate_required([
      :proxy_address_hash,
      :address_hashes,
      :names
    ])
    |> unique_constraint([:proxy_address_hash])
  end

  @doc """
  Returns all implementations for the given smart-contract address hash
  """
  @spec get_proxy_implementations(Hash.Address.t() | nil, Keyword.t()) :: __MODULE__.t() | nil
  def get_proxy_implementations(proxy_address_hash, options \\ [api?: true]) do
    proxy_address_hash
    |> get_proxy_implementations_query()
    |> Chain.select_repo(options).one()
  end

  @doc """
  Returns all implementations for the given smart-contract address hashes
  """
  @spec get_proxy_implementations_for_multiple_proxies([Hash.Address.t()], Keyword.t()) :: [__MODULE__.t()]
  def get_proxy_implementations_for_multiple_proxies(proxy_address_hashes, options \\ [])

  def get_proxy_implementations_for_multiple_proxies([], _), do: []

  def get_proxy_implementations_for_multiple_proxies(proxy_address_hashes, options) do
    proxy_address_hashes
    |> get_proxy_implementations_by_multiple_hashes_query()
    |> Chain.select_repo(options).all()
  end

  @doc """
  Returns the last implementation updated_at for the given smart-contract address hash
  """
  @spec get_proxy_implementation_updated_at(Hash.Address.t() | nil, Keyword.t()) :: DateTime.t() | nil
  def get_proxy_implementation_updated_at(proxy_address_hash, options) do
    proxy_address_hash
    |> get_proxy_implementations_query()
    |> select([p], p.updated_at)
    |> Chain.select_repo(options).one()
  end

  defp get_proxy_implementations_query(proxy_address_hash) do
    from(
      p in __MODULE__,
      where: p.proxy_address_hash == ^proxy_address_hash
    )
  end

  defp get_proxy_implementations_by_multiple_hashes_query(proxy_address_hashes) do
    from(
      p in __MODULE__,
      where: p.proxy_address_hash in ^proxy_address_hashes
    )
  end

  @doc """
  Returns implementation address, name and proxy type for the given SmartContract
  """
  @spec get_implementation(any(), any()) :: t() | nil
  def get_implementation(smart_contract, options \\ [])

  def get_implementation(
        %SmartContract{metadata_from_verified_bytecode_twin: true} = smart_contract,
        options
      ) do
    get_implementation(
      %{
        updated: smart_contract,
        implementation_updated_at: nil,
        implementation_address_fetched?: false,
        refetch_necessity_checked?: false
      },
      options
    )
  end

  def get_implementation(
        %SmartContract{
          address_hash: address_hash
        } = smart_contract,
        options
      ) do
    proxy_implementations = get_proxy_implementations(address_hash, options)
    implementation_updated_at = proxy_implementations && proxy_implementations.updated_at

    {updated_smart_contract, implementation_address_fetched?} =
      if implementation_refetch_necessary?(proxy_implementations, smart_contract) do
        {smart_contract_with_bytecode_twin, implementation_address_fetched?} =
          SmartContract.address_hash_to_smart_contract_with_bytecode_twin(address_hash, options)

        if smart_contract_with_bytecode_twin do
          {smart_contract_with_bytecode_twin, implementation_address_fetched?}
        else
          {smart_contract, implementation_address_fetched?}
        end
      else
        if implementation_updated_at do
          {smart_contract, true}
        else
          {smart_contract, false}
        end
      end

    get_implementation(
      %{
        updated: updated_smart_contract,
        implementation_updated_at: implementation_updated_at,
        implementation_address_fetched?: implementation_address_fetched?,
        refetch_necessity_checked?: true
      },
      options
    )
  end

  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def get_implementation(
        %{
          updated: %SmartContract{address_hash: address_hash} = smart_contract,
          implementation_updated_at: _implementation_updated_at,
          implementation_address_fetched?: implementation_address_fetched?,
          refetch_necessity_checked?: refetch_necessity_checked?
        },
        options
      ) do
    proxy_implementations = get_proxy_implementations(address_hash, options)

    if fetch_implementation?(
         implementation_address_fetched?,
         refetch_necessity_checked?,
         proxy_implementations,
         smart_contract
       ) do
      get_implementation_address_hash_task =
        Task.async(fn ->
          # Here and only here we fetch implementations for the given address
          # using requests to the JSON RPC node for known proxy patterns
          result = Proxy.fetch_implementation_address_hash(address_hash, options)

          callback = Keyword.get(options, :callback, nil)
          uid = Keyword.get(options, :uid)

          callback && callback.(result, uid)

          result
        end)

      timeout =
        Keyword.get(options, :timeout, Application.get_env(:explorer, :proxy)[:implementation_data_fetching_timeout])

      case Task.yield(get_implementation_address_hash_task, timeout) ||
             Task.ignore(get_implementation_address_hash_task) do
        {:ok, :empty} ->
          nil

        {:ok, :error} ->
          proxy_implementations

        {:ok, %__MODULE__{} = result} ->
          result

        _ ->
          proxy_implementations
      end
    else
      proxy_implementations
    end
  end

  def get_implementation(_, _), do: nil

  defp fetch_implementation?(
         implementation_address_fetched?,
         refetch_necessity_checked?,
         proxy_implementations,
         smart_contract
       ) do
    (!implementation_address_fetched? || !refetch_necessity_checked?) &&
      implementation_refetch_necessary?(proxy_implementations, smart_contract)
  end

  # Decides whether the cached implementations row needs to be refetched. Empty
  # cached results ("not a proxy") for smart-contracts verified on the address
  # itself are kept for a much longer TTL than positive ones: a verified
  # non-proxy contract is unlikely to become a proxy, so re-probing all known
  # proxy patterns via JSON-RPC on every regular cache expiry is wasted work on
  # the hot path of API requests.
  @spec implementation_refetch_necessary?(__MODULE__.t() | nil, SmartContract.t() | nil) :: boolean()
  defp implementation_refetch_necessary?(nil, _smart_contract), do: true

  defp implementation_refetch_necessary?(%__MODULE__{} = proxy_implementations, smart_contract) do
    if Enum.empty?(proxy_implementations.address_hashes) && verified_on_this_address?(smart_contract) do
      ttl = Application.get_env(:explorer, :proxy)[:empty_cached_implementation_data_ttl] || get_fresh_time_distance()

      implementation_data_stale?(proxy_implementations.updated_at, ttl)
    else
      check_implementation_refetch_necessity(proxy_implementations.updated_at)
    end
  end

  # Smart-contract verified on the address itself: loaded from the DB and not a
  # bytecode twin substitute built for an unverified address.
  defp verified_on_this_address?(%SmartContract{__meta__: %Ecto.Schema.Metadata{state: :loaded}} = smart_contract) do
    !smart_contract.metadata_from_verified_bytecode_twin
  end

  defp verified_on_this_address?(_), do: false

  @doc """
    Function checks by timestamp if new implementation fetching needed
  """
  @spec check_implementation_refetch_necessity(Calendar.datetime() | nil) :: boolean()
  def check_implementation_refetch_necessity(nil), do: true

  def check_implementation_refetch_necessity(timestamp) do
    implementation_data_stale?(timestamp, get_fresh_time_distance())
  end

  defp implementation_data_stale?(timestamp, ttl) do
    if Application.get_env(:explorer, :proxy)[:caching_implementation_data_enabled] do
      now = DateTime.utc_now()

      timestamp
      |> DateTime.add(ttl, :millisecond)
      |> DateTime.compare(now) != :gt
    else
      true
    end
  end

  @doc """
    Returns time interval in milliseconds in which fetched proxy info is not needed to be refetched
  """
  @spec get_fresh_time_distance() :: integer()
  def get_fresh_time_distance do
    average_block_time = get_average_block_time_for_implementation_refetch()

    case average_block_time do
      0 ->
        Application.get_env(:explorer, :proxy)[:fallback_cached_implementation_data_ttl]

      time ->
        round(time)
    end
  end

  defp get_average_block_time_for_implementation_refetch do
    if Application.get_env(:explorer, :proxy)[:implementation_data_ttl_via_avg_block_time] do
      case AverageBlockTime.average_block_time() do
        {:error, :disabled} ->
          0

        duration ->
          duration
          |> Duration.to_milliseconds()
      end
    else
      0
    end
  end

  @doc """
  Saves proxy's implementation into the DB
  """
  @spec save_implementation_data(
          %{
            proxy_address_hash: Hash.Address.t(),
            address_hashes: [Hash.Address.t()],
            proxy_type: atom() | nil,
            conflicting_proxy_types: [atom()] | nil,
            conflicting_address_hashes: [[Hash.Address.t()]] | nil
          },
          Keyword.t()
        ) :: __MODULE__.t() | :error
  def save_implementation_data(proxy_implementations, options) do
    implementation_names_map = implementation_names_map(proxy_implementations.address_hashes, options)
    implementation_names = proxy_implementations.address_hashes |> Enum.map(&Map.get(implementation_names_map, &1))

    case upsert_implementations(proxy_implementations |> Map.put(:names, implementation_names)) do
      {:ok, result} ->
        result

      {:error, error} ->
        Logger.error("Error while upserting proxy implementations data into the DB: #{inspect(error)}")
        :error
    end
  end

  # Names of the verified implementations or of their verified bytecode twins
  @spec implementation_names_map([Hash.Address.t()], Keyword.t()) :: %{Hash.Address.t() => String.t() | nil}
  defp implementation_names_map(implementation_address_hashes, options) do
    # `contract_code_md5` is only an index key for locating bytecode twin candidates:
    # MD5 collisions are cheap to produce, so the twin's bytecode itself must be equal.
    verified_twins_query =
      from(
        smart_contract in SmartContract,
        inner_join: twin_address in assoc(smart_contract, :address),
        select: %{
          name: smart_contract.name,
          contract_code_md5: smart_contract.contract_code_md5,
          contract_code: twin_address.contract_code
        }
      )

    query =
      from(
        address in Address,
        where: address.hash in ^implementation_address_hashes,
        left_join: s1 in assoc(address, :smart_contract),
        left_join: s2 in subquery(verified_twins_query),
        on:
          fragment("md5(?)", address.contract_code) == s2.contract_code_md5 and
            address.contract_code == s2.contract_code and is_nil(s1),
        select: {address.hash, fragment("COALESCE(?, ?)", s1.name, s2.name)}
      )

    query
    |> Chain.select_repo(options).all()
    |> Enum.into(%{})
  end

  @spec upsert_implementations(%{
          proxy_address_hash: Hash.Address.t(),
          address_hashes: [Hash.Address.t()],
          proxy_type: atom() | nil,
          conflicting_proxy_types: [atom()] | nil,
          conflicting_address_hashes: [[Hash.Address.t()]] | nil,
          names: [String.t()]
        }) :: {:ok, Ecto.Schema.t()} | {:error, Ecto.Changeset.t()}
  defp upsert_implementations(proxy_implementations) do
    %__MODULE__{}
    |> changeset(pad_conflicting_address_hashes(proxy_implementations))
    |> Repo.insert(on_conflict: on_conflict(), conflict_target: [:proxy_address_hash], allow_stale: true)
  end

  defp pad_conflicting_address_hashes(%{conflicting_address_hashes: [_ | _] = nested_address_hashes} = params) do
    max_length = nested_address_hashes |> Enum.map(&Enum.count/1) |> Enum.max()

    padded_address_hashes =
      Enum.map(nested_address_hashes, fn address_hashes ->
        address_hashes ++ List.duplicate(nil, max_length - Enum.count(address_hashes))
      end)

    %{params | conflicting_address_hashes: padded_address_hashes}
  end

  defp pad_conflicting_address_hashes(params), do: params

  # The update deliberately runs even when the data is unchanged: a successful
  # re-probe must bump `updated_at`, otherwise cached results (including empty
  # "not a proxy" ones) are considered stale forever after the first TTL window
  # and every subsequent request re-probes the proxy patterns via JSON-RPC.
  defp on_conflict do
    from(
      proxy_implementations in __MODULE__,
      update: [
        set: [
          proxy_type: fragment("EXCLUDED.proxy_type"),
          address_hashes: fragment("EXCLUDED.address_hashes"),
          names: fragment("EXCLUDED.names"),
          conflicting_proxy_types: fragment("EXCLUDED.conflicting_proxy_types"),
          conflicting_address_hashes: fragment("EXCLUDED.conflicting_address_hashes"),
          inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", proxy_implementations.inserted_at),
          updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", proxy_implementations.updated_at)
        ]
      ]
    )
  end

  @doc """
  Deletes all proxy implementations associated with the given proxy address hashes.

  ## Parameters

    - `address_hashes` (binary): The list of proxy address hashes whose implementations
      should be deleted.

  ## Returns

    - `{count, nil}`: A tuple where `count` is the number of records deleted.

  This function uses a query to find all proxy implementations matching the
  provided `address_hashes` and deletes them from the database.
  """
  @spec delete_implementations([Hash.Address.t()]) :: {non_neg_integer(), nil}
  def delete_implementations(address_hashes) do
    __MODULE__
    |> where([proxy_implementations], proxy_implementations.proxy_address_hash in ^address_hashes)
    |> Repo.delete_all()
  end

  @doc """
  Upserts multiple EIP-7702 proxy records for given addresses.

  ## Parameters

    - `addresses`: The list of addresses to upsert EIP-7702 proxy records for.

  ## Returns

    - `{count, nil}`: A tuple where `count` is the number of records updated.
  """
  @spec upsert_eip7702_implementations([Address.t()]) :: {non_neg_integer(), nil | []}
  def upsert_eip7702_implementations(addresses) do
    now = DateTime.utc_now()

    records =
      addresses
      |> Repo.preload(:smart_contract)
      |> Enum.flat_map(fn address ->
        case EIP7702.quick_resolve_implementations(address) do
          {:ok, [delegate_address_hash]} ->
            # credo:disable-for-lines:2 Credo.Check.Refactor.Nesting
            name =
              case address do
                %{smart_contract: %{name: name}} -> name
                _ -> nil
              end

            [
              %{
                proxy_address_hash: address.hash,
                proxy_type: :eip7702,
                address_hashes: [delegate_address_hash],
                names: [name],
                inserted_at: now,
                updated_at: now
              }
            ]

          _ ->
            []
        end
      end)

    Repo.insert_all(__MODULE__, records,
      on_conflict: eip7702_on_conflict(),
      conflict_target: [:proxy_address_hash]
    )
  end

  defp eip7702_on_conflict do
    from(
      proxy_implementations in __MODULE__,
      update: [
        set: [
          address_hashes: fragment("EXCLUDED.address_hashes"),
          names: fragment("EXCLUDED.names"),
          conflicting_proxy_types: fragment("EXCLUDED.conflicting_proxy_types"),
          conflicting_address_hashes: fragment("EXCLUDED.conflicting_address_hashes"),
          inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", proxy_implementations.inserted_at),
          updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", proxy_implementations.updated_at)
        ]
      ],
      where:
        fragment("EXCLUDED.proxy_type = ?", proxy_implementations.proxy_type) and
          (fragment("EXCLUDED.address_hashes <> ?", proxy_implementations.address_hashes) or
             fragment("EXCLUDED.names <> ?", proxy_implementations.names) or
             fragment(
               "EXCLUDED.conflicting_proxy_types IS DISTINCT FROM ?",
               proxy_implementations.conflicting_proxy_types
             ) or
             fragment(
               "EXCLUDED.conflicting_address_hashes IS DISTINCT FROM ?",
               proxy_implementations.conflicting_address_hashes
             ))
    )
  end

  @doc """
  Upserts proxy records for those of the given addresses whose bytecode alone
  reveals the implementation address (EIP-1167 and similar minimal proxies).

  It is called when the bytecode is imported and makes no requests to the JSON
  RPC node. Addresses with any other bytecode are skipped: their proxy type is
  detected on demand.

  The given addresses only select the candidates: the ones with a bytecode. The
  records are built from the current address rows, which are locked until the
  records are written: another import can replace the bytecode after the caller's
  one is committed, and its record must not be overwritten with an outdated one.
  The rows locked by another transaction are skipped instead of being waited for,
  and are resolved on demand.

  A record of one of these proxy types is deleted when the current bytecode of
  its address doesn't resolve anymore (the contract is destroyed or re-created
  with another bytecode).

  A database failure is logged and not raised: the bytecode is already committed
  at this point, and the missing records are resolved on demand.

  ## Parameters

    - `addresses`: The list of imported addresses, or `nil` if there are none.

  ## Returns

    - `{count, nil}`: A tuple where `count` is the number of records inserted or updated.
  """
  @spec upsert_bytecode_implementations([Address.t()] | nil) :: {non_neg_integer(), nil}
  def upsert_bytecode_implementations(nil), do: {0, nil}

  def upsert_bytecode_implementations(addresses) do
    case addresses |> Enum.filter(& &1.contract_code) |> Enum.map(& &1.hash) do
      [] ->
        {0, nil}

      address_hashes ->
        {:ok, result} =
          Repo.transaction(fn ->
            locked_addresses = lock_addresses(address_hashes)
            resolved_proxies = Enum.flat_map(locked_addresses, &resolve_by_bytecode/1)

            delete_outdated_bytecode_implementations(locked_addresses, resolved_proxies)
            insert_bytecode_implementations(resolved_proxies)
          end)

        result
    end
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.error("Error while upserting bytecode proxy implementations into the DB: #{Exception.message(error)}")

      {0, nil}
  end

  # An ERC-7760 proxy is resolved on demand with requests to the JSON RPC node.
  # Its bytecode can be followed by arbitrary data, which the minimal proxy
  # heuristic must not take an implementation address from.
  defp resolve_by_bytecode(address) do
    if ERC7760.bytecode_match?(address), do: [], else: resolve_by_bytecode_resolvers(address)
  end

  defp resolve_by_bytecode_resolvers(%Address{hash: proxy_address_hash} = address) do
    Enum.find_value(@bytecode_resolvers, [], fn {module, proxy_type} ->
      case module.quick_resolve_implementations(address, proxy_type) do
        # a contract can't be its own implementation
        {:ok, [^proxy_address_hash]} -> []
        {:ok, [implementation_address_hash]} -> [{proxy_address_hash, proxy_type, implementation_address_hash}]
        _ -> nil
      end
    end)
  end

  # `FOR SHARE` conflicts with updates of the rows, so the bytecode can't change
  # until the end of the transaction. `SKIP LOCKED` never waits for the imports
  # which are updating the rows: waiting could stall the caller or deadlock with
  # an import that updates the addresses in another order.
  defp lock_addresses(address_hashes) do
    Repo.all(
      from(address in Address,
        where: address.hash in ^address_hashes,
        select: struct(address, [:hash, :contract_code]),
        order_by: address.hash,
        lock: "FOR SHARE SKIP LOCKED"
      )
    )
  end

  # Deletes the bytecode proxy records of the locked addresses whose current
  # bytecode doesn't resolve to an implementation
  defp delete_outdated_bytecode_implementations(locked_addresses, resolved_proxies) do
    resolved_address_hashes = MapSet.new(resolved_proxies, &elem(&1, 0))

    case locked_addresses |> Enum.map(& &1.hash) |> Enum.reject(&MapSet.member?(resolved_address_hashes, &1)) do
      [] ->
        {0, nil}

      address_hashes ->
        Repo.delete_all(
          from(proxy_implementations in __MODULE__,
            where:
              proxy_implementations.proxy_address_hash in ^address_hashes and
                proxy_implementations.proxy_type in ^@bytecode_proxy_types
          )
        )
    end
  end

  defp insert_bytecode_implementations([]), do: {0, nil}

  # Expects the proxies ordered by the address hash: the same locking order in
  # concurrent upserts prevents deadlocks
  defp insert_bytecode_implementations(resolved_proxies) do
    now = DateTime.utc_now()

    names_map =
      resolved_proxies
      |> Enum.map(&elem(&1, 2))
      |> Enum.uniq()
      |> implementation_names_map([])

    records =
      Enum.map(resolved_proxies, fn {proxy_address_hash, proxy_type, implementation_address_hash} ->
        %{
          proxy_address_hash: proxy_address_hash,
          proxy_type: proxy_type,
          address_hashes: [implementation_address_hash],
          names: [Map.get(names_map, implementation_address_hash)],
          inserted_at: now,
          updated_at: now
        }
      end)

    Repo.insert_all(__MODULE__, records,
      on_conflict: bytecode_on_conflict(),
      conflict_target: [:proxy_address_hash]
    )
  end

  # Unlike `on_conflict/0`, doesn't rewrite the records which are already correct:
  # `updated_at` is refreshed on demand.
  defp bytecode_on_conflict do
    from(
      proxy_implementations in on_conflict(),
      where:
        fragment("EXCLUDED.proxy_type IS DISTINCT FROM ?", proxy_implementations.proxy_type) or
          fragment("EXCLUDED.address_hashes <> ?", proxy_implementations.address_hashes)
    )
  end

  @doc """
  Returns proxy's implementation names
  """
  @spec names(Address.t() | nil) :: String.t() | [String.t()]
  def names(_proxy_address, options \\ [])

  def names(proxy_address, options) when not is_nil(proxy_address) do
    proxy_implementations = get_proxy_implementations(proxy_address.hash, options)

    if proxy_implementations do
      proxy_implementations.names
    else
      []
    end
  end

  def names(_, _), do: []

  @doc """
  Fetches and associates smart contracts for a nested list of address hashes.

  This function takes a nested list of address hashes (`nested_address_hashes`), queries the database
  for smart contracts matching the flattened list of address hashes, and then maps the results back
  to the original nested structure. Each address hash is associated with its corresponding smart
  contract, if found.

  ## Parameters

    - `nested_address_hashes`: A nested list of address hashes (e.g., `[[hash1, hash2], [hash3]]`).

  ## Returns

    - A list of tuples where each tuple contains:
      - The original list of address hashes.
      - A list of smart contracts corresponding to the address hashes.

  """
  @spec smart_contract_association_for_implementations([Hash.Address.t()]) :: [
          {[Hash.Address.t()], [SmartContract.t() | nil]}
        ]
  def smart_contract_association_for_implementations(nested_address_hashes) do
    query =
      from(smart_contract in SmartContract, where: smart_contract.address_hash in ^List.flatten(nested_address_hashes))

    smart_contracts_map =
      query
      |> Repo.replica().all()
      |> Map.new(&{&1.address_hash, &1})

    for address_hashes <- nested_address_hashes,
        smart_contracts when not is_nil(smart_contracts) <- address_hashes |> Enum.map(&smart_contracts_map[&1]) do
      {address_hashes, smart_contracts}
    end
  end

  if @chain_type == :filecoin do
    @doc """
    Fetches associated addresses for Filecoin based on the provided nested IDs.

    This function is used in Ecto preload to retrieve addresses for proxy implementations.

    ## Parameters

      - nested_ids: A list of nested IDs for which the associated addresses need to be fetched.

    ## Returns

      - A list of associated addresses for the given nested IDs.
    """
    def addresses_association_for_filecoin(nested_ids) do
      # conflicting address hashes are padded with `nil`s
      address_hashes = nested_ids |> List.flatten() |> Enum.reject(&is_nil/1)
      query = from(address in Address, where: address.hash in ^address_hashes)

      addresses_map =
        query
        |> Repo.replica().all()
        |> Map.new(&{&1.hash, &1})

      for ids <- nested_ids,
          address when not is_nil(address) <- ids |> List.flatten() |> Enum.map(&addresses_map[&1]) do
        {ids, address}
      end
    end

    @doc """
    Returns the association for proxy implementations.

    This function is used to retrieve the proxy_implementations associations for address

    ## Examples

      iex> Explorer.Chain.SmartContract.Proxy.Models.Implementation.proxy_implementations_association()
      [
        proxy_implementations: [
          addresses: &Explorer.Chain.SmartContract.Proxy.Models.Implementation.addresses_association_for_filecoin/1,
          conflicting_addresses: &Explorer.Chain.SmartContract.Proxy.Models.Implementation.addresses_association_for_filecoin/1
        ]
      ]
    """
    @spec proxy_implementations_association() :: [
            proxy_implementations: [addresses: fun(), conflicting_addresses: fun()]
          ]
    def proxy_implementations_association do
      [proxy_implementations: proxy_implementations_addresses_association()]
    end

    @doc """
    Returns the association of proxy implementation addresses.

    This function is used to retrieve the addresses associations for proxy

    ## Examples

      iex> Explorer.Chain.SmartContract.Proxy.Models.Implementation.proxy_implementations_addresses_association()
      [
        addresses: &Explorer.Chain.SmartContract.Proxy.Models.Implementation.addresses_association_for_filecoin/1,
        conflicting_addresses: &Explorer.Chain.SmartContract.Proxy.Models.Implementation.addresses_association_for_filecoin/1
      ]

    """
    @spec proxy_implementations_addresses_association() :: [addresses: fun(), conflicting_addresses: fun()]
    def proxy_implementations_addresses_association do
      [
        addresses: &__MODULE__.addresses_association_for_filecoin/1,
        conflicting_addresses: &__MODULE__.addresses_association_for_filecoin/1
      ]
    end

    def proxy_implementations_smart_contracts_association do
      [
        proxy_implementations: [
          addresses: &__MODULE__.addresses_association_for_filecoin/1,
          conflicting_addresses: &__MODULE__.addresses_association_for_filecoin/1,
          smart_contracts: &__MODULE__.smart_contract_association_for_implementations/1
        ]
      ]
    end
  else
    @doc """
    Returns the association for proxy implementations.

    This function is used to retrieve the proxy_implementations associations for address

    ## Examples

      iex> Explorer.Chain.SmartContract.Proxy.Models.Implementation.proxy_implementations_association()
      :proxy_implementations

    """
    @spec proxy_implementations_association() :: :proxy_implementations
    def proxy_implementations_association do
      :proxy_implementations
    end

    @doc """
    Returns the association of proxy implementation addresses.

    This function is used to retrieve the addresses associations for proxy.
    (Returns [] since in chain types other than Filecoin, the addresses are not needed to preload)

    ## Examples

      iex> Explorer.Chain.SmartContract.Proxy.Models.Implementation.proxy_implementations_addresses_association()
      []

    """
    @spec proxy_implementations_addresses_association() :: []
    def proxy_implementations_addresses_association do
      []
    end

    def proxy_implementations_smart_contracts_association do
      [proxy_implementations: [smart_contracts: &__MODULE__.smart_contract_association_for_implementations/1]]
    end
  end
end
