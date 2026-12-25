# SPDX-License-Identifier: LicenseRef-Blockscout
# credo:disable-for-this-file
defmodule Explorer.SmartContract.Solidity.Verifier do
  @moduledoc """
  Module responsible to verify the Smart Contract.

  Given a contract source code the bytecode will be generated  and matched
  against the existing Creation Address Bytecode, if it matches the contract is
  then Verified.
  """

  import Explorer.SmartContract.Helper,
    only: [
      cast_libraries: 1,
      fetch_data_for_verification: 3,
      parse_solidity_verification_language: 1,
      prepare_bytecode_for_microservice: 3
    ]

  import Explorer.Helper, only: [parse_boolean: 1]

  alias ABI.{FunctionSelector, TypeDecoder, TypeEncoder}
  alias Explorer.Chain
  alias Explorer.Chain.{Data, Hash, SmartContract}
  alias Explorer.SmartContract.RustVerifierInterface
  alias Explorer.SmartContract.Solidity.CodeCompiler

  require Logger

  @bytecode_hash_options ["default", "none", "bzzr1"]

  @optimization_runs 200

  # Values in the ABI encoding occupy at least one 32-byte word
  @min_abi_size 32

  def evaluate_authenticity(_, %{"contract_source_code" => ""}),
    do: {:error, :contract_source_code}

  def evaluate_authenticity(address_hash, params) do
    try do
      evaluate_authenticity_inner(RustVerifierInterface.enabled?(), address_hash, params)
    rescue
      exception ->
        Logger.error(fn ->
          [
            "Error while verifying smart-contract address: #{address_hash}, params: #{inspect(params, limit: :infinity, printable_limit: :infinity)}: ",
            Exception.format(:error, exception, __STACKTRACE__)
          ]
        end)

        {:error, Exception.message(exception)}
    end
  end

  defp evaluate_authenticity_inner(true, address_hash, params) do
    {creation_transaction_input, deployed_bytecode, verifier_metadata} =
      fetch_data_for_verification(address_hash, nil, on_demand?: true)

    %{}
    |> prepare_bytecode_for_microservice(creation_transaction_input, deployed_bytecode)
    |> Map.put("sourceFiles", %{
      "#{params["name"]}.#{smart_contract_source_file_extension(params)}" => params["contract_source_code"]
    })
    |> Map.put("libraries", params["external_libraries"])
    |> Map.put("optimizationRuns", prepare_optimization_runs(params["optimization"], params["optimization_runs"]))
    |> Map.put("evmVersion", Map.get(params, "evm_version", "default"))
    |> Map.put("compilerVersion", params["compiler_version"])
    |> RustVerifierInterface.verify_multi_part(verifier_metadata)
  end

  defp evaluate_authenticity_inner(false, address_hash, params) do
    if is_nil(params["name"]) or params["name"] == "" do
      {:error, :name}
    else
      latest_evm_version = List.last(CodeCompiler.evm_versions(:solidity))
      evm_version = Map.get(params, "evm_version", latest_evm_version)

      all_versions = [evm_version | previous_evm_versions(evm_version)]

      all_versions_extra = all_versions ++ [evm_version]

      Enum.reduce_while(all_versions_extra, false, fn version, acc ->
        case acc do
          {:ok, _} = result ->
            {:cont, result}

          {:error, error}
          when error in [:name, :no_creation_data, :deployed_bytecode, :compiler_version, :constructor_arguments] ->
            {:halt, acc}

          _ ->
            cur_params = Map.put(params, "evm_version", version)
            {:cont, verify(address_hash, cur_params)}
        end
      end)
    end
  end

  defp smart_contract_source_file_extension(params) do
    if parse_solidity_verification_language(params) == :yul, do: "yul", else: "sol"
  end

  defp prepare_optimization_runs(false_, _) when false_ in [false, "false"], do: nil

  defp prepare_optimization_runs(true_, runs) when true_ in [true, "true"] and is_number(runs) do
    runs
  end

  defp prepare_optimization_runs(true_, runs) when true_ in [true, "true"] do
    case Integer.parse(runs) do
      {runs_integer, ""} ->
        runs_integer

      _ ->
        nil
    end
  end

  def evaluate_authenticity_via_standard_json_input(address_hash, params, json_input) do
    try do
      evaluate_authenticity_via_standard_json_input_inner(
        RustVerifierInterface.enabled?(),
        address_hash,
        params,
        json_input
      )
    rescue
      exception ->
        Logger.error(fn ->
          [
            "Error while verifying smart-contract address: #{address_hash}, params: #{inspect(params, limit: :infinity, printable_limit: :infinity)}, json_input: #{inspect(json_input, limit: :infinity, printable_limit: :infinity)}: ",
            Exception.format(:error, exception, __STACKTRACE__)
          ]
        end)
    end
  end

  def evaluate_authenticity_via_standard_json_input_inner(true, address_hash, params, json_input) do
    {creation_transaction_input, deployed_bytecode, verifier_metadata} =
      fetch_data_for_verification(address_hash, nil, on_demand?: true)

    verification_params =
      if Application.get_env(:explorer, :chain_type) == :zksync do
        %{
          "solcCompiler" => params["compiler_version"],
          "zkCompiler" => params["zk_compiler_version"],
          "constructorArguments" => params["constructor_arguments"]
        }
      else
        %{"compilerVersion" => params["compiler_version"]}
      end

    verification_params
    |> prepare_bytecode_for_microservice(creation_transaction_input, deployed_bytecode)
    |> Map.put("input", json_input)
    |> (&if(Application.get_env(:explorer, :chain_type) == :zksync,
          do: RustVerifierInterface.zksync_verify_standard_json_input(&1, verifier_metadata),
          else: RustVerifierInterface.verify_standard_json_input(&1, verifier_metadata)
        )).()
  end

  def evaluate_authenticity_via_standard_json_input_inner(false, address_hash, params, json_input) do
    verify(address_hash, params, json_input)
  end

  def evaluate_authenticity_via_multi_part_files(address_hash, params, files) do
    {creation_transaction_input, deployed_bytecode, verifier_metadata} =
      fetch_data_for_verification(address_hash, nil, on_demand?: true)

    %{}
    |> prepare_bytecode_for_microservice(creation_transaction_input, deployed_bytecode)
    |> Map.put("sourceFiles", files)
    |> Map.put("libraries", params["external_libraries"])
    |> Map.put("optimizationRuns", prepare_optimization_runs(params["optimization"], params["optimization_runs"]))
    |> Map.put("evmVersion", Map.get(params, "evm_version", "default"))
    |> Map.put("compilerVersion", params["compiler_version"])
    |> RustVerifierInterface.verify_multi_part(verifier_metadata)
  end

  defp verify(address_hash, params, json_input) do
    name = Map.get(params, "name", "")
    compiler_version = Map.fetch!(params, "compiler_version")
    constructor_arguments = Map.get(params, "constructor_arguments", "")
    autodetect_constructor_arguments = params |> Map.get("autodetect_constructor_args", "false") |> parse_boolean()

    solc_output =
      CodeCompiler.run(
        [
          name: name,
          compiler_version: compiler_version
        ],
        json_input
      )

    case solc_output do
      {:ok, candidates} ->
        case Utils.JSON.decode(json_input) do
          {:ok, map_json_input} ->
            Enum.reduce_while(candidates, %{}, fn candidate, _acc ->
              file_path = candidate["file_path"]
              source_code = map_json_input["sources"][file_path]["content"]
              contract_name = candidate["name"]

              case compare_bytecodes(
                     candidate,
                     address_hash,
                     constructor_arguments,
                     autodetect_constructor_arguments
                   ) do
                {:ok, verified_data} ->
                  secondary_sources =
                    for {file, %{"content" => source}} <- map_json_input["sources"],
                        file != file_path,
                        do: %{"file_name" => file, "contract_source_code" => source, "address_hash" => address_hash}

                  additional_params =
                    map_json_input
                    |> extract_settings_from_json()
                    |> Map.put("contract_source_code", source_code)
                    |> Map.put("file_path", file_path)
                    |> Map.put("name", contract_name)
                    |> Map.put("secondary_sources", secondary_sources)
                    |> Map.put("compiler_settings", map_json_input["settings"])
                    |> Map.put("external_libraries", cast_libraries(map_json_input["settings"]["libraries"] || %{}))

                  {:halt, {:ok, verified_data, additional_params}}

                err ->
                  {:cont, {:error, err}}
              end
            end)

          _ ->
            {:error, :json}
        end

      error_response ->
        error_response
    end
  end

  defp extract_settings_from_json(json_input) when is_map(json_input) do
    %{"enabled" => optimization, "runs" => optimization_runs} = json_input["settings"]["optimizer"]

    optimization_runs =
      if Application.get_env(:explorer, :chain_type) == :zksync,
        do: to_string(optimization_runs),
        else: optimization_runs

    %{"optimization" => optimization}
    |> (&if(parse_boolean(optimization), do: Map.put(&1, "optimization_runs", optimization_runs), else: &1)).()
  end

  defp verify(address_hash, params) do
    name = Map.fetch!(params, "name")
    contract_source_code = Map.fetch!(params, "contract_source_code")
    optimization = Map.fetch!(params, "optimization")
    compiler_version = Map.fetch!(params, "compiler_version")
    external_libraries = Map.get(params, "external_libraries", %{})
    constructor_arguments = Map.get(params, "constructor_arguments", "")
    evm_version = Map.get(params, "evm_version")
    optimization_runs = Map.get(params, "optimization_runs", @optimization_runs)
    autodetect_constructor_arguments = params |> Map.get("autodetect_constructor_args", "true") |> parse_boolean()

    if is_compiler_version_at_least_0_6_0?(compiler_version) do
      Enum.reduce_while(@bytecode_hash_options, false, fn option, acc ->
        case acc do
          {:ok, _} = result ->
            {:halt, result}

          {:error, error}
          when error in [:name, :no_creation_data, :deployed_bytecode, :compiler_version, :constructor_arguments] ->
            {:halt, acc}

          _ ->
            solc_output =
              CodeCompiler.run(
                name: name,
                compiler_version: compiler_version,
                code: contract_source_code,
                optimize: optimization,
                optimization_runs: optimization_runs,
                evm_version: evm_version,
                external_libs: external_libraries,
                bytecode_hash: option
              )

            {:cont,
             compare_bytecodes(
               solc_output,
               address_hash,
               constructor_arguments,
               autodetect_constructor_arguments
             )}
        end
      end)
    else
      solc_output =
        CodeCompiler.run(
          name: name,
          compiler_version: compiler_version,
          code: contract_source_code,
          optimize: optimization,
          optimization_runs: optimization_runs,
          evm_version: evm_version,
          external_libs: external_libraries
        )

      compare_bytecodes(
        solc_output,
        address_hash,
        constructor_arguments,
        autodetect_constructor_arguments
      )
    end
  end

  defp is_compiler_version_at_least_0_6_0?("latest"), do: true

  defp is_compiler_version_at_least_0_6_0?(compiler_version) do
    parts =
      compiler_version
      |> String.split("+", parts: 2)
      |> hd()
      |> String.replace("v", "")
      |> String.split(".")

    with [major_str, minor_str | _] <- parts,
         {major, ""} <- Integer.parse(major_str),
         {minor, ""} <- Integer.parse(minor_str) do
      major > 0 || minor >= 6
    else
      _ -> false
    end
  end

  # Exposed for testing of the version-parsing edge cases; see verifier_test.exs.
  @doc false
  def compiler_version_at_least_0_6_0?(compiler_version),
    do: is_compiler_version_at_least_0_6_0?(compiler_version)

  defp compare_bytecodes({:error, :name}, _, _, _), do: {:error, :name}
  defp compare_bytecodes({:error, _}, _, _, _), do: {:error, :compilation}

  defp compare_bytecodes({:error, _, error_message}, _, _, _) do
    {:error, :compilation, error_message}
  end

  defp compare_bytecodes(
         %{"abi" => abi, "bytecode" => bytecode, "deployedBytecode" => deployed_bytecode},
         address_hash,
         arguments_data,
         autodetect_constructor_arguments
       ),
       do:
         compare_bytecodes(
           {:ok, %{"abi" => abi, "bytecode" => bytecode, "deployedBytecode" => deployed_bytecode}},
           address_hash,
           arguments_data,
           autodetect_constructor_arguments
         )

  defp compare_bytecodes(
         {:ok, %{"abi" => abi, "bytecode" => bytecode, "deployedBytecode" => deployed_bytecode}},
         address_hash,
         arguments_data,
         autodetect_constructor_arguments
       ) do
    %{
      "metadata_hash_with_length" => local_meta,
      "trimmed_bytecode" => local_bytecode_without_meta,
      "compiler_version" => solc_local
    } = extract_bytecode_and_metadata_hash(bytecode, deployed_bytecode)

    bc_deployed_bytecode = Chain.smart_contract_bytecode(address_hash)

    bc_creation_transaction_input =
      case Chain.smart_contract_creation_transaction_bytecode(address_hash) do
        %{init: init, created_contract_code: _created_contract_code} ->
          "0x" <> init_without_0x = init
          init_without_0x

        _ ->
          ""
      end

    %{
      "metadata_hash_with_length" => bc_meta,
      "trimmed_bytecode" => bc_creation_transaction_input_without_meta,
      "compiler_version" => solc_bc
    } = extract_bytecode_and_metadata_hash(bc_creation_transaction_input, bc_deployed_bytecode)

    bc_replaced_local =
      case bc_creation_transaction_input_without_meta do
        <<^local_bytecode_without_meta::binary, rest::binary>> -> rest
        _ -> nil
      end

    has_constructor_with_params? = has_constructor_with_params?(abi)

    is_constructor_args_valid? =
      if has_constructor_with_params?, do: parse_constructor_and_return_check_function(abi), else: fn _ -> false end

    empty_constructor_arguments = arguments_data == "" or arguments_data == nil

    cond do
      bc_creation_transaction_input == "" ->
        {:error, :no_creation_data}

      !String.contains?(bc_creation_transaction_input, bc_meta) || bc_deployed_bytecode in ["", "0x"] ->
        {:error, :deployed_bytecode}

      # Reject a genuine mismatch: exactly one side embeds a compiler version, or both
      # embed versions that differ. When neither bytecode embeds a version (e.g. pre-0.5.9
      # contracts whose CBOR metadata carries only a bzzr0/ipfs hash and no `solc` field),
      # there is nothing to compare, so fall through instead of failing verification.
      is_nil(solc_local) != is_nil(solc_bc) or (not is_nil(solc_local) and solc_local != solc_bc) ->
        {:error, :compiler_version}

      !String.contains?(bc_creation_transaction_input_without_meta, local_bytecode_without_meta) ->
        {:error, :generated_bytecode}

      bc_replaced_local == "" && !has_constructor_with_params? ->
        {:ok, %{abi: abi}}

      bc_replaced_local != "" && has_constructor_with_params? && is_constructor_args_valid?.(bc_replaced_local) &&
          autodetect_constructor_arguments ->
        {:ok, %{abi: abi, constructor_arguments: bc_replaced_local}}

      has_constructor_with_params? && autodetect_constructor_arguments &&
          ((bc_replaced_local != "" && !is_constructor_args_valid?.(bc_replaced_local)) || bc_replaced_local == "") ->
        {:error, :autodetect_constructor_arguments_failed}

      has_constructor_with_params? &&
          (empty_constructor_arguments || !String.contains?(bc_creation_transaction_input, arguments_data)) ->
        {:error, :constructor_arguments}

      has_constructor_with_params? && is_constructor_args_valid?.(arguments_data) &&
          (bc_replaced_local == arguments_data ||
             check_users_constructor_args_validity(
               bc_creation_transaction_input,
               bytecode,
               bc_meta,
               local_meta,
               arguments_data
             )) ->
        {:ok, %{abi: abi, constructor_arguments: arguments_data}}

      try_library_verification(local_bytecode_without_meta, bc_creation_transaction_input_without_meta) ->
        {:ok, %{abi: abi}}

      true ->
        {:error, :unknown_error}
    end
  end

  defp check_users_constructor_args_validity(bc_bytecode, local_bytecode, bc_splitter, local_splitter, user_arguments) do
    clear_bc_bytecode = bc_bytecode |> replace_last_occurrence(user_arguments) |> replace_last_occurrence(bc_splitter)
    clear_local_bytecode = replace_last_occurrence(local_bytecode, local_splitter)
    clear_bc_bytecode == clear_local_bytecode
  end

  defp replace_last_occurrence(where, what) when is_binary(where) and is_binary(what) do
    where
    |> String.reverse()
    |> String.replace(String.reverse(what), "", global: false)
    |> String.reverse()
  end

  defp replace_last_occurrence(where, _), do: where

  defp parse_constructor_and_return_check_function(abi) do
    input_types = constructor_input_types(abi)

    fn assumed_arguments ->
      try do
        _ =
          assumed_arguments
          |> Base.decode16!(case: :mixed)
          |> TypeDecoder.decode_raw(input_types)

        assumed_arguments
      rescue
        _ ->
          false
      end
    end
  end

  defp constructor_input_types(abi) do
    constructor_abi = Enum.find(abi, fn el -> el["type"] == "constructor" && el["inputs"] != [] end)

    Enum.map(constructor_abi["inputs"], &FunctionSelector.parse_specification_type/1)
  end

  # Constructor arguments are always the last part of the init code, but they may be preceded by arbitrary data.
  #   * If all types are static, the size of the encoded arguments is known, so we take exactly that many last bytes.
  #   * Otherwise we take the longest suffix which can be decoded, provided that it's a canonical ABI encoding.
  #     Shorter suffixes are not considered, because they may be a valid encoding nested in the actual arguments.
  defp find_trailing_constructor_arguments(data, types) do
    head_size = abi_head_size(types)

    if Enum.any?(types, &FunctionSelector.dynamic?/1) do
      find_dynamic_constructor_arguments(data, types, head_size)
    else
      take_static_constructor_arguments(data, types, head_size)
    end
  end

  defp take_static_constructor_arguments(data, types, size) when byte_size(data) >= size do
    candidate = binary_part(data, byte_size(data), -size)

    if match?({:ok, _}, decode_abi(candidate, types)), do: candidate
  end

  defp take_static_constructor_arguments(_data, _types, _size), do: nil

  defp find_dynamic_constructor_arguments(data, types, head_size) do
    # Signed integers are handled as raw words, since `TypeEncoder` can't encode their minimal values
    raw_types = Enum.map(types, &signed_to_unsigned/1)

    # In the canonical encoding the first dynamic value goes right after the head, so its offset equals to the head size
    first_offset_position = types |> Enum.take_while(&(!FunctionSelector.dynamic?(&1))) |> abi_head_size()

    data
    |> stream_match_positions(<<head_size::size(@min_abi_size)-unit(8)>>)
    |> Enum.find_value(fn match_position ->
      start = match_position - first_offset_position

      with true <- start >= 0,
           candidate = binary_part(data, start, byte_size(data) - start),
           {:ok, values} <- decode_abi(candidate, raw_types) do
        {candidate, values}
      else
        _ -> nil
      end
    end)
    |> case do
      {candidate, values} ->
        if signed_values_fit?(values, types) and canonical_abi_encoding?(candidate, values, raw_types), do: candidate

      nil ->
        nil
    end
  end

  # Unlike `:binary.matches/2`, includes overlapping matches. They are possible if the head size is a multiple of 256.
  defp stream_match_positions(data, pattern) do
    Stream.unfold(0, fn start ->
      case :binary.match(data, pattern, scope: {start, byte_size(data) - start}) do
        {position, _length} -> {position, position + 1}
        :nomatch -> nil
      end
    end)
  end

  # `TypeEncoder` raises if a value doesn't fit into its type
  defp canonical_abi_encoding?(data, values, types) do
    TypeEncoder.encode_raw(values, types, :standard) == data
  rescue
    _ -> false
  end

  defp decode_abi(data, types) do
    {:ok, TypeDecoder.decode_raw(data, types)}
  rescue
    _ -> :error
  end

  defp signed_to_unsigned({:int, _size}), do: {:uint, 256}
  defp signed_to_unsigned({:tuple, types}), do: {:tuple, Enum.map(types, &signed_to_unsigned/1)}
  defp signed_to_unsigned({:array, type}), do: {:array, signed_to_unsigned(type)}
  defp signed_to_unsigned({:array, type, size}), do: {:array, signed_to_unsigned(type), size}
  defp signed_to_unsigned(type), do: type

  # Checks that signed integers decoded as raw words are in the range of their types, i.e. are properly sign-extended
  defp signed_values_fit?(values, types) when is_list(types) do
    values |> Enum.zip(types) |> Enum.all?(fn {value, type} -> signed_value_fits?(value, type) end)
  end

  defp signed_value_fits?(raw_value, {:int, size}) do
    <<value::signed-256>> = <<raw_value::256>>
    limit = Integer.pow(2, size - 1)
    value >= -limit and value < limit
  end

  defp signed_value_fits?(values, {:tuple, types}), do: values |> Tuple.to_list() |> signed_values_fit?(types)
  defp signed_value_fits?(values, {:array, type}), do: Enum.all?(values, &signed_value_fits?(&1, type))
  defp signed_value_fits?(values, {:array, type, _size}), do: Enum.all?(values, &signed_value_fits?(&1, type))
  defp signed_value_fits?(_value, _type), do: true

  # Number of bytes the types occupy in the head part of the ABI encoding
  defp abi_head_size(types) do
    types
    |> Enum.map(&if(FunctionSelector.dynamic?(&1), do: @min_abi_size, else: static_abi_size(&1)))
    |> Enum.sum()
  end

  defp static_abi_size({:tuple, types}), do: types |> Enum.map(&static_abi_size/1) |> Enum.sum()
  defp static_abi_size({:array, type, size}), do: size * static_abi_size(type)
  defp static_abi_size(_), do: @min_abi_size

  defp extract_meta_from_deployed_bytecode(code_unknown_case) do
    with true <- is_binary(code_unknown_case),
         code <- String.downcase(code_unknown_case),
         last_2_bytes <- code |> String.slice(-4..-1//1),
         {meta_length, ""} <- last_2_bytes |> Integer.parse(16),
         meta <- String.slice(code, (-(meta_length + 2) * 2)..-5//1) do
      {meta, last_2_bytes}
    else
      _ ->
        Logger.warning("Could not extract CBOR metadata from deployed bytecode")
        {"", ""}
    end
  end

  defp decode_meta(meta) do
    with {:ok, meta_raw_binary} <- Base.decode16(meta, case: :lower),
         {:ok, decoded_meta, _remain} <- CBOR.decode(meta_raw_binary) do
      decoded_meta
    else
      _ ->
        Logger.warning("Failed to decode CBOR metadata from bytecode, falling back to empty metadata")
        nil
    end
  end

  # 730000000000000000000000000000000000000000 - default library address that returned by the compiler
  defp try_library_verification(
         "730000000000000000000000000000000000000000" <> bytecode,
         <<_address::binary-size(42)>> <> bytecode
       ) do
    true
  end

  defp try_library_verification(_, _) do
    false
  end

  @doc """
  In order to discover the bytecode we need to remove the `swarm source` from
  the hash.

  For more information on the swarm hash, check out:
  https://solidity.readthedocs.io/en/v0.5.3/metadata.html#encoding-of-the-metadata-hash-in-the-bytecode
  """
  def extract_bytecode_and_metadata_hash("0x" <> bytecode, deployed_bytecode) do
    extract_bytecode_and_metadata_hash(bytecode, deployed_bytecode)
  end

  def extract_bytecode_and_metadata_hash(bytecode, deployed_bytecode) do
    {meta, meta_length} = extract_meta_from_deployed_bytecode(deployed_bytecode)

    solc = decode_meta(meta)["solc"]

    bytecode_without_meta =
      bytecode
      |> replace_last_occurrence(meta <> meta_length)

    %{
      "metadata_hash_with_length" => meta <> meta_length,
      "trimmed_bytecode" => bytecode_without_meta,
      "compiler_version" => solc
    }
  end

  def previous_evm_versions(current_evm_version) do
    index = Enum.find_index(CodeCompiler.evm_versions(:solidity), fn el -> el == current_evm_version end)

    cond do
      index == 0 ->
        []

      index == 1 ->
        [List.first(CodeCompiler.evm_versions(:solidity))]

      true ->
        [
          Enum.at(CodeCompiler.evm_versions(:solidity), index - 1),
          Enum.at(CodeCompiler.evm_versions(:solidity), index - 2)
        ]
    end
  end

  defp has_constructor_with_params?(abi) do
    Enum.any?(abi, fn el -> el["type"] == "constructor" && el["inputs"] != [] end)
  end

  @doc """
    Function tries to parse constructor args from smart contract creation input.
      1. using `extract_meta_from_deployed_bytecode/1` we derive CBOR metadata string
      2. using metadata we split creation_transaction_input and look for constructor arguments at the end of
         the part following the metadata. That part can't be taken as is, since the compiler may place data used
         only by the constructor (e.g. long string literals) between the metadata and the arguments
       2.1. if we found args matching constructor's abi, then return constructor args
       2.2 otherwise return nil
  """
  @spec parse_constructor_arguments_for_sourcify_contract(Hash.Address.t(), SmartContract.abi()) :: nil | binary
  def parse_constructor_arguments_for_sourcify_contract(address_hash, abi) do
    parse_constructor_arguments_for_sourcify_contract(address_hash, abi, Chain.smart_contract_bytecode(address_hash))
  end

  @doc """
    Clause for cases when we already can pass deployed bytecode to this function (in order to avoid excessive read DB accesses)
  """
  @spec parse_constructor_arguments_for_sourcify_contract(
          Hash.Address.t(),
          SmartContract.abi(),
          binary | Explorer.Chain.Data.t()
        ) :: nil | binary
  def parse_constructor_arguments_for_sourcify_contract(address_hash, abi, deployed_bytecode)
      when is_binary(deployed_bytecode) do
    creation_transaction_input =
      case Chain.smart_contract_creation_transaction_bytecode(address_hash) do
        %{init: init, created_contract_code: _created_contract_code} ->
          "0x" <> init_without_0x = init
          init_without_0x

        _ ->
          nil
      end

    with true <- has_constructor_with_params?(abi),
         false <- is_nil(creation_transaction_input) || deployed_bytecode == "0x",
         {meta, meta_length} when meta != "" <- extract_meta_from_deployed_bytecode(deployed_bytecode),
         # the arguments may contain the metadata as well, so only the first occurrence is considered
         [_bytecode, data_after_meta] <- String.split(creation_transaction_input, meta <> meta_length, parts: 2),
         {:ok, data_after_meta} <- Base.decode16(data_after_meta, case: :mixed),
         constructor_args when is_binary(constructor_args) <-
           find_trailing_constructor_arguments(data_after_meta, constructor_input_types(abi)) do
      Base.encode16(constructor_args, case: :lower)
    else
      _ ->
        nil
    end
  end

  def parse_constructor_arguments_for_sourcify_contract(address_hash, abi, deployed_bytecode) do
    parse_constructor_arguments_for_sourcify_contract(address_hash, abi, Data.to_string(deployed_bytecode))
  end
end
