# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.SmartContract.Helper do
  @moduledoc """
  SmartContract helper functions
  """

  require Logger

  alias Explorer.{Chain, Helper}
  alias Explorer.Chain.{Address, Hash, SmartContract}
  alias Explorer.Chain.SmartContract.Proxy
  alias Explorer.Chain.SmartContract.Proxy.Models.Implementation
  alias Explorer.Helper, as: ExplorerHelper
  alias Explorer.SmartContract.{CreationDataResolver, Reader, Writer}

  @api_true [api?: true]

  def queryable_method?(method) do
    method["constant"] || method["stateMutability"] == "view" || method["stateMutability"] == "pure"
  end

  def constructor?(function), do: function["type"] == "constructor"

  def event?(function), do: function["type"] == "event"

  def error?(function), do: function["type"] == "error"

  @doc """
    Checks whether the function which is not queryable can be considered as read
    function or not.
  """
  @spec read_with_wallet_method?(%{}) :: true | false
  def read_with_wallet_method?(function),
    do:
      !error?(function) && !event?(function) && !constructor?(function) &&
        !empty_outputs?(function) && !Writer.write_function?(function)

  def empty_outputs?(function), do: is_nil(function["outputs"]) || function["outputs"] == []

  def payable?(function), do: function["stateMutability"] == "payable" || function["payable"]

  def nonpayable?(function) do
    if function["type"] do
      function["stateMutability"] == "nonpayable" ||
        (!function["payable"] && !function["constant"] && !function["stateMutability"])
    else
      false
    end
  end

  def add_contract_code_md5(%{address_hash: address_hash_string} = attrs) when is_binary(address_hash_string) do
    with {:ok, address_hash} <- Chain.string_to_address_hash(address_hash_string),
         {:ok, address} <- Chain.hash_to_address(address_hash) do
      attrs_extend_with_contract_code_md5(attrs, address)
    else
      _ -> attrs
    end
  end

  def add_contract_code_md5(%{address_hash: address_hash} = attrs) do
    case Chain.hash_to_address(address_hash) do
      {:ok, address} ->
        attrs_extend_with_contract_code_md5(attrs, address)

      _ ->
        attrs
    end
  end

  def add_contract_code_md5(attrs), do: attrs

  @doc """
  Calculates MD5 hash of given binary.

  Used as a non-security fingerprint of contract bytecode (`contract_code_md5`),
  not for any cryptographic purpose.
  """
  @spec md5(binary()) :: String.t()
  # sobelow_skip ["Crypto.WeakHash"]
  def md5(bytes) do
    :md5
    |> :crypto.hash(bytes)
    |> Base.encode16(case: :lower)
  end

  defp attrs_extend_with_contract_code_md5(attrs, address) do
    if address.contract_code do
      contract_code_md5 = md5(address.contract_code.bytes)

      attrs
      |> Map.put_new(:contract_code_md5, contract_code_md5)
    else
      attrs
    end
  end

  @doc """
  Escapes only < and > symbols
  """
  @spec escape_minimal(any()) :: any()
  def escape_minimal(input) when is_binary(input) do
    input
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  def escape_minimal(other), do: other

  def sol_file?(filename) do
    case List.last(String.split(String.downcase(filename), ".")) do
      "sol" ->
        true

      _ ->
        false
    end
  end

  def json_file?(filename) do
    case List.last(String.split(String.downcase(filename), ".")) do
      "json" ->
        true

      _ ->
        false
    end
  end

  @doc """
  Prepares the bytecode for a microservice by processing the given body, creation input, and deployed bytecode.

  ## Parameters

    - body: The body of the request or data to be processed.
    - creation_input: The input data used during the creation of the smart contract.
    - deployed_bytecode: The bytecode of the deployed smart contract.

  ## Returns

  The processed bytecode ready for the microservice.
  """
  @spec prepare_bytecode_for_microservice(map(), binary() | nil, binary() | nil) :: map()
  def prepare_bytecode_for_microservice(body, creation_input, deployed_bytecode)

  def prepare_bytecode_for_microservice(body, creation_input, deployed_bytecode) when is_nil(creation_input) do
    if Application.get_env(:explorer, :chain_type) == :zksync do
      body
      |> Map.put("code", deployed_bytecode)
    else
      body
      |> Map.put("bytecodeType", "DEPLOYED_BYTECODE")
      |> Map.put("bytecode", deployed_bytecode)
    end
  end

  def prepare_bytecode_for_microservice(body, creation_bytecode, _deployed_bytecode) do
    body
    |> Map.put("bytecodeType", "CREATION_INPUT")
    |> Map.put("bytecode", creation_bytecode)
  end

  def cast_libraries(map) do
    map |> Map.values() |> List.first() |> cast_libraries(map)
  end

  def cast_libraries(value, map) when is_map(value),
    do:
      map
      |> Map.values()
      |> Enum.reduce(%{}, fn map, acc -> Map.merge(acc, map) end)

  def cast_libraries(_value, map), do: map

  def contract_creation_input(address_hash) do
    case Chain.smart_contract_creation_transaction_bytecode(address_hash) do
      %{init: init, created_contract_code: _created_contract_code} ->
        init

      _ ->
        nil
    end
  end

  @doc """
    Returns a tuple: `{creation_bytecode, deployed_bytecode, metadata}` where `metadata` is a map:
      {
        "blockNumber": "string",
        "chainId": "string",
        "contractAddress": "string",
        "creationCode": "string",
        "deployer": "string",
        "runtimeCode": "string",
        "transactionHash": "string",
        "transactionIndex": "string"
      }

    Metadata will be sent to a verifier microservice.

    ## Options

      * `:on_demand?` - when `true` and the creation data is not in the DB,
        `Explorer.SmartContract.CreationDataResolver.resolve/1` is called to
        discover it from the JSON RPC node (blocking, bounded by its `max_wait`).
        Defaults to `false`.

    `"chainId"` is **absent** from the metadata when `:on_demand?` is `true` and
    the creation data could not be resolved (including when the resolver is
    disabled). eth-bytecode-db treats a request with a chain id and no creation
    fields as a genesis contract, which would write a bogus deployment to the
    Verifier Alliance DB for factory-created contracts. Without a chain id it
    only verifies. Confirmed genesis contracts (code present in block 0) keep
    `"chainId"` and no creation fields.
  """
  @spec fetch_data_for_verification(binary() | Hash.t(), binary() | nil, keyword()) ::
          {binary() | nil, binary(), map()}
  def fetch_data_for_verification(address_hash, deployed_bytecode \\ nil, options \\ []) do
    deployed_bytecode = deployed_bytecode || Chain.smart_contract_bytecode(address_hash)

    base_metadata = %{
      "contractAddress" => to_string(address_hash),
      "runtimeCode" => to_string(deployed_bytecode)
    }

    metadata_with_chain_id = Map.put(base_metadata, "chainId", Application.get_env(:block_scout_web, :chain_id))

    if Application.get_env(:explorer, :chain_type) == :zksync do
      {nil, deployed_bytecode, metadata_with_chain_id}
    else
      case SmartContract.creation_transaction_with_bytecode(address_hash) do
        %{init: init, transaction: transaction} ->
          {init, deployed_bytecode, transaction |> transaction_to_metadata(init) |> Map.merge(metadata_with_chain_id)}

        %{init: init, internal_transaction: internal_transaction} ->
          {init, deployed_bytecode,
           internal_transaction |> internal_transaction_to_metadata(init) |> Map.merge(metadata_with_chain_id)}

        _ ->
          fetch_creation_data_on_demand(
            Keyword.get(options, :on_demand?, false),
            address_hash,
            deployed_bytecode,
            base_metadata,
            metadata_with_chain_id
          )
      end
    end
  end

  defp fetch_creation_data_on_demand(false, _address_hash, deployed_bytecode, _base_metadata, metadata_with_chain_id) do
    {nil, deployed_bytecode, metadata_with_chain_id}
  end

  defp fetch_creation_data_on_demand(true, address_hash, deployed_bytecode, base_metadata, metadata_with_chain_id) do
    case CreationDataResolver.resolve(address_hash) do
      {:ok, %{init: init} = creation_data} ->
        {init, deployed_bytecode, creation_data |> creation_data_to_metadata() |> Map.merge(metadata_with_chain_id)}

      {:error, :genesis} ->
        {nil, deployed_bytecode, metadata_with_chain_id}

      {:error, reason} ->
        Logger.info("Creation data for #{address_hash} is unavailable (#{inspect(reason)}); omitting chainId")

        {nil, deployed_bytecode, base_metadata}
    end
  end

  defp creation_data_to_metadata(creation_data) do
    %{
      "blockNumber" => to_string(creation_data.block_number),
      "transactionHash" => to_string(creation_data.transaction_hash),
      "transactionIndex" => to_string(creation_data.transaction_index),
      "deployer" => to_string(creation_data.from_address_hash),
      "creationCode" => to_string(creation_data.init)
    }
  end

  defp transaction_to_metadata(transaction, init) do
    %{
      "blockNumber" => to_string(transaction.block_number),
      "transactionHash" => to_string(transaction.hash),
      "transactionIndex" => to_string(transaction.index),
      "deployer" => to_string(transaction.from_address_hash),
      "creationCode" => to_string(init)
    }
  end

  defp internal_transaction_to_metadata(internal_transaction, init) do
    %{
      "blockNumber" => to_string(internal_transaction.block_number),
      "transactionHash" => to_string(internal_transaction.transaction.hash),
      "transactionIndex" => to_string(internal_transaction.transaction_index),
      "deployer" => to_string(internal_transaction.from_address_hash),
      "creationCode" => to_string(init)
    }
  end

  @doc """
    Prepare license type for verification.
  """
  @spec prepare_license_type(any()) :: atom() | integer() | binary() | nil
  def prepare_license_type(atom_or_integer) when is_atom(atom_or_integer) or is_integer(atom_or_integer),
    do: atom_or_integer

  def prepare_license_type(binary) when is_binary(binary), do: Helper.parse_integer(binary) || binary
  def prepare_license_type(_), do: nil

  @doc """
  Parses contract language for the Solidity verification flow.

  Accepts `"language"` or `:language` set to `"yul"` or `:yul` and returns
  `:yul`. For all other values, defaults to `:solidity`.
  """
  @spec parse_solidity_verification_language(map()) :: :solidity | :yul
  def parse_solidity_verification_language(params) do
    language = params["language"] || params[:language]

    if language in ["yul", :yul] do
      :yul
    else
      :solidity
    end
  end

  @doc """
  Builds the error changeset broadcast as the verification result when a verification
  job crashed before producing its own result.

  ## Parameters
  - `address_hash`: The address of the contract being verified.

  ## Returns
  - An invalid `Ecto.Changeset.t()` carrying the "unknown error" message.
  """
  @spec verification_crash_changeset(binary() | Hash.Address.t()) :: Ecto.Changeset.t()
  def verification_crash_changeset(address_hash) do
    # `verification_with_files? = true` is passed not because of files: it skips the
    # required fields validation (only the address is known here, so the result would
    # be full of irrelevant "can't be blank" errors) and puts the error on `:files`
    # instead of `:contract_source_code`, as the crash isn't related to the source code.
    %SmartContract{}
    |> SmartContract.invalid_contract_changeset(%{address_hash: address_hash}, :unknown_error, nil, true)
    |> Map.put(:action, :insert)
  end

  @doc """
  Pre-fetches implementation for unverified smart-contract or verified proxy smart-contract
  """
  @spec pre_fetch_implementations(Address.t()) :: Implementation.t() | nil
  def pre_fetch_implementations(address) do
    implementation =
      with {:verified_smart_contract, %SmartContract{}} <- {:verified_smart_contract, address.smart_contract},
           {:proxy?, true} <- {:proxy?, address_is_proxy?(address, @api_true)},
           # we should fetch implementations only for original smart-contract and exclude fetching implementations of bytecode twin
           {:bytecode_twin?, false} <- {:bytecode_twin?, address.hash != address.smart_contract.address_hash} do
        Implementation.get_implementation(address.smart_contract, @api_true)
      else
        {:bytecode_twin?, true} ->
          nil

        {:verified_smart_contract, _} ->
          if Address.smart_contract?(address) do
            smart_contract = %SmartContract{
              address_hash: address.hash
            }

            Implementation.get_implementation(smart_contract, @api_true)
          end

        {:proxy?, false} ->
          nil
      end

    implementation
    |> Chain.select_repo(@api_true).preload(Implementation.proxy_implementations_addresses_association())
  end

  @doc """
  Checks if given address is proxy smart contract
  """
  @spec address_is_proxy?(Address.t(), list()) :: boolean()
  def address_is_proxy?(address, options \\ [])

  def address_is_proxy?(%Address{smart_contract: %SmartContract{} = smart_contract}, options) do
    Proxy.proxy_contract?(smart_contract, options)
  end

  def address_is_proxy?(%Address{smart_contract: _}, _), do: false

  @doc """
  Gets binary hash string from contract's getter.
  """
  @spec get_binary_string_from_contract_getter(binary(), binary(), SmartContract.abi(), list()) ::
          binary() | [binary()] | nil | :error
  def get_binary_string_from_contract_getter(signature, address_hash_string, abi, params \\ []) do
    binary_hash =
      case Reader.query_contract(
             address_hash_string,
             abi,
             %{
               "#{signature}" => params
             },
             false
           ) do
        %{^signature => {:ok, [result]}} ->
          result

        %{^signature => {:error, _error}} ->
          :error

        _ ->
          nil
      end

    # todo: Dangerous, fix with https://github.com/blockscout/blockscout/issues/12544
    ExplorerHelper.add_0x_prefix(binary_hash)
  end
end
