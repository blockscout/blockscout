# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Token.MetadataRetriever do
  @moduledoc """
  Reads Token's fields using Smart Contract functions from the blockchain.
  """

  require Logger

  alias EthereumJSONRPC.Bytes
  alias Explorer.Chain.{Hash, Token}
  alias Explorer.Chain.Token.ScaledUIAmount
  alias Explorer.Helper, as: ExplorerHelper
  alias Explorer.HttpClient
  alias Explorer.Prometheus.Instrumenter
  alias Explorer.SmartContract.Reader
  alias Utils.HttpClient.SafeFetch

  # Reasons `Utils.UrlValidator` can reject a URL. These are reported as bare strings (rather
  # than `inspect/1`-ed like transport errors) since `Explorer.Chain.Token.Instance` matches
  # them to decide retry/ban intervals.
  @url_validation_errors [:not_printable, :empty_host, :disallowed_protocol, :nxdomain, :blacklist]

  @no_uri_error "no uri"
  @vm_execution_error "VM execution error"
  @invalid_base64_data "invalid data:application/json;base64"
  @invalid_ipfs_resource_id_error "invalid ipfs path"
  @invalid_swarm_path "invalid swarm path"
  @metadata_too_large "metadata too large"
  @default_headers [{"User-Agent", "blockscout-12.2.0"}]

  # Fallback for `INDEXER_TOKEN_INSTANCE_METADATA_MAX_SIZE` when the config key is absent (10 MiB).
  @default_max_metadata_size 10_485_760

  # https://eips.ethereum.org/EIPS/eip-1155#metadata
  @erc1155_token_id_placeholder "{id}"

  @max_error_length 255

  # TODO: Consider using the `EthereumJSONRPC.ERC20` module to retrieve token metadata
  @contract_abi [
    %{
      "constant" => true,
      "inputs" => [],
      "name" => "name",
      "outputs" => [
        %{
          "name" => "",
          "type" => "string"
        }
      ],
      "payable" => false,
      "type" => "function"
    },
    %{
      "constant" => true,
      "inputs" => [],
      "name" => "name",
      "outputs" => [
        %{"name" => "", "type" => "bytes32"}
      ],
      "payable" => false,
      "type" => "function"
    },
    %{
      "constant" => true,
      "inputs" => [],
      "name" => "decimals",
      "outputs" => [
        %{
          "name" => "",
          "type" => "uint8"
        }
      ],
      "payable" => false,
      "type" => "function"
    },
    %{
      "constant" => true,
      "inputs" => [],
      "name" => "totalSupply",
      "outputs" => [
        %{
          "name" => "",
          "type" => "uint256"
        }
      ],
      "payable" => false,
      "type" => "function"
    },
    %{
      "constant" => true,
      "inputs" => [],
      "name" => "symbol",
      "outputs" => [
        %{
          "name" => "",
          "type" => "string"
        }
      ],
      "payable" => false,
      "type" => "function"
    },
    %{
      "constant" => true,
      "inputs" => [],
      "name" => "symbol",
      "outputs" => [
        %{
          "name" => "",
          "type" => "bytes32"
        }
      ],
      "payable" => false,
      "type" => "function"
    },
    %{
      "name" => "contractURI",
      "type" => "function",
      "inputs" => [],
      "outputs" => [
        %{
          "name" => "",
          "type" => "string",
          "internalType" => "string"
        }
      ],
      "stateMutability" => "view"
    }
  ]

  # 313ce567 = keccak256(decimals())
  @decimals_signature "313ce567"

  # milliseconds
  @erc404_support_retry_interval 500
  # 06fdde03 = keccak256(name())
  @name_signature "06fdde03"
  # 95d89b41 = keccak256(symbol())
  @symbol_signature "95d89b41"
  # 18160ddd = keccak256(totalSupply())
  @total_supply_signature "18160ddd"
  @contract_functions %{
    @decimals_signature => [],
    @name_signature => [],
    @symbol_signature => [],
    @total_supply_signature => []
  }

  # The order the base functions are requested in and their results are read
  # back in. `Reader.query_contracts/2` answers with a flat list, so the zip that
  # restores the mapping has to know the exact order rather than depend on the
  # iteration order of `@contract_functions`.
  @base_signatures [@name_signature, @total_supply_signature, @decimals_signature, @symbol_signature]

  @supports_interface_signature ScaledUIAmount.supports_interface_signature()
  @ui_multiplier_signature ScaledUIAmount.ui_multiplier_signature()
  @new_ui_multiplier_signature ScaledUIAmount.new_ui_multiplier_signature()
  @effective_at_signature ScaledUIAmount.effective_at_signature()
  @ui_multiplier_functions Map.new(ScaledUIAmount.signatures(), &{&1, []})

  @full_contract_abi @contract_abi ++ ScaledUIAmount.contract_abi()

  # e8a3d485 = keccak256(contractURI())
  @erc1155_contract_uri_signature "e8a3d485"
  @erc1155_contract_uri_function %{
    @erc1155_contract_uri_signature => []
  }

  @total_supply_function %{
    @total_supply_signature => []
  }

  # 89fb4c66 = keccak256(erc20TotalSupply())
  @erc20_total_supply_signature "89fb4c66"
  # c5ab3ba6 = keccak256(erc721TotalSupply())
  @erc721_total_supply_signature "c5ab3ba6"
  @erc404_signatures [@erc20_total_supply_signature, @erc721_total_supply_signature]
  @erc404_functions Map.new(@erc404_signatures, &{&1, []})
  @erc404_abi [
    %{
      "constant" => true,
      "inputs" => [],
      "name" => "erc20TotalSupply",
      "outputs" => [%{"name" => "", "type" => "uint256"}],
      "payable" => false,
      "stateMutability" => "view",
      "type" => "function"
    },
    %{
      "constant" => true,
      "inputs" => [],
      "name" => "erc721TotalSupply",
      "outputs" => [%{"name" => "", "type" => "uint256"}],
      "payable" => false,
      "stateMutability" => "view",
      "type" => "function"
    }
  ]

  @doc """
  Read functions below in the token's smart contract given the contract's address hash.

  * totalSupply
  * decimals
  * name
  * symbol

  if a token is of ERC-1155 type:

  * contractURI

  is added.

  This function will return a map with functions that were read in the Smart Contract, for instance:

  * Given that all functions were read:
  %{
    name: "BNT",
    decimals: 18,
    total_supply: 1_000_000_000_000_000_000,
    symbol: nil
  }

  * Given that some of them were read:
  %{
    name: "BNT",
    decimals: 18
  }

  It will retry to fetch each function in the Smart Contract according to :token_functions_reader_max_retries
  configured in the application env case one of them raised error.
  """
  @spec get_functions_of([Token.t()] | Token.t(), Keyword.t()) :: map() | {:ok, [map()]}
  def get_functions_of(tokens, opts \\ [])

  def get_functions_of(tokens, _opts) when is_list(tokens) do
    updated_at = DateTime.utc_now()

    fetched_result =
      tokens
      |> Enum.map(&{&1.contract_address_hash, signatures_of(&1)})
      |> query_per_token()
      |> Enum.map(fn {hash, metadata} ->
        metadata
        |> Map.put(:contract_address_hash, hash)
        |> Map.put(:updated_at, updated_at)
      end)
      |> read_scaled_ui_amount()

    erc_1155_tokens = tokens |> Enum.filter(fn token -> token.type == "ERC-1155" end)

    processed_result =
      if Enum.empty?(erc_1155_tokens) do
        fetched_result
      else
        fetched_result
        |> Enum.reduce([], fn token, acc ->
          # # credo:disable-for-lines:2
          updated_token =
            if Enum.any?(erc_1155_tokens, &(&1.contract_address_hash == token.contract_address_hash)) do
              try_to_fetch_erc_1155_name(token, token.contract_address_hash, "ERC-1155")
            else
              token
            end

          [updated_token | acc]
        end)
        |> Enum.reverse()
      end

    {:ok, processed_result}
  end

  def get_functions_of(%Token{contract_address_hash: contract_address_hash, type: type}, opts) do
    set_skip_metadata = Keyword.get(opts, :set_skip_metadata, false)

    raw_metadata =
      contract_address_hash
      |> fetch_functions_from_contract(@contract_functions)

    base_metadata =
      raw_metadata
      |> format_contract_functions_result(contract_address_hash)

    metadata =
      base_metadata
      |> try_to_fetch_erc_1155_name(contract_address_hash, type)
      |> maybe_put_erc404_type(contract_address_hash, type, raw_metadata[@decimals_signature])

    if Enum.empty?(metadata) && set_skip_metadata do
      Map.put(
        metadata,
        :skip_metadata,
        Enum.all?(raw_metadata, fn {_key, value} -> contract_failure?(value) end)
      )
    else
      metadata
    end
  end

  # ERC-8056 extends ERC-20 only, so the ERC-165 probe rides along in the batch
  # that is sent anyway for ERC-20 tokens, costing one more `eth_call` inside an
  # existing batch request and no extra round trip.
  #
  # It is deliberately not asked on the single token code path: that one retries
  # every reverting call `:token_functions_reader_max_retries` times, and for a
  # contract without ERC-165 the probe does revert. Such a token gets its
  # multiplier on the next metadata refresh, or at once if it emits
  # `UIMultiplierUpdated`.
  defp signatures_of(%{type: type}) when type in ["ERC-20", "ERC-8056"],
    do: @base_signatures ++ [@supports_interface_signature]

  defp signatures_of(_token), do: @base_signatures

  defp query_per_token([]), do: []

  defp query_per_token(tokens_with_signatures) do
    requests =
      Enum.flat_map(tokens_with_signatures, fn {contract_address_hash, signatures} ->
        Enum.map(signatures, &request(contract_address_hash, &1))
      end)

    requests
    |> Reader.query_contracts(@full_contract_abi)
    |> split_results_per_token(tokens_with_signatures)
    |> Enum.map(fn {hash, signatures, results} ->
      {hash, signatures |> Enum.zip(results) |> format_contract_functions_result(hash)}
    end)
  end

  defp request(contract_address_hash, @supports_interface_signature) do
    %{
      contract_address: contract_address_hash,
      method_id: @supports_interface_signature,
      args: [ScaledUIAmount.interface_id()]
    }
  end

  defp request(contract_address_hash, method_id),
    do: %{contract_address: contract_address_hash, method_id: method_id, args: []}

  # ERC-8056 makes ERC-165 detection mandatory, so the getters are only worth
  # reading — and the type only worth assigning — once the contract has claimed
  # the interface. That keeps an ordinary ERC-20 to a single extra call instead
  # of three reverting ones, and stops a contract that happens to expose a
  # `uiMultiplier()` of its own from being relabelled ERC-8056.
  defp read_scaled_ui_amount(results) do
    supporting_hashes =
      results
      |> Enum.filter(& &1[:supports_scaled_ui_amount])
      |> Enum.map(& &1.contract_address_hash)

    multipliers =
      supporting_hashes
      |> Enum.map(&{&1, ScaledUIAmount.signatures()})
      |> query_per_token()
      |> Map.new()

    Enum.map(results, fn metadata ->
      metadata
      |> Map.merge(Map.get(multipliers, metadata.contract_address_hash, %{}))
      |> put_scaled_ui_amount_type(metadata[:supports_scaled_ui_amount])
      |> Map.delete(:supports_scaled_ui_amount)
    end)
  end

  defp put_scaled_ui_amount_type(metadata, true), do: Map.put(metadata, :type, "ERC-8056")
  defp put_scaled_ui_amount_type(metadata, _supports?), do: metadata

  defp split_results_per_token(results, tokens_with_signatures) do
    tokens_with_signatures
    |> Enum.map_reduce(results, fn {hash, signatures}, rest ->
      {token_results, remaining} = Enum.split(rest, length(signatures))
      {{hash, signatures, token_results}, remaining}
    end)
    |> elem(0)
  end

  defp contract_failure?(error), do: EthereumJSONRPC.contract_failure?(error)

  defp try_to_fetch_erc_1155_name(base_metadata, contract_address_hash, token_type) do
    if token_type == "ERC-1155" && !Map.has_key?(base_metadata, :name) do
      erc_1155_name_uri =
        contract_address_hash
        |> fetch_functions_from_contract(@erc1155_contract_uri_function)
        |> format_contract_functions_result(contract_address_hash)

      case erc_1155_name_uri do
        %{:name => name} when is_binary(name) ->
          fetch_erc1155_name_metadata(name, base_metadata)

        _ ->
          base_metadata
      end
    else
      base_metadata
    end
  end

  defp fetch_erc1155_name_metadata(name, base_metadata) do
    sanitized_name = String.trim(name)
    uri = {:ok, [sanitized_name]}

    with {:ok, %{metadata: metadata}} <- uri |> fetch_json(nil, nil, false) |> parse_fetch_json_response(),
         true <- Map.has_key?(metadata, "name"),
         false <- is_nil(metadata["name"]) do
      name_metadata = %{:name => metadata["name"]}
      Map.merge(base_metadata, name_metadata)
    else
      _ -> base_metadata
    end
  end

  @doc """
  Parses the response from metadata fetching.

  ## Parameters
    - response: tuple containing either:
      - `{:ok_store_uri, metadata, uri}` - when metadata was successfully fetched and uri should be stored
      - `{:ok, result}` - when metadata was successfully fetched but not uri should be stored
      - `{:error, reason}` - when metadata fetch failed

  ## Returns
    - `{:ok, metadata}`
    - `{:error, reason}`

  ## Examples
      iex> parse_fetch_json_response({:ok_store_uri, %{name: "Token"}, "ipfs://..."})
      {:ok, %{name: "Token"}}

      iex> parse_fetch_json_response({:ok, %{name: "Token"}})
      {:ok, %{name: "Token"}}

      iex> parse_fetch_json_response({:error, "Failed to fetch"})
      {:error, "Failed to fetch"}
  """
  @spec parse_fetch_json_response({:ok | :error, any()} | {:ok_store_uri, any(), any()}) ::
          {:ok, any()} | {:error, any()}
  def parse_fetch_json_response({:ok_store_uri, metadata, _uri}) do
    {:ok, metadata}
  end

  def parse_fetch_json_response(other) do
    other
  end

  def get_total_supply_of(contract_address_hash) when is_binary(contract_address_hash) do
    contract_address_hash
    |> fetch_functions_from_contract(@total_supply_function)
    |> format_contract_functions_result(contract_address_hash)
  end

  @doc """
  Reads `totalSupply()` of `contract_address_hash` at `block_number`, so the
  result can be stored together with the block it describes.

  The node may be unable to answer for that exact block: a node behind a load
  balancer that has not imported it yet, or a pruned node that no longer keeps
  its state. The call is then repeated at the latest block, and the result
  carries no block. A call rejected by the contract itself is not repeated, as
  it would fail at any block.

  ## Parameters
  - `contract_address_hash`: the token contract address, as a hex string.
  - `block_number`: the block to read at, normally the latest indexed block.

  ## Returns
  - `%{total_supply: value, total_supply_updated_at_block: block_number}` when
    the call at `block_number` succeeds.
  - `%{total_supply: value}` when only the call at the latest block succeeds.
  - `%{}` when both fail, or the contract rejects the call.
  """
  @spec get_total_supply_of(String.t(), non_neg_integer()) ::
          %{
            optional(:total_supply) => non_neg_integer(),
            optional(:total_supply_updated_at_block) => non_neg_integer()
          }
  def get_total_supply_of(contract_address_hash, block_number)
      when is_binary(contract_address_hash) and is_integer(block_number) do
    pinned_results =
      Reader.query_contract_by_block_number(
        contract_address_hash,
        @full_contract_abi,
        @total_supply_function,
        block_number
      )

    case format_contract_functions_result(pinned_results, contract_address_hash) do
      %{total_supply: _} = token_params ->
        Map.put(token_params, :total_supply_updated_at_block, block_number)

      _ ->
        # credo:disable-for-next-line Credo.Check.Refactor.Nesting
        if Enum.any?(pinned_results, fn {_method_id, result} -> EthereumJSONRPC.contract_failure?(result) end),
          do: %{},
          else: get_total_supply_of(contract_address_hash)
    end
  end

  @doc """
  Whether the contract claims the
  [ERC-8056](https://eips.ethereum.org/EIPS/eip-8056) `IScaledUIAmount`
  interface through ERC-165.

  This is the single authority on whether a contract is an ERC-8056 token.
  Nothing else qualifies: a `uiMultiplier()` that answers may well mean
  something entirely different, and a log carrying the `UIMultiplierUpdated`
  topic proves nothing at all, since any contract can emit any topic it likes.

  Anything that is not a definitive answer counts as "no", which suits a caller
  that will look again later. A caller that will not — a migration about to
  checkpoint past the contract, say — must use `scaled_ui_amount_support/1` and
  treat a failed lookup differently from a denied claim.
  """
  @spec supports_scaled_ui_amount?(String.t()) :: boolean()
  def supports_scaled_ui_amount?(contract_address_hash) when is_binary(contract_address_hash) do
    scaled_ui_amount_support(contract_address_hash) == {:ok, true}
  end

  @doc """
  Same as `supports_scaled_ui_amount?/1` but keeps a failed lookup apart from a
  denied claim.

  Returns `{:ok, true}` or `{:ok, false}` when the contract answered — a revert
  counts as an answer, since a contract without ERC-165 is definitively not an
  ERC-8056 token — and `:error` when the node did not, so the caller can try
  again rather than record a "no" that is really "unknown".
  """
  @spec scaled_ui_amount_support(String.t()) :: {:ok, boolean()} | :error
  def scaled_ui_amount_support(contract_address_hash) when is_binary(contract_address_hash) do
    contract_address_hash
    |> Reader.query_contract(
      @full_contract_abi,
      %{@supports_interface_signature => [ScaledUIAmount.interface_id()]},
      false
    )
    |> Map.get(@supports_interface_signature)
    |> case do
      {:ok, [supports?]} when is_boolean(supports?) ->
        {:ok, supports?}

      {:error, :invalid_data} ->
        {:ok, false}

      {:error, _reason} = error ->
        if contract_failure?(error), do: {:ok, false}, else: :error

      _other ->
        :error
    end
  end

  @doc """
  Whether the contract is an [ERC-404](https://github.com/Pandora-Labs-Org/erc404)
  token, judged by the `erc20TotalSupply()` and `erc721TotalSupply()` getters of
  the reference implementation.

  Some ERC-404 tokens emit the standard `Transfer` event for both of their legs:
  with 3 topics for the fungible amount and with 4 topics for the NFT id. Their
  logs alone don't set them apart from contracts that just happen to emit both
  kinds of `Transfer`, so the contract is asked directly. Only an answer from
  both getters counts as "yes".

  Returns `{:ok, true}` or `{:ok, false}` when the contract answered — a revert
  counts as an answer — and `:error` when the node did not, so that the caller
  can tell a failed lookup apart from a denied claim. The getters are asked up
  to `attempts` times while the node fails to answer.
  """
  @spec erc404_support(String.t() | Hash.Address.t(), pos_integer()) :: {:ok, boolean()} | :error
  def erc404_support(contract_address_hash, attempts \\ 1) do
    case ask_erc404_getters(contract_address_hash) do
      :error when attempts > 1 ->
        Process.sleep(@erc404_support_retry_interval)
        erc404_support(contract_address_hash, attempts - 1)

      result ->
        result
    end
  end

  defp ask_erc404_getters(contract_address_hash) do
    results =
      contract_address_hash
      |> to_string()
      |> Reader.query_contract(@erc404_abi, @erc404_functions, false)

    answers = Enum.map(@erc404_signatures, &Map.get(results, &1))

    cond do
      Enum.all?(answers, &match?({:ok, [value]} when is_integer(value), &1)) -> {:ok, true}
      Enum.any?(answers, &call_denied?/1) -> {:ok, false}
      true -> :error
    end
  end

  # whether the contract itself answered the call with a failure
  defp call_denied?({:error, :invalid_data}), do: true
  defp call_denied?({:error, _reason} = error), do: contract_failure?(error)
  defp call_denied?(_answer), do: false

  # A newly seen ERC-404 token that emits the standard `Transfer` event for both
  # of its legs is resolved to ERC-721 from its logs. Such a token is only worth
  # asking when it answered `decimals()`, which an ordinary ERC-721 contract
  # doesn't implement, so that ordinary NFT collections cost no extra calls. It
  # is asked as well when the node failed to answer `decimals()`.
  #
  # The token is cataloged even when the node keeps failing to answer the
  # ERC-404 getters: an uncataloged token would be picked up by the token fetcher
  # again right away, with no backoff. A token with decimals is then left to the
  # `Explorer.Migrator.SanitizeErc404Tokens` migration. A token whose decimals
  # are unknown too is handed back to the token fetcher by
  # `Indexer.Fetcher.TokenUpdater` once it reads them.
  defp maybe_put_erc404_type(metadata, contract_address_hash, "ERC-721", decimals_result) do
    if erc404_candidate?(metadata, decimals_result) do
      case erc404_support(contract_address_hash, erc404_support_attempts()) do
        {:ok, true} ->
          Map.put(metadata, :type, "ERC-404")

        {:ok, false} ->
          metadata

        :error ->
          Logger.warning(
            "Failed to call erc20TotalSupply() and erc721TotalSupply() of #{contract_address_hash}, " <>
              "the token is kept as an ERC-721 one"
          )

          metadata
      end
    else
      metadata
    end
  end

  defp maybe_put_erc404_type(metadata, _contract_address_hash, _type, _decimals_result), do: metadata

  # A token without any metadata is not cataloged anyway, see `get_functions_of/2`.
  defp erc404_candidate?(%{decimals: decimals}, _decimals_result) when not is_nil(decimals), do: true

  defp erc404_candidate?(metadata, {:error, _reason} = decimals_result) when map_size(metadata) > 0,
    do: not call_denied?(decimals_result)

  defp erc404_candidate?(_metadata, _decimals_result), do: false

  defp erc404_support_attempts do
    max(Application.get_env(:explorer, :token_functions_reader_max_retries) || 1, 1)
  end

  @doc """
  Reads the [ERC-8056](https://eips.ethereum.org/EIPS/eip-8056) multiplier of a
  token: `uiMultiplier()`, `newUIMultiplier()` and `effectiveAt()`.

  Returns a map with `:ui_multiplier`, `:new_ui_multiplier` and
  `:ui_multiplier_effective_at`, each present only if its call succeeded — an
  empty map means the token does not implement ERC-8056. `newUIMultiplier()` and
  `effectiveAt()` belong to a required extension of the standard, but are
  tolerated to be missing so that a token exposing the bare `uiMultiplier()` is
  still displayed correctly, just without the scheduled change.
  """
  @spec get_ui_multiplier_of(String.t()) :: map()
  def get_ui_multiplier_of(contract_address_hash) when is_binary(contract_address_hash) do
    contract_address_hash
    |> fetch_functions_from_contract(@ui_multiplier_functions)
    |> format_contract_functions_result(contract_address_hash)
  end

  defp fetch_functions_from_contract(contract_address_hash, contract_functions) do
    max_retries = Application.get_env(:explorer, :token_functions_reader_max_retries)

    fetch_functions_with_retries(contract_address_hash, contract_functions, %{}, max_retries)
  end

  defp fetch_functions_with_retries(_contract_address_hash, _contract_functions, accumulator, 0), do: accumulator

  defp fetch_functions_with_retries(contract_address_hash, contract_functions, accumulator, retries_left)
       when retries_left > 0 do
    contract_functions_result =
      Reader.query_contract(contract_address_hash, @full_contract_abi, contract_functions, false)

    functions_with_errors =
      Enum.filter(contract_functions_result, fn function ->
        case function do
          {_, {:error, _}} -> true
          {_, {:ok, _}} -> false
        end
      end)

    if Enum.any?(functions_with_errors) do
      log_functions_with_errors(contract_address_hash, functions_with_errors, retries_left)

      contract_functions_with_errors =
        Map.take(
          contract_functions,
          Enum.map(functions_with_errors, fn {function, _status} -> function end)
        )

      fetch_functions_with_retries(
        contract_address_hash,
        contract_functions_with_errors,
        Map.merge(accumulator, contract_functions_result),
        retries_left - 1
      )
    else
      fetch_functions_with_retries(
        contract_address_hash,
        %{},
        Map.merge(accumulator, contract_functions_result),
        0
      )
    end
  end

  defp log_functions_with_errors(contract_address_hash, functions_with_errors, retries_left) do
    error_messages =
      Enum.map(functions_with_errors, fn {function, {:error, error_message}} ->
        "function: #{function} - error: #{error_message} \n"
      end)

    Logger.debug(
      [
        "<Token contract hash: #{contract_address_hash}> error while fetching metadata: \n",
        error_messages,
        "Retries left: #{retries_left - 1}"
      ],
      fetcher: :token_functions
    )
  end

  defp format_contract_functions_result(contract_functions, contract_address_hash) do
    contract_functions =
      for {method_id, {:ok, [function_data]}} <- contract_functions, into: %{} do
        {atomized_key(method_id), unwrap_bytes(function_data)}
      end

    contract_functions
    |> handle_invalid_strings(contract_address_hash)
    |> handle_large_strings()
    |> limit_decimals()
    |> convert_ui_multiplier_effective_at()
  end

  # `name()` and `symbol()` of some tokens return `bytes32` instead of `string`
  defp unwrap_bytes(%Bytes{bytes: bytes}), do: bytes
  defp unwrap_bytes(value), do: value

  defp atomized_key(@name_signature), do: :name
  defp atomized_key(@symbol_signature), do: :symbol
  defp atomized_key(@decimals_signature), do: :decimals
  defp atomized_key(@total_supply_signature), do: :total_supply
  defp atomized_key(@erc1155_contract_uri_signature), do: :name
  defp atomized_key(@supports_interface_signature), do: :supports_scaled_ui_amount
  defp atomized_key(@ui_multiplier_signature), do: :ui_multiplier
  defp atomized_key(@new_ui_multiplier_signature), do: :new_ui_multiplier
  defp atomized_key(@effective_at_signature), do: :ui_multiplier_effective_at

  defp convert_ui_multiplier_effective_at(%{ui_multiplier_effective_at: timestamp} = contract_functions)
       when is_integer(timestamp) do
    case ScaledUIAmount.effective_at_from_unix(timestamp) do
      {:ok, effective_at} ->
        %{contract_functions | ui_multiplier_effective_at: effective_at}

      {:error, _reason} ->
        Map.delete(contract_functions, :ui_multiplier_effective_at)
    end
  end

  defp convert_ui_multiplier_effective_at(contract_functions), do: contract_functions

  # It's a temp fix to store tokens that have names and/or symbols with characters that the database
  # doesn't accept. See https://github.com/blockscout/blockscout/issues/669 for more info.
  defp handle_invalid_strings(%{name: name, symbol: symbol} = contract_functions, contract_address_hash) do
    name = handle_invalid_name(name, contract_address_hash)
    symbol = handle_invalid_symbol(symbol)

    %{contract_functions | name: name, symbol: symbol}
  end

  defp handle_invalid_strings(%{name: name} = contract_functions, contract_address_hash) do
    name = handle_invalid_name(name, contract_address_hash)

    %{contract_functions | name: name}
  end

  defp handle_invalid_strings(%{symbol: symbol} = contract_functions, _contract_address_hash) do
    symbol = handle_invalid_symbol(symbol)

    %{contract_functions | symbol: symbol}
  end

  defp handle_invalid_strings(contract_functions, _contract_address_hash), do: contract_functions

  defp handle_invalid_name(nil, _contract_address_hash), do: nil

  defp handle_invalid_name(name, contract_address_hash) do
    case String.valid?(name) do
      true -> remove_null_bytes(name)
      false -> format_according_contract_address_hash(contract_address_hash)
    end
  end

  defp handle_invalid_symbol(symbol) do
    case String.valid?(symbol) do
      true -> remove_null_bytes(symbol)
      false -> nil
    end
  end

  @spec format_according_contract_address_hash(Hash.Address.t()) :: binary
  defp format_according_contract_address_hash(contract_address_hash) do
    contract_address_hash_string = Hash.to_string(contract_address_hash)
    String.slice(contract_address_hash_string, 0, 6)
  end

  defp handle_large_strings(%{name: name, symbol: symbol} = contract_functions) do
    [name, symbol] = Enum.map([name, symbol], &handle_large_string/1)

    %{contract_functions | name: name, symbol: symbol}
  end

  defp handle_large_strings(%{name: name} = contract_functions) do
    name = handle_large_string(name)

    %{contract_functions | name: name}
  end

  defp handle_large_strings(%{symbol: symbol} = contract_functions) do
    symbol = handle_large_string(symbol)

    %{contract_functions | symbol: symbol}
  end

  defp handle_large_strings(contract_functions), do: contract_functions

  defp handle_large_string(nil), do: nil
  defp handle_large_string(string), do: handle_large_string(string, byte_size(string))

  defp handle_large_string(string, size) when size > 255,
    do: string |> binary_part(0, 255) |> String.chunk(:valid) |> List.first()

  defp handle_large_string(string, _size), do: string

  defp limit_decimals(%{decimals: decimals} = contract_functions) do
    if decimals > 78 do
      %{contract_functions | decimals: nil}
    else
      contract_functions
    end
  end

  defp limit_decimals(contract_functions), do: contract_functions

  defp remove_null_bytes(string) do
    String.replace(string, "\0", "")
  end

  @doc """
  Generates an IPFS link for the given unique identifier (UID).

  ## Parameters

    - uid: The unique identifier for which the IPFS link is to be generated.
    - public_gateway?: A boolean indicating whether to use the public IPFS gateway.

  ## Returns

    - A string representing the IPFS link for the given UID.

  ## Examples

      iex> ipfs_link("QmTzQ1N1z5Q1N1z5Q1N1z5Q1N1z5Q1N1z5Q1N1z5", true)
      "https://ipfs.io/ipfs/QmTzQ1N1z5Q1N1z5Q1N1z5Q1N1z5Q1N1z5Q1N1z5"

      iex> ipfs_link("QmTzQ1N1z5Q1N1z5Q1N1z5Q1N1z5Q1N1z5Q1N1z5", false)
      "https://public_ipfs_gateway.io/QmTzQ1N1z5Q1N1z5Q1N1z5Q1N1z5Q1N1z5Q1N1z5"
  """
  @spec ipfs_link(uid :: any(), public_gateway? :: boolean) :: String.t()
  def ipfs_link(uid, public_gateway? \\ false) do
    key = if public_gateway?, do: :public_gateway_url, else: :gateway_url

    base_url =
      :indexer
      |> Application.get_env(:ipfs)
      |> Keyword.get(key)
      |> String.trim_trailing("/")

    url = "#{base_url}/#{uid}"

    url |> maybe_add_ipfs_gateway_params_to_url?(public_gateway?)
  end

  @doc """
  Generates an Arweave link for the given UID.

  ## Parameters
  - uid: The unique identifier for the resource.

  ## Returns
  - A string representing the full URL to the resource on Arweave.

  ## Examples

      iex> arweave_link("some-uid")
      "https://arweave.net/some-uid"

  """
  @spec arweave_link(uid :: any()) :: String.t()
  def arweave_link(uid) do
    "https://arweave.net/#{uid}"
  end

  @doc """
  Generates an ETH Swarm gateway link for the given hash.

  The hash can be a 64-character hex Swarm hash (keccak-256 based) or any
  Swarm-compatible identifier (e.g. from SOC or feeds). The configured
  gateway URL defaults to `https://gateway.ethswarm.org`.

  ## Parameters
  - uid: The Swarm hash or resource identifier.

  ## Returns
  - A string representing the full URL to the resource on the Swarm gateway.

  ## Examples

      iex> swarm_link("1234abcd" <> String.duplicate("0", 56))
      "https://gateway.ethswarm.org/bzz/1234abcd" <> String.duplicate("0", 56) <> "/"

  """
  @spec swarm_link(uid :: any()) :: String.t()
  def swarm_link(uid) do
    uid = to_string(uid)

    base_url =
      :indexer
      |> Application.get_env(:swarm, [])
      |> Keyword.get(:gateway_url, "https://gateway.ethswarm.org")
      |> String.trim_trailing("/")

    if String.contains?(uid, "/") do
      "#{base_url}/bzz/#{uid}"
    else
      "#{base_url}/bzz/#{uid}/"
    end
  end

  defp maybe_add_ipfs_gateway_params_to_url?(url, true), do: url

  defp maybe_add_ipfs_gateway_params_to_url?(url, _) do
    ipfs_params = Application.get_env(:indexer, :ipfs)

    if ipfs_params[:gateway_url_param_location] == :query do
      gateway_url_param_key = ipfs_params[:gateway_url_param_key]
      gateway_url_param_value = ipfs_params[:gateway_url_param_value]

      if gateway_url_param_key && gateway_url_param_value do
        url <> "?#{gateway_url_param_key}=#{gateway_url_param_value}"
      else
        url
      end
    else
      url
    end
  end

  defp public_ipfs_link(uid) do
    "ipfs://" <> uid
  end

  @doc """
  Returns the headers required for making requests to IPFS.

  ## Examples

      iex> Explorer.Token.MetadataRetriever.ipfs_headers()
      [
        {"User-Agent", "blockscout-6.9.0"},
        {"Authorization", "Bearer <token>"}
      ]

  """
  @spec ipfs_headers() :: [{binary(), binary()}]
  def ipfs_headers do
    ipfs_params = Application.get_env(:indexer, :ipfs)

    if ipfs_params[:gateway_url_param_location] == :header do
      gateway_url_param_key = ipfs_params[:gateway_url_param_key]
      gateway_url_param_value = ipfs_params[:gateway_url_param_value]

      if gateway_url_param_key && gateway_url_param_value do
        [{gateway_url_param_key, gateway_url_param_value} | @default_headers]
      else
        @default_headers
      end
    else
      @default_headers
    end
  end

  @doc """
  Returns the headers for making requests to Arweave.

  ## Examples

      iex> Explorer.Token.MetadataRetriever.ar_headers()
      [
        {"User-Agent", "blockscout-6.9.0"}
      ]

  """
  @spec ar_headers() :: [{binary(), binary()}]
  def ar_headers do
    @default_headers
  end

  @type nft_url_class ::
          {:ipfs, binary() | nil}
          | {:arweave, binary()}
          | {:swarm, binary() | nil}
          | {:regular, binary()}
          | {:bare_path, binary() | nil}

  @doc """
  Classifies an NFT URL into one of: `{:ipfs, resource_id}`, `{:arweave, resource_id}`, `{:regular, url}`, or `{:bare_path, path}`.
  """
  @spec classify_nft_url(binary()) :: nft_url_class()
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def classify_nft_url(url) do
    case URI.parse(url) do
      %URI{scheme: "ipfs", host: host, path: path} ->
        {:ipfs, extract_ipfs_resource_id(host, path)}

      %URI{scheme: "ar", host: host, path: path} when is_binary(host) and host != "" ->
        resource_id = if is_binary(path) and path != "", do: host <> path, else: host
        {:arweave, resource_id}

      %URI{scheme: "bzz", host: host, path: path} ->
        uid =
          cond do
            is_binary(host) and is_binary(path) -> host <> path
            is_binary(host) -> host
            true -> nil
          end

        {:swarm, uid}

      %URI{scheme: _, path: "/ipfs/" <> resource_id} ->
        {:ipfs, resource_id}

      %URI{scheme: _, path: "ipfs/" <> resource_id} ->
        {:ipfs, resource_id}

      %URI{scheme: _, path: "/bzz/" <> resource_id} ->
        {:swarm, resource_id}

      %URI{scheme: scheme} when not is_nil(scheme) ->
        {:regular, url}

      %URI{path: path} ->
        {:bare_path, path}
    end
  end

  @doc """
  Resolves an NFT media URL to a fetchable gateway URL with appropriate headers (e.g. IPFS gateway, Arweave gateway).
  """
  @spec resolve_nft_media_url(binary()) :: {binary(), list()}
  # credo:disable-for-next-line /Complexity/
  def resolve_nft_media_url(url) do
    case classify_nft_url(url) do
      {:ipfs, resource_id} ->
        if ipfs_resource_id?(resource_id) do
          {ipfs_link(resource_id), ipfs_headers()}
        else
          {url, []}
        end

      {:arweave, resource_id} ->
        {arweave_link(resource_id), ar_headers()}

      {:swarm, resource_id} ->
        if is_binary(resource_id) do
          {swarm_link(resource_id), swarm_headers()}
        else
          {url, []}
        end

      {:regular, url} ->
        {url, []}

      {:bare_path, path} ->
        if ipfs_resource_id?(path) do
          {ipfs_link(path), ipfs_headers()}
        else
          {url, []}
        end
    end
  end

  defp extract_ipfs_resource_id(host, path) do
    cond do
      host == "ipfs" and is_binary(path) and String.starts_with?(path, "/") ->
        String.replace_leading(path, "/", "")

      is_binary(host) and host != "" ->
        if is_nil(path), do: host, else: host <> path

      true ->
        path
    end
  end

  @doc """
  Returns the headers for making requests to the ETH Swarm gateway.

  If `INDEXER_SWARM_GATEWAY_BEARER_TOKEN` is configured the token is sent as
  an `Authorization: Bearer <token>` header, which is the mechanism used by
  private / gateway-as-a-service Swarm nodes.

  ## Examples

      iex> Explorer.Token.MetadataRetriever.swarm_headers()
      [{"User-Agent", "blockscout-11.0.1"}]

  """
  @spec swarm_headers() :: [{binary(), binary()}]
  def swarm_headers do
    swarm_params = Application.get_env(:indexer, :swarm, [])
    bearer_token = Keyword.get(swarm_params, :bearer_token)

    if is_binary(bearer_token) and String.trim(bearer_token) != "" do
      [{"Authorization", "Bearer #{bearer_token}"} | @default_headers]
    else
      @default_headers
    end
  end

  @doc """
    Fetch/parse metadata using smart-contract's response
  """
  @spec(
    fetch_json(any, integer() | nil, binary() | nil, boolean) ::
      {:error, binary} | {:error_code, any} | {:ok, %{metadata: any}},
    {:ok_store_uri, %{metadata: any}, binary()}
  )
  def fetch_json(uri, token_id \\ nil, hex_token_id \\ nil, from_base_uri? \\ false)

  def fetch_json({:ok, [""]}, _token_id, _hex_token_id, _from_base_uri?) do
    {:error, @no_uri_error}
  end

  def fetch_json(uri, token_id, hex_token_id, from_base_uri?) do
    fetch_json_from_uri(uri, [ipfs?: false], token_id, hex_token_id, from_base_uri?)
  end

  defp fetch_json_from_uri(_uri, _ipfs_params, _token_id, _hex_token_id, _from_base_uri?)

  defp fetch_json_from_uri({:error, error}, _ipfs_params, _token_id, _hex_token_id, _from_base_uri?) do
    error = to_string(error)

    if contract_failure?({:error, error}) do
      {:error, @vm_execution_error}
    else
      Logger.warning(["Unknown metadata format error #{inspect(error)}."], fetcher: :token_instances)

      # truncate error since it will be stored in DB
      {:error, truncate_error(error)}
    end
  end

  defp fetch_json_from_uri({:ok, ["'" <> token_uri]}, ipfs_params, token_id, hex_token_id, from_base_uri?) do
    token_uri = token_uri |> String.split("'") |> List.first()
    fetch_metadata_inner(token_uri, ipfs_params, token_id, hex_token_id, from_base_uri?)
  end

  defp fetch_json_from_uri(
         {:ok, [type = "data:application/json;utf8," <> json]},
         ipfs_params,
         token_id,
         hex_token_id,
         from_base_uri?
       ) do
    fetch_json_from_json_string(json, ipfs_params, token_id, hex_token_id, from_base_uri?, type)
  end

  defp fetch_json_from_uri(
         {:ok, [type = "data:application/json," <> json]},
         ipfs_params,
         token_id,
         hex_token_id,
         from_base_uri?
       ) do
    fetch_json_from_json_string(json, ipfs_params, token_id, hex_token_id, from_base_uri?, type)
  end

  defp fetch_json_from_uri(
         {:ok, ["data:application/json;base64," <> base64_encoded_json]},
         ipfs_params,
         token_id,
         hex_token_id,
         from_base_uri?
       ) do
    with :ok <- check_payload_size(base64_encoded_json),
         {:ok, base64_decoded} <- Base.decode64(base64_encoded_json) do
      fetch_json_from_uri({:ok, [base64_decoded]}, ipfs_params, token_id, hex_token_id, from_base_uri?)
    else
      {:error, @metadata_too_large} = error -> error
      _ -> {:error, @invalid_base64_data}
    end
  rescue
    e ->
      Logger.warning(
        [
          "Unknown metadata format base64 #{inspect(base64_encoded_json)}.",
          Exception.format(:error, e, __STACKTRACE__)
        ],
        fetcher: :token_instances
      )

      {:error, @invalid_base64_data}
  end

  defp fetch_json_from_uri({:ok, [token_uri_string]}, ipfs_params, token_id, hex_token_id, from_base_uri?) do
    fetch_from_ipfs_or_ar?(token_uri_string, ipfs_params, token_id, hex_token_id, from_base_uri?)
  end

  defp fetch_json_from_uri(uri, _ipfs_params, _token_id, _hex_token_id, _from_base_uri?) do
    Logger.warning(["Unknown metadata uri format #{inspect(uri)}."], fetcher: :token_instances)

    {:error, "unknown metadata uri format"}
  end

  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp fetch_from_ipfs_or_ar?(token_uri_string, ipfs_params, token_id, hex_token_id, from_base_uri?) do
    case classify_nft_url(token_uri_string) do
      {:ipfs, resource_id} ->
        fetch_ipfs_resource(resource_id, hex_token_id)

      {:arweave, resource_id} ->
        fetch_from_arweave(resource_id, hex_token_id)

      {:swarm, resource_id} ->
        fetch_from_swarm_if_valid_hash(resource_id, hex_token_id)

      {:regular, url} ->
        fetch_metadata_inner(url, ipfs_params, token_id, hex_token_id, from_base_uri?)

      {:bare_path, path} ->
        fetch_from_bare_path(path, token_uri_string, hex_token_id)
    end
  rescue
    e ->
      Logger.warning(
        ["Unknown metadata format #{inspect(token_uri_string)}.", Exception.format(:error, e, __STACKTRACE__)],
        fetcher: :token_instances
      )

      {:error, "invalid token_uri_string"}
  end

  # A bare path is either an IPFS CID/path or raw JSON returned directly by `tokenURI`.
  defp fetch_from_bare_path(path, token_uri_string, hex_token_id) do
    if ipfs_resource_id?(path) do
      fetch_from_ipfs(path, hex_token_id)
    else
      with :ok <- check_payload_size(token_uri_string) do
        json = ExplorerHelper.decode_json(token_uri_string, true)

        check_type(json, hex_token_id)
      end
    end
  end

  defp fetch_json_from_json_string(json, ipfs_params, token_id, hex_token_id, from_base_uri?, type) do
    with :ok <- check_payload_size(json) do
      decoded_json = URI.decode(json)

      fetch_json_from_uri({:ok, [decoded_json]}, ipfs_params, token_id, hex_token_id, from_base_uri?)
    end
  rescue
    e ->
      Logger.warning(["Unknown metadata format #{inspect(json)}.", Exception.format(:error, e, __STACKTRACE__)],
        fetcher: :token_instances
      )

      {:error, "invalid #{type}"}
  end

  # Refuses to contact the gateway for anything that is not a well-formed IPFS resource id.
  defp fetch_ipfs_resource(resource_id, hex_token_id) do
    if ipfs_resource_id?(resource_id) do
      fetch_from_ipfs(resource_id, hex_token_id)
    else
      {:error, @invalid_ipfs_resource_id_error}
    end
  end

  defp fetch_from_ipfs(ipfs_uid, hex_token_id) do
    ipfs_url = ipfs_link(ipfs_uid)
    public_ipfs_url = public_ipfs_link(ipfs_uid)

    ipfs_params = [ipfs?: true, public_ipfs_url: public_ipfs_url]

    fetch_metadata_inner(ipfs_url, ipfs_params, nil, hex_token_id)
  end

  defp fetch_from_arweave(uid, hex_token_id) do
    arweave_url = arweave_link(uid)

    ipfs_params = [ipfs?: false, arweave?: true]
    fetch_metadata_inner(arweave_url, ipfs_params, nil, hex_token_id)
  end

  defp fetch_from_swarm(uid, hex_token_id) do
    url = swarm_link(uid)
    fetch_metadata_inner(url, [ipfs?: false, swarm?: true], nil, hex_token_id)
  end

  defp fetch_from_swarm_if_valid_hash(uid, hex_token_id) do
    if is_binary(uid) and valid_swarm_hash?(uid) do
      fetch_from_swarm(uid, hex_token_id)
    else
      {:error, @invalid_swarm_path}
    end
  end

  defp fetch_metadata_inner(uri, ipfs_params, token_id, hex_token_id, from_base_uri? \\ false)

  defp fetch_metadata_inner(uri, ipfs_params, token_id, hex_token_id, from_base_uri?) do
    prepared_uri = substitute_token_id_to_token_uri(uri, token_id, hex_token_id, from_base_uri?)
    fetch_metadata_from_uri(prepared_uri, ipfs_params, hex_token_id)
  rescue
    e ->
      Logger.warning(
        ["Could not prepare token uri #{inspect(uri)}.", Exception.format(:error, e, __STACKTRACE__)],
        fetcher: :token_instances
      )

      {:error, "preparation error"}
  end

  @doc """
  Fetches metadata from a given URI.

  ## Parameters

    - `uri` (String): The URI from which to fetch metadata.
    - `ipfs_params` (keyword): Params for cases when metadata should be fetched from IPFS. Example: [ipfs?: true, public_ipfs_url: "https://ipfs.io/ipfs/{id}"]
    - `hex_token_id` (String, optional): A hexadecimal token ID, defaults to `nil`.

  ## Returns

    - `{:ok, metadata}` on success.
    - `{:error, reason}` on failure.

  ## Examples

      iex> fetch_metadata_from_uri("http://example.com/metadata", [ipfs?: false])
      {:ok, %{"name" => "Example Token", "description" => "An example token"}}

      iex> fetch_metadata_from_uri("http://localhost/metadata", [ipfs?: false])
      {:error, :blacklist}

  """
  @spec fetch_metadata_from_uri(String.t(), keyword(), String.t() | nil) :: {:ok, %{metadata: any}} | {:error, binary()}
  def fetch_metadata_from_uri(uri, ipfs_params, hex_token_id \\ nil) do
    fetch_metadata_from_uri_request(uri, hex_token_id, ipfs_params)
  end

  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp fetch_metadata_from_uri_request(uri, hex_token_id, ipfs_params) do
    headers =
      cond do
        ipfs?(ipfs_params) -> ipfs_headers()
        swarm?(ipfs_params) -> swarm_headers()
        true -> @default_headers
      end

    resource = resource_label(ipfs_params)

    case SafeFetch.request(
           uri,
           headers,
           [
             validate_host?: regular_url?(ipfs_params),
             transport_opts: [
               timeout: 30_000,
               recv_timeout: 30_000,
               pool: :token_instance_fetcher,
               max_body_length: max_metadata_size()
             ]
           ],
           fn request_uri, request_headers, request_opts ->
             response = HttpClient.get(request_uri, request_headers, request_opts)
             Instrumenter.nft_metadata_request(resource, request_status(response))
             response
           end
         ) do
      {:ok, %{body: body, status_code: 200, headers: response_headers}} ->
        content_type = get_content_type_from_headers(response_headers)

        case check_content_type(content_type, uri, hex_token_id, body, ipfs_params) do
          {:ok, metadata} ->
            process_result(metadata, uri, ipfs_params)

          {:error, reason} ->
            {:error, reason}
        end

      {:ok, %{body: body, status_code: code}} ->
        Logger.debug(
          ["Request to token uri: #{inspect(uri)} failed with code #{code}. Body:", inspect(body)],
          fetcher: :token_instances
        )

        {:error_code, code}

      {:error, reason} when reason in @url_validation_errors ->
        if reason == :blacklist do
          Logger.warning(
            [
              "Request to token uri failed: #{inspect(uri)}.",
              "Host is blacklisted.",
              "To disable IPs blacklisting set INDEXER_TOKEN_INSTANCE_HOST_FILTERING_ENABLED=false"
            ],
            fetcher: :token_instances
          )
        end

        {:error, reason |> to_string() |> truncate_error()}

      # Tesla/Mint returns the bare atom, HTTPoison wraps it in `%HTTPoison.Error{}`.
      {:error, :body_too_large} ->
        metadata_too_large_error(uri)

      {:error, %{reason: :body_too_large}} ->
        metadata_too_large_error(uri)

      {:error, reason} ->
        Logger.warning(
          ["Request to token uri failed: #{inspect(uri)}.", inspect(reason)],
          fetcher: :token_instances
        )

        {:error, reason |> inspect() |> truncate_error()}
    end
  rescue
    e ->
      Logger.warning(
        ["Could not send request to token uri #{inspect(uri)}.", Exception.format(:error, e, __STACKTRACE__)],
        fetcher: :token_instances
      )

      {:error, "request error"}
  end

  defp process_result(metadata, uri, ipfs_params) do
    if arweave?(ipfs_params) || ipfs?(ipfs_params) || swarm?(ipfs_params) do
      {:ok, metadata}
    else
      {:ok_store_uri, metadata, uri}
    end
  end

  defp ipfs?(ipfs_params) do
    Keyword.get(ipfs_params, :ipfs?)
  end

  defp arweave?(ipfs_params) do
    Keyword.get(ipfs_params, :arweave?)
  end

  defp swarm?(ipfs_params) do
    Keyword.get(ipfs_params, :swarm?)
  end

  # A regular (attacker-controlled) URL, as opposed to one resolved to an operator-trusted
  # IPFS/Arweave/Swarm gateway. Only regular URLs have their host validated against the
  # SSRF blacklist.
  defp regular_url?(ipfs_params) do
    !(ipfs?(ipfs_params) || arweave?(ipfs_params) || swarm?(ipfs_params))
  end

  # The `resource` label of the `nft_metadata_requests_count` metric.
  @spec resource_label(keyword()) :: String.t()
  defp resource_label(ipfs_params) do
    cond do
      ipfs?(ipfs_params) -> "ipfs"
      arweave?(ipfs_params) -> "arweave"
      swarm?(ipfs_params) -> "swarm"
      true -> "regular"
    end
  end

  # Converts an HTTP response into the `status` label of the `nft_metadata_requests_count`
  # metric. The remote host is untrusted, so only a bounded set of values is produced: error
  # reasons and status codes out of the known range are not used as label values.
  @spec request_status({:ok, map()} | {:error, any()}) :: String.t()
  defp request_status({:ok, %{status_code: 200}}), do: "ok"
  defp request_status({:ok, %{status_code: code}}) when code in 300..599, do: to_string(code)
  defp request_status({:ok, _response}), do: "unexpected_status"
  defp request_status({:error, :body_too_large}), do: "body_too_large"
  defp request_status({:error, %{reason: :body_too_large}}), do: "body_too_large"
  defp request_status({:error, _reason}), do: "transport_error"

  defp check_content_type(content_type, uri, hex_token_id, body, ipfs_params) do
    image = image?(content_type)
    video = video?(content_type)
    public_ipfs_url = Keyword.get(ipfs_params, :public_ipfs_url)

    if content_type && (image || video) do
      json = if image, do: %{"image" => public_ipfs_url || uri}, else: %{"animation_url" => public_ipfs_url || uri}

      check_type(json, nil)
    else
      json = ExplorerHelper.decode_json(body, true)

      check_type(json, hex_token_id)
    end
  end

  defp get_content_type_from_headers(headers) do
    {_, content_type} =
      Enum.find(headers, fn {header_name, _header_value} ->
        String.downcase(header_name) == "content-type"
      end) || {nil, nil}

    content_type
  end

  defp image?(content_type) do
    content_type && String.starts_with?(content_type, "image/")
  end

  defp video?(content_type) do
    content_type && String.starts_with?(content_type, "video/")
  end

  defp check_type(json, nil) when is_map(json) do
    {:ok, %{metadata: json}}
  end

  # Every `{id}` (4 bytes) becomes a 64-char hex token id, so a payload that fit before
  # substitution can grow up to 16x here; it is measured again before being decoded and stored.
  defp check_type(json, hex_token_id) when is_map(json) do
    substituted_json =
      json
      |> Utils.JSON.encode!()
      |> String.replace(@erc1155_token_id_placeholder, hex_token_id)

    with :ok <- check_payload_size(substituted_json) do
      metadata =
        case Utils.JSON.decode(substituted_json) do
          {:ok, map} -> map
          _ -> json
        end

      {:ok, %{metadata: metadata}}
    end
  end

  defp check_type(_, _) do
    {:error, "wrong metadata type"}
  end

  defp substitute_token_id_to_token_uri(base_uri, nil, _empty_token_id, true) do
    base_uri
  end

  defp substitute_token_id_to_token_uri(base_uri, token_id, _empty_token_id, true) do
    if String.ends_with?(base_uri, "/") do
      base_uri <> to_string(token_id)
    else
      base_uri <> "/" <> to_string(token_id)
    end
  end

  defp substitute_token_id_to_token_uri(token_uri, _token_id, empty_token_id, _from_base_uri?)
       when empty_token_id in [nil, ""],
       do: token_uri

  defp substitute_token_id_to_token_uri(token_uri, _token_id, hex_token_id, _from_base_uri?) do
    String.replace(token_uri, @erc1155_token_id_placeholder, hex_token_id)
  end

  @doc """
  Checks whether `resource_id` can be requested from an IPFS gateway.

  A resource id is a content identifier, optionally followed by a path inside
  the content it addresses (`"<cid>/path/to/file"`). Only the content
  identifier is inspected, and two encodings are accepted:

    * version 0: `Qm` followed by 44 base58 characters;
    * version 1 in base32: `b` followed by at least 7 characters of the
      lower-case RFC 4648 alphabet.

  Anything that is not a binary is rejected.

  ## Examples

      iex> Explorer.Token.MetadataRetriever.ipfs_resource_id?("QmT1Yz43R1PLn2RVovAnEM5dHQEvpTcnwgX8zftvY1FcjP/1.json")
      true

      iex> Explorer.Token.MetadataRetriever.ipfs_resource_id?("not-a-content-identifier")
      false
  """
  @spec ipfs_resource_id?(term()) :: boolean()
  def ipfs_resource_id?(resource_id) when is_binary(resource_id) do
    [content_id | _path_inside_content] = String.split(resource_id, "/", parts: 2)

    ipfs_content_id?(content_id)
  end

  def ipfs_resource_id?(_resource_id), do: false

  defp ipfs_content_id?("Qm" <> base58_digest) when byte_size(base58_digest) == 44 do
    String.match?(base58_digest, ~r/\A[1-9A-HJ-NP-Za-km-z]+\z/)
  end

  defp ipfs_content_id?("b" <> base32_body) when byte_size(base32_body) >= 7 do
    String.match?(base32_body, ~r/\A[a-z2-7]+\z/)
  end

  defp ipfs_content_id?(_content_id), do: false

  @doc """
  Returns `true` when `hash` is a valid ETH Swarm keccak-256 content address.

  Swarm hashes (both legacy and new-style) are 64 lower-case hex characters.
  The function also accepts hashes embedded in a path (e.g.
  `"<hash>/path/to/file"`) by checking only the first path segment, so that
  deep-linked Swarm URLs work correctly.
  """
  @spec valid_swarm_hash?(binary()) :: boolean()
  def valid_swarm_hash?(hash) when is_binary(hash) do
    bare = hash |> String.split("/") |> List.first()
    String.match?(bare, ~r/^[0-9a-f]{64}$/)
  end

  def valid_swarm_hash?(_), do: false

  # Inline payloads (`data:application/json...` and bare JSON returned by `tokenURI`) are decoded in
  # place, so they are bounded before any decoding; base64 payloads are measured in encoded form.
  # Every payload, inline or fetched, is measured once more after `{id}` substitution in `check_type/2`.
  defp check_payload_size(payload) do
    if byte_size(payload) > max_metadata_size() do
      {:error, @metadata_too_large}
    else
      :ok
    end
  end

  defp metadata_too_large_error(uri) do
    Logger.debug(
      ["Request to token uri: #{inspect(uri)} returned a body larger than #{max_metadata_size()} bytes."],
      fetcher: :token_instances
    )

    {:error, @metadata_too_large}
  end

  # Upper bound in bytes for a metadata payload, whether fetched over HTTP or inlined in the
  # token URI. Configured via `INDEXER_TOKEN_INSTANCE_METADATA_MAX_SIZE`.
  @spec max_metadata_size() :: pos_integer()
  defp max_metadata_size do
    :indexer
    |> Application.get_env(Indexer.Fetcher.TokenInstance.Helper, [])
    |> Keyword.get(:max_metadata_size, @default_max_metadata_size)
  end

  @doc """
    Truncate error string to @max_error_length symbols
  """
  @spec truncate_error(binary()) :: binary()
  def truncate_error(error) do
    if String.length(error) > @max_error_length - 2 do
      String.slice(error, 0, @max_error_length - 3) <> "..."
    else
      error
    end
  end
end
