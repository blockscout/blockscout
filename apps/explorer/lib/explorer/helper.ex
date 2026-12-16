# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Helper do
  @moduledoc """
  Auxiliary common functions.
  """

  import Ecto.Query
  import Explorer.Chain.SmartContract, only: [burn_address_hash_string: 0]

  alias ABI.TypeDecoder
  alias EthereumJSONRPC.Utility.RangesHelper
  alias Explorer.Chain
  alias Explorer.Chain.{Address.Reputation, Address.ScamBadgeToAddress, Data, Hash, Wei}
  alias Explorer.Chain.Cache.ScamAddresses
  alias Redix.URI, as: RedixURI

  require Logger

  @max_safe_integer round(:math.pow(2, 63)) - 1

  @spec decode_data(binary() | map(), list()) :: list() | nil
  def decode_data("0x", types) do
    for _ <- types, do: nil
  end

  def decode_data("0x" <> encoded_data, types) do
    decode_data(encoded_data, types)
  end

  def decode_data(%Data{} = data, types) do
    data
    |> Data.to_string()
    |> decode_data(types)
  end

  def decode_data(encoded_data, types) do
    encoded_data
    |> Base.decode16!(case: :mixed)
    |> TypeDecoder.decode_raw(types)
  end

  @doc """
  Takes an Ethereum hash and converts it to a standard 20-byte address by
  truncating the leading zeroes. If the input is `nil`, it returns the burn
  address.

  ## Parameters
  - `address_hash` (`EthereumJSONRPC.hash()` | `Hash.t()` | `nil`): The full address hash to
    be truncated, or `nil`.

  ## Returns
  - `EthereumJSONRPC.address()`: The truncated address or the burn address if
    the input is `nil`.

  ## Examples

      iex> truncate_address_hash("0x000000000000000000000000abcdef1234567890abcdef1234567890abcdef")
      "0xabcdef1234567890abcdef1234567890abcdef"

      iex> truncate_address_hash(%Explorer.Chain.Hash{byte_count: 32, bytes: <<0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 66, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7>>})
      "0x4200000000000000000000000000000000000007"

      iex> truncate_address_hash(nil)
      "0x0000000000000000000000000000000000000000"
  """
  @spec truncate_address_hash(EthereumJSONRPC.hash() | Hash.t() | nil) :: EthereumJSONRPC.address()
  def truncate_address_hash(address_hash)

  def truncate_address_hash(%Hash{} = address_hash) do
    address_hash
    |> Hash.to_string()
    |> truncate_address_hash()
  end

  def truncate_address_hash(nil), do: burn_address_hash_string()

  def truncate_address_hash("0x000000000000000000000000" <> truncated_hash) do
    "0x#{truncated_hash}"
  end

  @doc """
    Safely parses a string or integer into an integer value.

    Handles both string and integer inputs:
    - For string input: Converts only if the entire string represents a valid integer
    - For integer input: Returns the integer as is
    - For any other input: Returns nil

    ## Parameters
    - `int_or_string`: A binary string containing an integer or an integer value

    ## Returns
    - The parsed integer if successful
    - `nil` if the input is invalid or contains non-integer characters
  """
  @spec parse_integer(binary() | integer()) :: integer() | nil
  def parse_integer(int_or_string)

  def parse_integer(integer_string) when is_binary(integer_string) do
    case Integer.parse(integer_string) do
      {integer, ""} -> integer
      _ -> nil
    end
  end

  def parse_integer(value) when is_integer(value) do
    value
  end

  def parse_integer(_integer_string), do: nil

  @doc """
  Parses number from hex string or decimal number string
  """
  @spec parse_number(binary() | nil) :: integer() | nil
  def parse_number(nil), do: nil

  def parse_number(number) when is_integer(number) do
    number
  end

  def parse_number("0x" <> hex_number) do
    {number, ""} = Integer.parse(hex_number, 16)

    number
  end

  def parse_number(""), do: 0

  def parse_number(string_number) do
    {number, ""} = Integer.parse(string_number, 10)

    number
  end

  @doc """
    Converts a string to an integer, ensuring it's non-negative and within the
    acceptable range for database insertion.

    ## Examples

        iex> safe_parse_non_negative_integer("0")
        {:ok, 0}

        iex> safe_parse_non_negative_integer("-1")
        {:error, :negative_integer}

        iex> safe_parse_non_negative_integer("27606393966689717254124294199939478533331961967491413693980084341759630764504")
        {:error, :too_big_integer}
  """
  @spec safe_parse_non_negative_integer(String.t(), integer()) ::
          {:ok, integer()} | {:error, :negative_integer | :too_big_integer | :invalid_integer}
  def safe_parse_non_negative_integer(string, max_safe_integer \\ @max_safe_integer) do
    case Integer.parse(string) do
      {num, ""} ->
        case num do
          _ when num > max_safe_integer -> {:error, :too_big_integer}
          _ when num < 0 -> {:error, :negative_integer}
          _ -> {:ok, num}
        end

      _ ->
        {:error, :invalid_integer}
    end
  end

  @doc """
    Function to preload a `struct` for each element of the `list`.
    You should specify a primary key for a `struct` in `references_field`,
    and the list element's foreign key in `foreign_key_field`.
    Results will be placed to `preload_field`
  """
  @spec custom_preload(list(map()), keyword(), atom(), atom(), atom(), atom()) :: list()
  def custom_preload(
        list,
        options,
        struct,
        foreign_key_field,
        references_field,
        preload_field,
        preload_field_association \\ []
      ) do
    to_fetch_from_db = list |> Enum.map(& &1[foreign_key_field]) |> Enum.uniq()

    associated_elements =
      struct
      |> where([t], field(t, ^references_field) in ^to_fetch_from_db)
      |> preload(^preload_field_association)
      |> Chain.select_repo(options).all()
      |> Enum.reduce(%{}, fn el, acc -> Map.put(acc, Map.from_struct(el)[references_field], el) end)

    Enum.map(list, fn el -> Map.put(el, preload_field, associated_elements[el[foreign_key_field]]) end)
  end

  @doc """
  Decode json
  """
  @spec decode_json(any(), boolean()) :: map() | list() | {:error, any()} | nil
  def decode_json(data, error_as_tuple? \\ false)

  def decode_json(nil, _), do: nil

  def decode_json(data, error_as_tuple?) do
    if String.valid?(data) do
      safe_decode_json(data, error_as_tuple?)
    else
      data
      |> :unicode.characters_to_binary(:latin1)
      |> safe_decode_json(error_as_tuple?)
    end
  end

  defp safe_decode_json(data, error_as_tuple?) do
    case Utils.JSON.decode(data) do
      {:ok, decoded} -> decoded
      {:error, reason} -> if error_as_tuple?, do: {:error, reason}, else: %{error: data}
    end
  end

  @doc """
  Checks if input is a valid URL
  """
  @spec validate_url(String.t() | nil) :: {:ok, String.t()} | :error
  def validate_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: nil} -> :error
      _ -> {:ok, url}
    end
  end

  def validate_url(_), do: :error

  @doc """
  Compare two values and returns either :lt, :eq or :gt.

  Please be careful: this function compares arguments using `<` and `>`,
  hence it should not be used to compare structures (for instance %DateTime{} or %Decimal{}).
  """
  @spec compare(term(), term()) :: :lt | :eq | :gt
  def compare(a, b) do
    cond do
      a < b -> :lt
      a > b -> :gt
      true -> :eq
    end
  end

  @doc """
  Conditionally hides scam addresses in the given query.

  ## Parameters

    - query: The Ecto query to be modified.
    - address_hash_key: The key used to identify address hash field in the query to join with base query table on.

  ## Returns

  The modified query with scam addresses hidden, if applicable.
  """
  @spec maybe_hide_scam_addresses_with_select(nil | Ecto.Query.t(), atom(), [
          Chain.paging_options() | Chain.api?() | Chain.show_scam_tokens?()
        ]) :: Ecto.Query.t() | nil
  def maybe_hide_scam_addresses_with_select(nil, _address_hash_key, _options), do: nil

  def maybe_hide_scam_addresses_with_select(query, address_hash_key, options) do
    cond do
      Application.get_env(:block_scout_web, :hide_scam_addresses) && !options[:show_scam_tokens?] ->
        query
        |> join(:left, [q], sabm in ScamBadgeToAddress, as: :sabm, on: sabm.address_hash == field(q, ^address_hash_key))
        |> where([sabm: sabm], is_nil(sabm.address_hash))
        |> select_merge([q], %{reputation: %Reputation{reputation: "ok"}})

      Application.get_env(:block_scout_web, :hide_scam_addresses) && options[:show_scam_tokens?] ->
        query
        |> join(:left, [q], sabm in ScamBadgeToAddress, as: :sabm, on: sabm.address_hash == field(q, ^address_hash_key))
        |> select_merge([q, sabm: sabm], %{
          reputation: %Reputation{
            reputation: fragment("CASE WHEN ? THEN ? ELSE ? END", is_nil(sabm.address_hash), "ok", "scam")
          }
        })

      true ->
        query
        |> select_merge([q], %{reputation: %Reputation{reputation: "ok"}})
    end
  end

  @doc """
  Conditionally hides scam addresses in the given query, does not select the reputation field.

  Accepts two forms for the address hash locator:
  - `atom()` — a field key on the query's root binding, e.g. `:to_address_hash`.
  - `{binding, field}` tuple — a named binding already present in the query plus its hash
    field, e.g. `{:to_address, :hash}`. Use this form when the addresses table is already
    joined; it lets the query planner use the binding's join statistics for better index
    selection.
  """
  @spec maybe_hide_scam_addresses(
          nil | Ecto.Query.t(),
          atom() | {atom(), atom()},
          [Chain.paging_options() | Chain.api?() | Chain.show_scam_tokens?()]
        ) :: Ecto.Query.t() | nil
  def maybe_hide_scam_addresses(nil, _address_hash_key, _options), do: nil

  def maybe_hide_scam_addresses(query, address_hash_key, options) when is_atom(address_hash_key) do
    cond do
      Application.get_env(:block_scout_web, :hide_scam_addresses) && !options[:show_scam_tokens?] ->
        query
        |> join(:left, [q], sabm in ScamBadgeToAddress, as: :sabm, on: sabm.address_hash == field(q, ^address_hash_key))
        |> where([sabm: sabm], is_nil(sabm.address_hash))

      Application.get_env(:block_scout_web, :hide_scam_addresses) && options[:show_scam_tokens?] ->
        query

      true ->
        query
    end
  end

  def maybe_hide_scam_addresses(query, {named_binding, hash_field}, options) do
    cond do
      Application.get_env(:block_scout_web, :hide_scam_addresses) && !options[:show_scam_tokens?] ->
        query
        |> join(:left, [{^named_binding, address}], sabm in ScamBadgeToAddress,
          as: :sabm,
          on: sabm.address_hash == field(address, ^hash_field)
        )
        |> where([sabm: sabm], is_nil(sabm.address_hash))

      Application.get_env(:block_scout_web, :hide_scam_addresses) && options[:show_scam_tokens?] ->
        query

      true ->
        query
    end
  end

  @doc """
  Conditionally hides scam addresses in the given query for token transfers.
  If query already has a named binding :token, it MUST be an inner join with the token table.

  The filter takes the form `Explorer.Chain.Cache.ScamAddresses.token_transfers_filter/0`
  chooses for the chain:

  * `:anti_join` — an inner join with the token table and an anti-join with
    scam_address_badge_mappings. PostgreSQL estimates the anti-join from distinct
    counts alone and assumes that every token is a scam one once there are at
    least as many scam addresses as distinct tokens. Anti-joining through the
    token table rather than token_transfers.token_contract_address_hash (10k
    distinct values against 50k scam addresses on the chain this was tuned on)
    keeps the estimate sane while tokens outnumber scam addresses. The planner then
    walks the (block_number DESC, log_index DESC) index and stops at the LIMIT
    (~5ms instead of ~1500s).

  * `:not_exists` — the same inner join with the token table and a NOT EXISTS
    filter on the badges, for chains with fewer tokens than scam addresses,
    where the anti-join is estimated at a single row and every transfer of
    every token is read and sorted. `OFFSET 0` keeps PostgreSQL from turning the
    subquery back into an anti-join, so it is planned with a fixed 0.5
    selectivity and checked per row by primary key. That gives up hashing and
    parallel plans, which is why it is not used where the anti-join is
    estimated well.

  Both forms join the token table, because a token transfer is not guaranteed
  to have a token row and the form can change at runtime: without the join the
  same request would return different rows depending on the planner's
  statistics.
  """
  @spec maybe_hide_scam_addresses_for_token_transfers(nil | Ecto.Query.t(), [
          Chain.paging_options() | Chain.api?() | Chain.show_scam_tokens?()
        ]) :: Ecto.Query.t() | nil
  def maybe_hide_scam_addresses_for_token_transfers(nil, _options), do: nil

  def maybe_hide_scam_addresses_for_token_transfers(query, options) do
    if hide_scam_token_transfers?(options) do
      hide_scam_token_transfers(query, ScamAddresses.token_transfers_filter())
    else
      query
    end
  end

  @doc """
  Conditionally hides the token transfers of scam tokens like
  `maybe_hide_scam_addresses_for_token_transfers/2`, but without the join with the
  token table: the badges are looked up by the token contract address of the
  token transfer itself, always with the `:not_exists` filter.

  It is for the queries that read a bounded number of token transfers, where the
  filter's estimate doesn't drive the plan. The join costs a lookup in the token
  table per token transfer, and the lookup of a token updated often walks its
  row versions not vacuumed yet, which takes up to seconds for the popular
  tokens. A token transfer without a token row is kept, as it is with scam
  addresses shown.
  """
  @spec maybe_hide_scam_addresses_for_token_transfers_without_token_join(Ecto.Query.t(), [
          Chain.show_scam_tokens?()
        ]) :: Ecto.Query.t()
  def maybe_hide_scam_addresses_for_token_transfers_without_token_join(query, options) do
    if hide_scam_token_transfers?(options) do
      where_token_is_not_scam(query)
    else
      query
    end
  end

  defp hide_scam_token_transfers?(options) do
    Application.get_env(:block_scout_web, :hide_scam_addresses) && !options[:show_scam_tokens?]
  end

  defp hide_scam_token_transfers(query, :anti_join) do
    query
    |> maybe_join_token_table()
    |> join(:left, [token: token], sabm in ScamBadgeToAddress,
      as: :sabm,
      on: sabm.address_hash == token.contract_address_hash
    )
    |> where([sabm: sabm], is_nil(sabm.address_hash))
  end

  defp hide_scam_token_transfers(query, :not_exists) do
    query
    |> maybe_join_token_table()
    |> where_token_is_not_scam()
  end

  defp where_token_is_not_scam(query) do
    where(
      query,
      [tt],
      fragment(
        "NOT EXISTS (SELECT 1 FROM scam_address_badge_mappings AS sabm WHERE sabm.address_hash = ? OFFSET 0)",
        tt.token_contract_address_hash
      )
    )
  end

  defp maybe_join_token_table(query) do
    if has_named_binding?(query, :token) do
      query
    else
      join(query, :inner, [tt], token in assoc(tt, :token), as: :token)
    end
  end

  @doc """
  Conditionally hides scam addresses in the given query, does not select the reputation field.
  """
  @spec maybe_hide_scam_addresses_for_search(nil | Ecto.Query.t(), atom(), [
          Chain.paging_options() | Chain.api?() | Chain.show_scam_tokens?()
        ]) :: Ecto.Query.t() | nil
  def maybe_hide_scam_addresses_for_search(nil, _address_hash_key, _options), do: nil

  def maybe_hide_scam_addresses_for_search(query, address_hash_key, options) do
    cond do
      Application.get_env(:block_scout_web, :hide_scam_addresses) && !options[:show_scam_tokens?] ->
        query
        |> join(:left, [q], sabm in ScamBadgeToAddress, as: :sabm, on: sabm.address_hash == field(q, ^address_hash_key))
        |> where([sabm: sabm], is_nil(sabm.address_hash))

      Application.get_env(:block_scout_web, :hide_scam_addresses) && options[:show_scam_tokens?] ->
        query
        |> join(:left, [q], sabm in ScamBadgeToAddress, as: :sabm, on: sabm.address_hash == field(q, ^address_hash_key))

      true ->
        query
    end
  end

  @doc """
  Function used for identify cases when user explicitly requests to show scam addresses and there are enabled scam addresses in the application.
  """
  @spec force_show_scam_addresses?(keyword()) :: boolean()
  def force_show_scam_addresses?(options) do
    Application.get_env(:block_scout_web, :hide_scam_addresses) && options[:show_scam_tokens?]
  end

  @doc """
  Checks if a specified time interval has passed since a given datetime.

  This function compares the given datetime plus the interval against the current
  time. It returns `true` if the interval has passed, or the number of seconds
  remaining if it hasn't.

  ## Parameters
  - `sent_at`: The reference datetime, or `nil`.
  - `interval`: The time interval in milliseconds.

  ## Returns
  - `true` if the interval has passed or if `sent_at` is `nil`.
  - An integer representing the number of seconds remaining in the interval if it
    hasn't passed yet.
  """
  @spec check_time_interval(DateTime.t() | nil, integer()) :: true | integer()
  def check_time_interval(nil, _interval), do: true

  def check_time_interval(sent_at, interval) do
    now = DateTime.utc_now()

    if sent_at
       |> DateTime.add(interval, :millisecond)
       |> DateTime.compare(now) != :gt do
      true
    else
      sent_at
      |> DateTime.add(interval, :millisecond)
      |> DateTime.diff(now, :second)
    end
  end

  @doc """
  Retrieves the host URL for the BlockScoutWeb application.

  This function fetches the host URL from the application's configuration,
  specifically from the `:block_scout_web` application's `BlockScoutWeb.Endpoint`
  configuration.

  ## Returns
  A string containing the host URL for the BlockScoutWeb application.
  """
  @spec get_app_host :: String.t()
  def get_app_host do
    Application.get_env(:block_scout_web, BlockScoutWeb.Endpoint)[:url][:host]
  end

  @doc """
  Converts `Explorer.Chain.Hash.t()` or string hash to DB-acceptable format.
  For example "0xabcdef1234567890abcdef1234567890abcdef" -> "\\xabcdef1234567890abcdef1234567890abcdef"
  """
  @spec hash_to_query_string(Hash.t() | String.t()) :: String.t()
  def hash_to_query_string(hash) do
    s_hash =
      hash
      |> to_string()
      |> String.trim_leading("0")

    "\\#{s_hash}"
  end

  def parse_boolean("true"), do: true
  def parse_boolean("false"), do: false

  def parse_boolean(true), do: true
  def parse_boolean(false), do: false

  def parse_boolean(_), do: false

  @doc """
  Adds 0x at the beginning of the binary hash, if it is not already there.
  """
  @spec add_0x_prefix(input) :: output
        when input: nil | :error | binary() | Hash.t() | [input],
             output: nil | :error | binary() | [output]
  def add_0x_prefix(nil), do: nil

  def add_0x_prefix(:error), do: :error

  def add_0x_prefix(binary_hashes) when is_list(binary_hashes) do
    binary_hashes
    |> Enum.map(fn binary_hash -> add_0x_prefix(binary_hash) end)
  end

  def add_0x_prefix(%Hash{bytes: bytes}) do
    "0x" <> Base.encode16(bytes, case: :lower)
  end

  def add_0x_prefix(binary_hash) when is_binary(binary_hash) do
    if String.starts_with?(binary_hash, "0x") and String.printable?(binary_hash) do
      binary_hash
    else
      "0x" <> Base.encode16(binary_hash, case: :lower)
    end
  end

  @doc """
  Converts an integer to its hexadecimal string representation prefixed with "0x".

  The resulting hexadecimal string is in lowercase.

  ## Parameters

    - `integer` (integer): The integer to be converted to a hexadecimal string.

  ## Returns

    - `binary()`: A string representing the hexadecimal value of the input integer, prefixed with "0x".

  ## Examples

      iex> Explorer.Helper.integer_to_hex(255)
      "0x00ff"

      iex> Explorer.Helper.integer_to_hex(4096)
      "0x1000"

  """
  @spec integer_to_hex(integer()) :: binary()
  def integer_to_hex(integer), do: "0x" <> String.downcase(Integer.to_string(integer, 16))

  @doc """
  Converts a `Decimal` value to its hexadecimal representation.

  ## Parameters

    - `decimal` (`Decimal.t()`): The decimal value to be converted.

  ## Returns

    - `binary()`: The hexadecimal representation of the given decimal value.
    - `nil`: If the conversion fails.

  ## Examples

      iex> decimal_to_hex(Decimal.new(255))
      "0xff"

      iex> decimal_to_hex(Decimal.new(0))
      "0x0"

      iex> decimal_to_hex(nil)
      nil
  """
  @spec decimal_to_hex(Decimal.t()) :: binary() | nil
  def decimal_to_hex(decimal) do
    decimal
    |> Decimal.to_integer()
    |> integer_to_hex()
  end

  @doc """
  Converts a `DateTime` struct to its hexadecimal representation.

  If the input is `nil`, the function returns `nil`.

  ## Parameters

    - `datetime`: A `DateTime` struct or `nil`.

  ## Returns

    - A binary string representing the hexadecimal value of the Unix timestamp
      of the given `DateTime`, or `nil` if the input is `nil`.

  ## Examples

      iex> datetime = ~U[2023-03-15 12:34:56Z]
      iex> Explorer.Helper.datetime_to_hex(datetime)
      "0x6411e6b0"

      iex> Explorer.Helper.datetime_to_hex(nil)
      nil
  """
  @spec datetime_to_hex(DateTime.t() | nil) :: binary() | nil
  def datetime_to_hex(nil), do: nil

  def datetime_to_hex(datetime) do
    datetime
    |> DateTime.to_unix()
    |> integer_to_hex()
  end

  @doc """
    Converts `0x` string to the byte sequence (binary). Throws `ArgumentError` exception if
    the padding is incorrect or a non-alphabet character is present in the string.

    ## Parameters
    - `hash`: The 0x string of bytes.

    ## Returns
    - The binary byte sequence.
  """
  @spec hash_to_binary(String.t()) :: binary()
  def hash_to_binary(hash) do
    hash
    |> String.trim_leading("0x")
    |> Base.decode16!(case: :mixed)
  end

  @doc """
  Converts a Unix timestamp to a Date struct.

  Takes a non-negative integer representing seconds since Unix epoch (January 1,
  1970, 00:00:00 UTC) and returns the corresponding date.

  ## Parameters
  - `unix_timestamp`: Non-negative integer of seconds since Unix epoch

  ## Returns
  - A Date struct representing the date part of the timestamp

  ## Raises
  - ArgumentError: If the timestamp is invalid
  """
  @spec unix_timestamp_to_date(non_neg_integer(), System.time_unit()) :: Date.t()
  def unix_timestamp_to_date(unix_timestamp, unit \\ :second) do
    unix_timestamp
    |> DateTime.from_unix!(unit)
    |> DateTime.to_date()
  end

  @doc """
  Extracts the method ID from an ABI specification.

  ## Parameters
  - `method` ([map()] | map()): The ABI specification, either as a single map
    or a list containing one map.

  ## Returns
  - `binary()`: The method ID extracted from the ABI specification.

  ## Examples

      iex> Indexer.Fetcher.Celo.Helper.abi_to_method_id([%{"name" => "transfer", "type" => "function", "inputs" => [%{"name" => "to", "type" => "address"}]}])
      <<26, 105, 82, 48>>

  """
  @spec abi_to_method_id([map()] | map()) :: binary()
  def abi_to_method_id([method]), do: abi_to_method_id(method)

  def abi_to_method_id(method) when is_map(method) do
    [parsed_method] = ABI.parse_specification([method])
    parsed_method.method_id
  end

  @doc """
  Adds `inserted_at` and `updated_at` timestamps to a list of maps.

  This function takes a list of maps (`params`) and adds the current UTC
  timestamp (`DateTime.utc_now/0`) as the values for the `:inserted_at` and
  `:updated_at` keys in each map.

  ## Parameters

    - `params` - A list of maps to which the timestamps will be added.

  ## Returns

    - A list of maps, each containing the original keys and values along with
      the `:inserted_at` and `:updated_at` keys set to the current UTC timestamp.
  """
  @spec add_timestamps([map()]) :: [map()]
  def add_timestamps(params) do
    now = DateTime.utc_now()

    Enum.map(params, &Map.merge(&1, %{inserted_at: now, updated_at: now}))
  end

  # `Decimal.parse/1` and `Decimal.new/1` accept at most 34 significant digits
  # by default, while on-chain values go up to uint256, which has 78 digits.
  @decimal_parse_options [max_digits: 78]

  @doc """
  Parses a string into a `Decimal`, accepting values up to uint256 size.

  Works like `Decimal.parse/1`, but raises the limit on significant digits
  from the default 34 to 78, so that token balances, token ids and other
  on-chain amounts passed as strings are not rejected.

  ## Parameters
  - `string`: The string to parse.

  ## Returns
  - `{decimal, rest}` where `rest` is the unparsed remainder of the string.
  - `:error` if the string does not start with a number or the number is
    longer than 78 significant digits.

  ## Examples

      iex> Explorer.Helper.parse_decimal("115792089237316195423570985008687907853269984665640564039457584007913129639935")
      {Decimal.new("115792089237316195423570985008687907853269984665640564039457584007913129639935", max_digits: 78), ""}

      iex> Explorer.Helper.parse_decimal("1.5abc")
      {Decimal.new("1.5"), "abc"}

      iex> Explorer.Helper.parse_decimal("abc")
      :error

      iex> Explorer.Helper.parse_decimal(String.duplicate("9", 79))
      :error
  """
  @spec parse_decimal(String.t()) :: {Decimal.t(), String.t()} | :error
  def parse_decimal(string) when is_binary(string), do: Decimal.parse(string, @decimal_parse_options)

  @doc """
  Converts a string into a `Decimal`, accepting values up to uint256 size.

  Works like `Decimal.new/1` for strings, but raises the limit on significant
  digits from the default 34 to 78.

  ## Parameters
  - `string`: The string to convert.

  ## Returns
  - The `Decimal` representation of the string.

  ## Raises
  - `Decimal.Error` if the string is not a valid number or the number is
    longer than 78 significant digits.

  ## Examples

      iex> Explorer.Helper.string_to_decimal!("340282366920938463463374607431768211455")
      Decimal.new("340282366920938463463374607431768211455", max_digits: 78)
  """
  @spec string_to_decimal!(String.t()) :: Decimal.t()
  def string_to_decimal!(string) when is_binary(string), do: Decimal.new(string, @decimal_parse_options)

  @doc """
  Converts various value types to a Decimal type.

  This function handles multiple input types and ensures they are properly
  converted to a Decimal representation.

  ## Parameters
  - `value`: The value to convert, which can be:
    - `nil`: Converted to Decimal 0
    - `%Wei{}`: The Decimal value is extracted from the struct
    - `float`: Converted using Decimal.from_float/1
    - `String.t()`: Converted using `string_to_decimal!/1`
    - `integer()`: Converted using Decimal.new/1
    - `Decimal.t()`: Returned unchanged

  ## Returns
  - A Decimal representation of the input value
  """
  @spec number_to_decimal(nil | Wei.t() | integer() | float() | String.t() | Decimal.t()) :: Decimal.t()
  def number_to_decimal(nil), do: Decimal.new(0)
  def number_to_decimal(%Wei{value: value}), do: value
  def number_to_decimal(value) when is_float(value), do: Decimal.from_float(value)
  def number_to_decimal(value) when is_binary(value), do: string_to_decimal!(value)
  def number_to_decimal(value) when is_integer(value), do: Decimal.new(value)
  def number_to_decimal(%Decimal{} = value), do: value

  @doc """
  Determines whether the specified node is configured to run indexer operations.

  This function checks if the node's `:explorer` application mode is set to
  either `:all` or `:indexer`. It performs a remote procedure call to retrieve
  the application environment configuration from the target node. If the RPC
  call fails or the mode is set to a different value, the function returns
  `false`.

  ## Parameters
  - `node`: The node to check for indexer configuration.

  ## Returns
  - `true` if the node's mode is `:all` or `:indexer`
  - `false` if the node's mode is any other value, not set, or if the RPC call
    fails
  """
  @spec indexer_node?(Node.t()) :: boolean()
  def indexer_node?(node) do
    (node |> :rpc.call(Explorer, :mode, []) |> process_rpc_response(node, nil)) in [
      :all,
      :indexer
    ]
  end

  @doc """
  Processes the response from a remote procedure call, handling errors gracefully.

  This function examines the RPC response and returns either the successful
  result or a fallback value if the RPC call failed. When a `{:badrpc, reason}`
  error tuple is encountered, it logs an error message including the node name
  and error details, then returns the provided fallback value. For successful
  responses, the original response is returned unchanged.

  ## Parameters
  - `response`: The result from an RPC call, either a successful value or a
    `{:badrpc, reason}` error tuple
  - `node`: The node that was called via RPC, used for error logging
  - `fallback`: The value to return if the RPC call failed

  ## Returns
  - The original response if the RPC call succeeded
  - The fallback value if the RPC call failed with a `{:badrpc, reason}` error
  """
  @spec process_rpc_response(res | {:badrpc, reason}, Node.t(), fallback) :: res | fallback
        when res: any(), reason: any(), fallback: any()
  def process_rpc_response({:badrpc, _reason} = error, node, fallback) do
    Logger.error("Received an error from #{node}: #{inspect(error)}")
    fallback
  end

  def process_rpc_response(response, _node, _fallback), do: response

  @doc """
  Generates a key from chain_id and a given string for storing in Redis.

  This function combines the chain_id (if available) with the provided string to
  create a unique key for Redis storage.

  ## Parameters
  - `string`: The string to be combined with the chain_id

  ## Returns
  - `String.t()` representing the generated key
  """
  @spec redis_key(String.t()) :: String.t()
  def redis_key(key) do
    chain_id = Application.get_env(:block_scout_web, :chain_id)

    if chain_id do
      chain_id <> "_" <> key
    else
      key
    end
  end

  @doc """
  Returns a keyword list with a timeout option if a timeout is provided.

  This helper is needed for Repo calls, since passing `timeout: nil` is not supported.
  If `timeout` is `nil`, returns an empty keyword list. Otherwise, returns
  a keyword list with the `:timeout` key set to the given value.

  ## Parameters

    - timeout: The timeout value to use, or `nil`.

  ## Returns

    - A keyword list with the `:timeout` key, or an empty keyword list.
  """
  @spec maybe_timeout(timeout() | nil) :: keyword()
  def maybe_timeout(nil), do: []
  def maybe_timeout(timeout), do: [timeout: timeout]

  @doc """
  Builds Redix connection options for either direct Redis URL or Redis Sentinel configuration.

  This function supports two connection modes:
  - **Direct connection**: When `sentinel_urls` is `nil` or empty, parses the
    provided Redis URL into Redix start options.
  - **Sentinel connection**: When `sentinel_urls` is provided, configures Redix
    to connect through Redis Sentinel for high availability. In this mode, the
    `sentinel_master_name` is required.

  ## Parameters
  - `url`: Redis connection URL (e.g., `redis://host:port/db`). Used only in
    direct connection mode.
  - `use_ssl?`: When `true`, adds SSL options with certificate verification
    disabled.
  - `sentinel_urls`: Comma-separated list of Sentinel node URLs. When provided,
    enables Sentinel connection mode.
  - `sentinel_master_name`: The name of the master group monitored by Sentinel.
    Required when `sentinel_urls` is provided.

  ## Returns
  - A keyword list of Redix connection options.

  ## Raises
  - `RuntimeError` if `sentinel_urls` is provided but `sentinel_master_name` is
    `nil` or empty.
  """
  @spec redix_opts(String.t() | nil, boolean(), String.t() | nil, String.t() | nil) :: keyword()
  def redix_opts(url, use_ssl?, sentinel_urls, sentinel_master_name) do
    ssl_opts = if use_ssl?, do: [ssl: true, socket_opts: [verify: :verify_none]], else: []

    case sentinel_urls do
      sentinel_urls when sentinel_urls in [nil, ""] ->
        url |> RedixURI.to_start_options() |> Keyword.merge(ssl_opts)

      sentinel_urls_str ->
        sentinel_urls = String.split(sentinel_urls_str, ",")

        if sentinel_master_name in [nil, ""] do
          raise "sentinel_master_name is required when sentinel_urls is set"
        end

        [sentinel: [sentinels: sentinel_urls, group: sentinel_master_name]] |> Keyword.merge(ssl_opts)
    end
  end

  @doc """
  Builds an `Ecto.Query.dynamic/2` expression restricting the first query
  binding's `block_number_field` to the traceable block ranges configured via
  `TRACE_BLOCK_RANGES` (or `TRACE_FIRST_BLOCK`/`TRACE_LAST_BLOCK`).

  Rows outside the traceable ranges cannot be fetched by trace-dependent
  fetchers (internal transactions, catch-up coin balances), so excluding them
  on the SQL side prevents them from occupying the fetchers' limited init
  queries forever.

  When no trace ranges are configured, the returned expression is always true.

  ## Parameters
  - `block_number_field`: The name of the block number field on the first
    binding of the query, e.g. `:number` or `:block_number`.

  ## Returns
  - An `Ecto.Query.dynamic/2` expression to be used in a `where` clause.
  """
  @spec traceable_block_numbers_dynamic(atom()) :: Ecto.Query.dynamic_expr()
  def traceable_block_numbers_dynamic(block_number_field) when is_atom(block_number_field) do
    if RangesHelper.trace_ranges_present?() do
      RangesHelper.get_trace_block_ranges()
      |> Enum.reduce(dynamic([_], false), fn
        _from.._to//_ = range, acc ->
          lower = min(range.first, range.last)
          upper = max(range.first, range.last)

          dynamic(
            [row],
            ^acc or
              (field(row, ^block_number_field) >= ^lower and field(row, ^block_number_field) <= ^upper)
          )

        num_to_latest, acc ->
          dynamic([row], ^acc or field(row, ^block_number_field) >= ^num_to_latest)
      end)
    else
      dynamic([_], true)
    end
  end

  @doc """
  Reads a chain-type-specific field from a struct.

  Fields that exist only for particular `CHAIN_TYPE` values are absent from the
  struct when the application is compiled for another chain type. Reading them
  through this function keeps such call sites compiling without type warnings
  and returns `default` when the field is missing.

  ## Parameters
  - `struct`: The struct (or map) to read the field from.
  - `field`: The name of the chain-type-specific field.
  - `default`: The value to return when the field is absent. Defaults to `nil`.

  ## Returns
  - The field value if present, otherwise `default`.
  """
  @spec chain_type_field(struct() | map(), atom(), any()) :: any()
  def chain_type_field(struct, field, default \\ nil) when is_map(struct) and is_atom(field) do
    Map.get(struct, field, default)
  end
end
