# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.SmartContract.Schema do
  @moduledoc """
    Models smart-contract.
  """
  use Utils.CompileTimeEnvHelper, chain_type: [:explorer, :chain_type]

  alias Explorer.Chain.SmartContract.ExternalLibrary

  alias Explorer.Chain.{
    Address,
    Address.Reputation,
    Data,
    Hash,
    SmartContractAdditionalSource
  }

  case @chain_type do
    :zksync ->
      @chain_type_fields quote(
                           do: [
                             field(:optimization_runs, :string),
                             field(:zk_compiler_version, :string, null: true)
                           ]
                         )

    :arbitrum ->
      @chain_type_fields quote(
                           do: [
                             field(:package_name, :string),
                             field(:github_repository_metadata, :map),
                             field(:optimization_runs, :integer)
                           ]
                         )

    _ ->
      @chain_type_fields quote(do: [field(:optimization_runs, :integer)])
  end

  defmacro generate do
    quote do
      typed_schema "smart_contracts" do
        field(:name, :string, null: false)
        field(:compiler_version, :string, null: false)
        field(:optimization, :boolean, null: false)
        field(:contract_source_code, :string, null: false)
        field(:constructor_arguments, Data)
        field(:evm_version, :string)
        embeds_many(:external_libraries, ExternalLibrary, on_replace: :delete)
        field(:abi, {:array, :map})
        field(:verified_via_sourcify, :boolean)
        field(:verified_via_eth_bytecode_db, :boolean)
        field(:verified_via_verifier_alliance, :boolean)
        field(:partially_verified, :boolean)
        field(:file_path, :string)
        field(:is_changed_bytecode, :boolean, default: false)
        field(:bytecode_checked_at, :utc_datetime_usec, default: DateTime.add(DateTime.utc_now(), -86400, :second))
        field(:contract_code_md5, :string, null: false)
        field(:compiler_settings, :map)
        field(:autodetect_constructor_args, :boolean, virtual: true)
        field(:metadata_from_verified_bytecode_twin, :boolean, virtual: true)
        field(:verified_bytecode_twin_address_hash, Hash.Address, virtual: true)
        field(:license_type, Ecto.Enum, values: @license_enum, default: :none)
        field(:certified, :boolean)
        field(:is_blueprint, :boolean)
        field(:language, Ecto.Enum, values: @languages_enum, default: :solidity)

        belongs_to(
          :address,
          Address,
          foreign_key: :address_hash,
          references: :hash,
          type: Hash.Address,
          null: false
        )

        has_many(:smart_contract_additional_sources, SmartContractAdditionalSource,
          references: :address_hash,
          foreign_key: :address_hash
        )

        has_one(:reputation, Reputation, foreign_key: :address_hash, references: :address_hash)

        timestamps()

        unquote_splicing(@chain_type_fields)
      end
    end
  end
end

defmodule Explorer.Chain.SmartContract do
  @moduledoc """
  The representation of a verified Smart Contract.

  "A contract in the sense of Solidity is a collection of code (its functions)
  and data (its state) that resides at a specific address on the Ethereum
  blockchain."
  http://solidity.readthedocs.io/en/v0.4.24/introduction-to-smart-contracts.html
  """

  require Logger
  require Explorer.Chain.SmartContract.Schema

  use Explorer.Schema
  use Utils.CompileTimeEnvHelper, chain_type: [:explorer, :chain_type]

  alias ABI.FunctionSelector
  alias Ecto.{Changeset, Multi}
  alias Explorer.{Chain, Repo, SortingHelper}

  alias Explorer.Chain.{
    Address,
    ContractMethod,
    Data,
    DecodingHelper,
    Hash,
    InternalTransaction,
    SmartContract,
    SmartContractAdditionalSource,
    Transaction
  }

  alias Explorer.Chain.Address.Name, as: AddressName
  alias Explorer.Chain.SmartContract.{Proxy, VerificationStatus, VerifiedContractAddressesQuery}
  alias Explorer.Chain.SmartContract.Proxy.Models.Implementation
  alias Explorer.Helper, as: ExplorerHelper
  alias Explorer.SmartContract.Helper
  alias Explorer.SmartContract.Solidity.Publisher, as: SolidityPublisher
  alias Explorer.SmartContract.Solidity.Verifier
  alias Explorer.SmartContract.VerificationLimits

  @typep api? :: {:api?, true | false}

  @burn_address_hash_string "0x0000000000000000000000000000000000000000"
  @dead_address_hash_string "0x000000000000000000000000000000000000dEaD"

  @required_attrs ~w(optimization address_hash contract_code_md5 language compiler_version)a

  @optional_common_attrs ~w(name contract_source_code evm_version optimization_runs constructor_arguments verified_via_sourcify verified_via_eth_bytecode_db verified_via_verifier_alliance partially_verified file_path is_changed_bytecode bytecode_checked_at autodetect_constructor_args license_type certified is_blueprint)a

  @optional_changeset_attrs ~w(abi compiler_settings)a
  @optional_invalid_contract_changeset_attrs ~w(autodetect_constructor_args)a

  @chain_type_optional_attrs (case @chain_type do
                                :zksync ->
                                  ~w(zk_compiler_version)a

                                :arbitrum ->
                                  ~w(package_name github_repository_metadata)a

                                _ ->
                                  ~w()a
                              end)

  # The attributes which can be entered in the verification forms
  @form_attrs ~w(name contract_source_code compiler_version evm_version optimization optimization_runs constructor_arguments autodetect_constructor_args language)a

  @chain_type_attrs_for_validation ~w(contract_source_code name)a

  @create_zksync_abi [
    %{
      "inputs" => [
        %{"internalType" => "bytes32", "name" => "_salt", "type" => "bytes32"},
        %{"internalType" => "bytes32", "name" => "_bytecodeHash", "type" => "bytes32"},
        %{"internalType" => "bytes", "name" => "_input", "type" => "bytes"}
      ],
      "name" => "create2",
      "outputs" => [%{"internalType" => "address", "name" => "", "type" => "address"}],
      "stateMutability" => "payable",
      "type" => "function"
    },
    %{
      "inputs" => [
        %{"internalType" => "bytes32", "name" => "_salt", "type" => "bytes32"},
        %{"internalType" => "bytes32", "name" => "_bytecodeHash", "type" => "bytes32"},
        %{"internalType" => "bytes", "name" => "_input", "type" => "bytes"}
      ],
      "name" => "create",
      "outputs" => [%{"internalType" => "address", "name" => "", "type" => "address"}],
      "stateMutability" => "payable",
      "type" => "function"
    }
  ]

  @default_languages [
    solidity: 1,
    vyper: 2,
    yul: 3,
    geas: 5
  ]

  @chain_type_languages (case @chain_type do
                           :arbitrum ->
                             [stylus_rust: 4]

                           _ ->
                             []
                         end)

  @languages_enum @default_languages ++ @chain_type_languages
  @language_atoms @languages_enum
                  |> Enum.map(&elem(&1, 0))
  @language_strings @language_atoms
                    |> Enum.map(&to_string(&1))
  @language_string_to_atom @language_atoms
                           |> Map.new(&{to_string(&1), &1})

  @type base_language :: :solidity | :vyper | :yul | :geas

  case @chain_type do
    :arbitrum ->
      @type language :: base_language() | :stylus_rust

    _ ->
      @type language :: base_language()
  end

  @doc """
  Returns list of languages (as strings) supported by the database schema.
  """
  @spec language_strings() :: [String.t()]
  def language_strings do
    @language_strings
  end

  @doc """
  Returns list of languages as map(string to atom) supported by the database schema.
  """
  @spec language_string_to_atom() :: %{String.t() => atom()}
  def language_string_to_atom do
    @language_string_to_atom
  end

  @doc """
  Returns burn address hash
  """
  @spec burn_address_hash_string() :: EthereumJSONRPC.address()
  def burn_address_hash_string do
    @burn_address_hash_string
  end

  @doc """
  Returns dead address hash
  """
  @spec dead_address_hash_string() :: EthereumJSONRPC.address()
  def dead_address_hash_string do
    @dead_address_hash_string
  end

  @doc """
  Returns the hashes of the addresses whose token balances count as burned
  supply: the zero address and the dead address.
  """
  @spec burn_address_hash_strings() :: [EthereumJSONRPC.address()]
  def burn_address_hash_strings do
    [@burn_address_hash_string, @dead_address_hash_string]
  end

  @doc """
  Same as `burn_address_hash_strings/0`, cast to `t:Explorer.Chain.Hash.Address.t/0`.
  """
  @spec burn_address_hashes() :: [Hash.Address.t()]
  def burn_address_hashes do
    Enum.map(burn_address_hash_strings(), fn hash_string ->
      {:ok, hash} = Hash.Address.cast(hash_string)
      hash
    end)
  end

  @large_fields [:abi, :contract_source_code, :compiler_settings, :external_libraries]

  @doc """
  Returns a preload spec for the `:smart_contract` association that skips the fields whose
  size depends on the submitted source code: `abi`, `contract_source_code`,
  `compiler_settings` and `external_libraries`.

  A verified source can take up megabytes, so preloads that only need the contract info
  (name, verification flags) should use this spec. The skipped fields keep the default
  values of the struct (`abi` is `nil`, not `%NotLoaded{}`), so it must not be used where
  they are rendered, or on preload paths feeding transaction input decoding.
  """
  @spec association_without_large_fields() :: {:smart_contract, Ecto.Query.t()}
  def association_without_large_fields do
    {:smart_contract,
     from(smart_contract in __MODULE__, select: struct(smart_contract, ^(__schema__(:fields) -- @large_fields)))}
  end

  @typedoc """
  The name of a parameter to a function or event.
  """
  @type parameter_name :: String.t()

  @typedoc """
  Canonical Input or output [type](https://solidity.readthedocs.io/en/develop/abi-spec.html#types).

  * `"address"` - equivalent to `uint160`, except for the assumed interpretation and language typing. For computing the
    function selector, `address` is used.
  * `"bool"` - equivalent to uint8 restricted to the values 0 and 1. For computing the function selector, bool is used.
  * `bytes`: dynamic sized byte sequence
  * `"bytes<M>"` - binary type of `M` bytes, `0 < M <= 32`.
  * `"fixed"` - synonym for `"fixed128x18".  For computing the function selection, `"fixed128x8"` has to be used.
  * `"fixed<M>x<N>"` - signed fixed-point decimal number of `M` bits, `8 <= M <= 256`, `M % 8 ==0`, and `0 < N <= 80`,
    which denotes the value `v` as `v / (10 ** N)`.
  * `"function" - an address (`20` bytes) followed by a function selector (`4` bytes). Encoded identical to `bytes24`.
  * `"int"` - synonym for `"int256"`. For computing the function selector `"int256"` has to be used.
  * `"int<M>"` - two’s complement signed integer type of `M` bits, `0 < M <= 256`, `M % 8 == 0`.
  * `"string"` - dynamic sized unicode string assumed to be UTF-8 encoded.
  * `"tuple"` - a tuple.
  * `"(<T1>,<T2>,...,<Tn>)"` - tuple consisting of the `t:type/0`s `<T1>`, …, `Tn`, `n >= 0`.
  * `"<type>[]"` - a variable-length array of elements of the given `type`.
  * `"<type>[M]"` - a fixed-length array of `M` elements, `M >= 0`, of the given `t:type/0`.
  * `"ufixed"` - synonym for `"ufixed128x18".  For computing the function selection, `"ufixed128x8"` has to be used.
  * `"ufixed<M>x<N>"` - unsigned variant of `"fixed<M>x<N>"`
  * `"uint"` - synonym for `"uint256"`. For computing the function selector `"uint256"` has to be used.
  * `"uint<M>"` - unsigned integer type of `M` bits, `0 < M <= 256`, `M % 8 == 0.` e.g. `uint32`, `uint8`, `uint256`.
  """
  @type type :: String.t()

  @typedoc """
  Name of component.
  """
  @type component_name :: String.t()

  @typedoc """
  A component of a [tuple](https://solidity.readthedocs.io/en/develop/abi-spec.html#handling-tuple-types).

  * `"name"` - name of the component.
  * `"type"` - `t:type/0`.
  """
  @type component :: %{String.t() => component_name() | type()}

  @typedoc """
  The components of a [tuple](https://solidity.readthedocs.io/en/develop/abi-spec.html#handling-tuple-types).
  """
  @type components :: [component()]

  @typedoc """
  * `"event"`
  """
  @type event_type :: String.t()

  @typedoc """
  Name of an event in an `t:abi/0`.
  """
  @type event_name :: String.t()

  @typedoc """
  * `true` - if field is part of the `t:Explorer.Chain.Log.t/0` `topics`.
  * `false` - if field is part of the `t:Explorer.Chain.Log.t/0` `data`.
  """
  @type indexed :: boolean()

  @typedoc """
  * `"name"` - `t:parameter_name/0`.
  * `"type"` - `t:type/0`.
  * `"components" `- `t:components/0` used when `"type"` is a tuple type.
  * `"indexed"` - `t:indexed/0`.
  """
  @type event_input :: %{String.t() => parameter_name() | type() | components() | indexed()}

  @typedoc """
  * `true` - event was declared as `anonymous`.
  * `false` - otherwise.
  """
  @type anonymous :: boolean()

  @typedoc """
  * `"type" - `t:event_type/0`
  * `"name"` - `t:event_name/0`
  * `"inputs"` - `t:list/0` of `t:event_input/0`.
  * `"anonymous"` - t:anonymous/0`
  """
  @type event_description :: %{String.t() => term()}

  @typedoc """
  * `"function"`
  * `"constructor"`
  * `"fallback"` - the default, unnamed function
  """
  @type function_type :: String.t()

  @typedoc """
  Name of a function in an `t:abi/0`.
  """
  @type function_name :: String.t()

  @typedoc """
  * `"name"` - t:parameter_name/0`.
  * `"type"` - `t:type/0`.
  * `"components"` - `t:components/0` used when `"type"` is a tuple type.
  """
  @type function_input :: %{String.t() => parameter_name() | type() | components()}

  @typedoc """
  * `"type" - `t:type/0`
  """
  @type function_output :: %{String.t() => type()}

  @typedoc """
  * `"pure"` - [specified to not read blockchain state](https://solidity.readthedocs.io/en/develop/contracts.html#pure-functions).
  * `"view"` - [specified to not modify the blockchain state](https://solidity.readthedocs.io/en/develop/contracts.html#view-functions).
  * `"nonpayable"` - function does not accept Ether.
    **NOTE**: Sending non-zero Ether to non-payable function will revert the transaction.
  * `"payable"` - function accepts Ether.
  """
  @type state_mutability :: String.t()

  @typedoc """
  **Deprecated:** Use `t:function_description/0` `"stateMutability"`:

  * `true` - `"payable"`
  * `false` - `"pure"`, `"view"`, or `"nonpayable"`.
  """
  @type payable :: boolean()

  @typedoc """
  **Deprecated:** Use `t:function_description/0` `"stateMutability"`:

  * `true` - `"pure"` or `"view"`.
  * `false` - `"nonpayable"` or `"payable"`.
  """
  @type constant :: boolean()

  @typedoc """
  The [function description](https://solidity.readthedocs.io/en/develop/abi-spec.html#json) for a function in the
  `t:abi.t/0`.

  * `"type"` - `t:function_type/0`
  * `"name" - `t:function_name/0`
  * `"inputs` - `t:list/0` of `t:function_input/0`.
  * `"outputs" - `t:list/0` of `t:output/0`.
  * `"stateMutability"` - `t:state_mutability/0`
  * `"payable"` - `t:payable/0`.
    **WARNING:** Deprecated and will be removed in the future. Use `"stateMutability"` instead.
  * `"constant"` - `t:constant/0`.
    **WARNING:** Deprecated and will be removed in the future. Use `"stateMutability"` instead.
  """
  @type function_description :: %{
          String.t() =>
            function_type()
            | function_name()
            | [function_input()]
            | [function_output()]
            | state_mutability()
            | payable()
            | constant()
        }

  @typedoc """
  The [JSON ABI specification](https://solidity.readthedocs.io/en/develop/abi-spec.html#json) for a contract.
  """
  @type abi :: [event_description | function_description]

  @doc """
    1. No License (None)
    2. The Unlicense (Unlicense)
    3. MIT License (MIT)
    4. GNU General Public License v2.0 (GNU GPLv2)
    5. GNU General Public License v3.0 (GNU GPLv3)
    6. GNU Lesser General Public License v2.1 (GNU LGPLv2.1)
    7. GNU Lesser General Public License v3.0 (GNU LGPLv3)
    8. BSD 2-clause "Simplified" license (BSD-2-Clause)
    9. BSD 3-clause "New" Or "Revised" license* (BSD-3-Clause)
    10. Mozilla Public License 2.0 (MPL-2.0)
    11. Open Software License 3.0 (OSL-3.0)
    12. Apache 2.0 (Apache-2.0)
    13. GNU Affero General Public License (GNU AGPLv3)
    14. Business Source License (BSL 1.1)
  """
  @license_enum [
    none: 1,
    unlicense: 2,
    mit: 3,
    gnu_gpl_v2: 4,
    gnu_gpl_v3: 5,
    gnu_lgpl_v2_1: 6,
    gnu_lgpl_v3: 7,
    bsd_2_clause: 8,
    bsd_3_clause: 9,
    mpl_2_0: 10,
    osl_3_0: 11,
    apache_2_0: 12,
    gnu_agpl_v3: 13,
    bsl_1_1: 14
  ]

  @typedoc """
  * `name` - the human-readable name of the smart contract.
  * `compiler_version` - the version of the Solidity compiler used to compile `contract_source_code` with `optimization`
    into `address` `t:Explorer.Chain.Address.t/0` `contract_code`.
    #{case @chain_type do
    :zksync -> """
       * `zk_compiler_version` - the version of ZkSolc or ZkVyper compilers.
      """
    :arbitrum -> """
       * `package_name` - package name of stylus contract.
       * `github_repository_metadata` - map with repository details.
      """
    _ -> ""
  end}
  * `optimization` - whether optimizations were turned on when compiling `contract_source_code` into `address`
    `t:Explorer.Chain.Address.t/0` `contract_code`.
  * `contract_source_code` - the Solidity source code that was compiled by `compiler_version` with `optimization` to
    produce `address` `t:Explorer.Chain.Address.t/0` `contract_code`.
  * `abi` - The [JSON ABI specification](https://solidity.readthedocs.io/en/develop/abi-spec.html#json) for this
    contract.
  * `verified_via_sourcify` - whether contract verified through Sourcify utility or not.
  * `verified_via_eth_bytecode_db` - whether contract automatically verified via eth-bytecode-db or not.
  * `verified_via_verifier_alliance` - whether contract automatically verified via Verifier Alliance or not.
  * `partially_verified` - whether contract verified using partial matched source code or not.
  * `file_path` - show the filename or path to the file of the contract source file
  * `is_changed_bytecode` - boolean flag, determines if contract's bytecode was modified
  * `bytecode_checked_at` - timestamp of the last check of contract's bytecode matching (DB and BlockChain)
  * `contract_code_md5` - md5(`t:Explorer.Chain.Address.t/0` `contract_code`)
  * `compiler_settings` - raw compilation parameters
  * `autodetect_constructor_args` - field was added for storing user's choice
  * `certified` - boolean flag, which can be set for set of smart-contracts via runtime env variable to prioritize those smart-contracts in the search.
  * `is_blueprint` - boolean flag, determines if contract is ERC-5202 compatible blueprint contract or not.
  * `language` - Specifies the programming language of this smart contract.
  """
  Explorer.Chain.SmartContract.Schema.generate()

  def changeset(%__MODULE__{} = smart_contract, attrs) do
    attrs_to_cast =
      @required_attrs ++
        @optional_common_attrs ++
        @optional_changeset_attrs ++
        @chain_type_optional_attrs

    required_for_validation =
      @required_attrs ++
        @chain_type_attrs_for_validation

    smart_contract
    |> cast(attrs, attrs_to_cast)
    |> validate_required(required_for_validation)
    |> unique_constraint(:address_hash)
    |> prepare_changes(&upsert_contract_methods/1)
  end

  def invalid_contract_changeset(
        %__MODULE__{} = smart_contract,
        attrs,
        error,
        error_message,
        verification_with_files? \\ false
      ) do
    attrs_to_cast =
      @required_attrs ++
        @optional_common_attrs ++
        @optional_invalid_contract_changeset_attrs ++
        @chain_type_optional_attrs

    validated =
      smart_contract
      |> cast(attrs, attrs_to_cast)
      |> (&if(verification_with_files?,
            do: &1,
            else: validate_required(&1, @required_attrs)
          )).()

    field_to_put_message = if verification_with_files?, do: :files, else: select_error_field(error)

    if error_message do
      add_error(validated, field_to_put_message, error_message(error, error_message))
    else
      add_error(validated, field_to_put_message, error_message(error))
    end
  end

  def add_submitted_comment(code, inserted_at) when is_binary(code) do
    code
    |> String.split("\n")
    |> add_submitted_comment(inserted_at)
    |> Enum.join("\n")
  end

  def add_submitted_comment(contract_lines, inserted_at) when is_list(contract_lines) do
    etherscan_index =
      Enum.find_index(contract_lines, fn line ->
        String.contains?(line, "Submitted for verification at Etherscan.io")
      end)

    blockscout_index =
      Enum.find_index(contract_lines, fn line ->
        String.contains?(line, "Submitted for verification at blockscout.com")
      end)

    cond do
      etherscan_index && blockscout_index ->
        List.replace_at(contract_lines, etherscan_index, "*")

      etherscan_index && !blockscout_index ->
        List.replace_at(
          contract_lines,
          etherscan_index,
          "* Submitted for verification at blockscout.com on #{inserted_at}"
        )

      !etherscan_index && !blockscout_index ->
        header = ["/**", "* Submitted for verification at blockscout.com on #{inserted_at}", "*/"]

        header ++ contract_lines

      true ->
        contract_lines
    end
  end

  def merge_twin_contract_with_changeset(%__MODULE__{} = twin_contract, %Changeset{} = changeset) do
    %__MODULE__{}
    |> changeset(Map.from_struct(twin_contract))
    |> Changeset.put_change(:autodetect_constructor_args, true)
    |> Changeset.force_change(:address_hash, Changeset.get_field(changeset, :address_hash))
  end

  def merge_twin_contract_with_changeset(nil, %Changeset{} = changeset) do
    optimization_runs =
      if Application.get_env(:explorer, :chain_type) == :zksync,
        do: "0",
        else: "200"

    changeset
    |> Changeset.put_change(:name, "")
    |> Changeset.put_change(:optimization_runs, optimization_runs)
    |> Changeset.put_change(:optimization, true)
    |> Changeset.put_change(:evm_version, "default")
    |> Changeset.put_change(:compiler_version, "latest")
    |> Changeset.put_change(:contract_source_code, "")
    |> Changeset.put_change(:autodetect_constructor_args, true)
    |> (&if(Application.get_env(:explorer, :chain_type) == :zksync,
          do: Changeset.put_change(&1, :zk_compiler_version, "latest"),
          else: &1
        )).()
  end

  def merge_twin_vyper_contract_with_changeset(
        %__MODULE__{language: :vyper} = twin_contract,
        %Changeset{} = changeset
      ) do
    %__MODULE__{}
    |> changeset(Map.from_struct(twin_contract))
    |> Changeset.force_change(:address_hash, Changeset.get_field(changeset, :address_hash))
  end

  def merge_twin_vyper_contract_with_changeset(%__MODULE__{}, %Changeset{} = changeset) do
    merge_twin_vyper_contract_with_changeset(nil, changeset)
  end

  def merge_twin_vyper_contract_with_changeset(nil, %Changeset{} = changeset) do
    changeset
    |> Changeset.put_change(:name, "Vyper_contract")
    |> Changeset.put_change(:compiler_version, "latest")
    |> Changeset.put_change(:contract_source_code, "")
    |> (&if(Application.get_env(:explorer, :chain_type) == :zksync,
          do: Changeset.put_change(&1, :zk_compiler_version, "latest"),
          else: &1
        )).()
  end

  def license_types_enum, do: @license_enum

  @doc """
  Returns smart-contract changeset with checksummed address hash
  """
  @spec address_to_checksum_address(Changeset.t()) :: Changeset.t()
  def address_to_checksum_address(changeset) do
    checksum_address =
      changeset
      |> Changeset.get_field(:address_hash)
      |> to_address_hash()
      |> Address.checksum()

    Changeset.force_change(changeset, :address_hash, checksum_address)
  end

  @doc """
  Returns SmartContract by the given smart-contract address hash, if it is partially verified
  """
  @spec select_partially_verified_by_address_hash(binary() | Hash.t(), keyword) :: boolean() | nil
  def select_partially_verified_by_address_hash(address_hash_string, options \\ []) do
    query =
      from(
        smart_contract in __MODULE__,
        where: smart_contract.address_hash == ^address_hash_string,
        select: smart_contract.partially_verified
      )

    Chain.select_repo(options).one(query)
  end

  @doc """
    Extracts creation bytecode (`init`) and transaction (`tx`) or
      internal transaction (`internal_transaction`) where the contract was created.
  """
  @spec creation_transaction_with_bytecode(binary() | Hash.t()) ::
          %{init: binary(), transaction: Transaction.t()}
          | %{init: binary(), internal_transaction: InternalTransaction.t()}
          | nil
  def creation_transaction_with_bytecode(address_hash) do
    creation_transaction_query =
      from(
        transaction in Transaction,
        where: transaction.created_contract_address_hash == ^address_hash,
        where: transaction.status == ^1,
        order_by: [desc: transaction.block_number],
        limit: ^1
      )

    transaction =
      creation_transaction_query
      |> Repo.one()

    if transaction do
      with %{input: input} <- transaction do
        %{init: Data.to_string(input), transaction: transaction}
      end
    else
      creation_int_transaction_query = Address.creation_internal_transaction_query(address_hash)

      internal_transaction =
        creation_int_transaction_query
        |> Repo.one()
        |> InternalTransaction.preload_transaction()
        |> InternalTransaction.preload_addresses()

      case internal_transaction do
        %{init: init} ->
          init_str = Data.to_string(init)
          %{init: init_str, internal_transaction: internal_transaction}

        _ ->
          nil
      end
    end
  end

  @doc """
  Composes address object for unverified smart-contract
  """
  @spec compose_address_for_unverified_smart_contract(Address.t(), [
          Chain.necessity_by_association_option() | Chain.api?()
        ]) :: Address.t() | SmartContract.t() | nil
  def compose_address_for_unverified_smart_contract(%{smart_contract: smart_contract} = address_result, options)
      when is_nil(smart_contract) do
    address_verified_bytecode_twin_contract =
      get_address_verified_bytecode_twin_contract(address_result, options)

    if address_verified_bytecode_twin_contract do
      add_bytecode_twin_info_to_address_result(
        address_result,
        address_verified_bytecode_twin_contract
      )
    else
      address_result
    end
  end

  def compose_address_for_unverified_smart_contract(address_result, _hash, _options), do: address_result

  def single_implementation_smart_contract_from_proxy(proxy_hash, options) do
    implementation = Implementation.get_implementation(proxy_hash, options)

    if implementation && Enum.count(implementation.address_hashes) == 1 do
      implementation.address_hashes
      |> Enum.at(0)
      |> Proxy.implementation_to_smart_contract(options)
    else
      nil
    end
  end

  @doc """
  Finds metadata for verification of a contract from verified twins: contracts
  with the same bytecode which were verified previously, returns a single
  t:SmartContract.t/0
  """
  alias Explorer.Chain.SmartContract

  @spec get_address_verified_bytecode_twin_contract(Address.t() | Hash.t() | String.t(), [
          Chain.necessity_by_association_option() | Chain.api?()
        ]) :: SmartContract.t() | nil
  def get_address_verified_bytecode_twin_contract(hash, options \\ [])

  def get_address_verified_bytecode_twin_contract(%Address{} = address, options) do
    address.smart_contract || get_address_verified_bytecode_twin_contract(address.hash, options)
  end

  def get_address_verified_bytecode_twin_contract(hash, options) when is_binary(hash) do
    case Chain.string_to_address_hash(hash) do
      {:ok, address_hash} -> get_address_verified_bytecode_twin_contract(address_hash, options)
      _ -> nil
    end
  end

  def get_address_verified_bytecode_twin_contract(%Hash{} = address_hash, options) do
    with target_address <- Chain.select_repo(options).get(Address, address_hash),
         false <- is_nil(target_address),
         true <- Address.smart_contract_with_nonempty_code?(target_address) do
      target_address
      |> get_verified_bytecode_twin_contract(options)
      |> check_and_update_constructor_args()
    else
      _ ->
        nil
    end
  end

  @doc """
    Returns a verified smart contract that shares identical bytecode with the
    given address.

    This function searches the database for previously verified contracts that
    have the same bytecode as the target address. Candidates are located by
    `contract_code_md5`, which serves only as an index key: since MD5 collisions
    are cheap to produce, a candidate is accepted only if its bytecode is
    byte-for-byte equal to the target's. These "bytecode twins" allow users to view verified source code for
    contracts that haven't been explicitly verified themselves.

    ## Parameters
      - address: The target address struct to find a bytecode twin for
      - options: Options to pass to the database query
        - :api? - Boolean indicating if the call is from an API endpoint

    ## Returns
      - A `SmartContract` struct of the bytecode twin if found
      - `nil` if:
        - No verified contract with matching bytecode exists
        - The only matching contracts belong to the target address itself
  """
  @spec get_verified_bytecode_twin_contract(Address.t(), [Chain.necessity_by_association_option() | Chain.api?()]) ::
          SmartContract.t() | nil
  def get_verified_bytecode_twin_contract(%Address{} = target_address, options \\ []) do
    necessity_by_association = %{
      :smart_contract_additional_sources => :optional
    }

    target_address_hash = target_address.hash

    contract_code_md5 =
      target_address.contract_code.bytes
      |> Helper.md5()

    verified_bytecode_twin_contract_query =
      from(
        smart_contract in __MODULE__,
        inner_join: twin_address in assoc(smart_contract, :address),
        where: smart_contract.contract_code_md5 == ^contract_code_md5,
        where: smart_contract.address_hash != ^target_address_hash,
        where: twin_address.contract_code == ^target_address.contract_code,
        select: smart_contract,
        limit: 1
      )

    verified_bytecode_twin_contract_query
    |> Chain.join_associations(necessity_by_association)
    |> Chain.select_repo(options).one(timeout: 10_000)
  end

  @doc """
  Returns address or smart_contract object with parsed constructor_arguments
  """
  @spec check_and_update_constructor_args(__MODULE__.t() | Address.t()) :: __MODULE__.t() | Address.t()
  def check_and_update_constructor_args(
        %__MODULE__{address_hash: address_hash, constructor_arguments: nil, verified_via_sourcify: true} =
          smart_contract
      ) do
    if args = Verifier.parse_constructor_arguments_for_sourcify_contract(address_hash, smart_contract.abi) do
      args = SolidityPublisher.clear_constructor_arguments(args)
      smart_contract |> __MODULE__.changeset(%{constructor_arguments: args}) |> Repo.update()
      %__MODULE__{smart_contract | constructor_arguments: args}
    else
      smart_contract
    end
  end

  def check_and_update_constructor_args(
        %Address{
          hash: address_hash,
          contract_code: deployed_bytecode,
          smart_contract: %__MODULE__{constructor_arguments: nil, verified_via_sourcify: true} = smart_contract
        } = address
      ) do
    if args =
         Verifier.parse_constructor_arguments_for_sourcify_contract(address_hash, smart_contract.abi, deployed_bytecode) do
      args = SolidityPublisher.clear_constructor_arguments(args)
      smart_contract |> __MODULE__.changeset(%{constructor_arguments: args}) |> Repo.update()
      %Address{address | smart_contract: %__MODULE__{smart_contract | constructor_arguments: args}}
    else
      address
    end
  end

  def check_and_update_constructor_args(other), do: other

  # Adds verified metadata from bytecode twin smart-contract to the given smart-contract
  @spec add_bytecode_twin_info_to_address_result(map(), SmartContract.t()) :: map()
  defp add_bytecode_twin_info_to_address_result(address_result, address_verified_bytecode_twin_contract)
       when not is_nil(address_verified_bytecode_twin_contract) do
    address_verified_bytecode_twin_contract_updated =
      put_from_verified_bytecode_twin(address_verified_bytecode_twin_contract, address_result.hash)

    address_result
    |> Map.put(:smart_contract, address_verified_bytecode_twin_contract_updated)
  end

  @doc """
    Creates or updates a smart contract record based on its verification status.

    This function first checks if a smart contract associated with the provided address hash
    is already verified. If verified, it updates the existing smart contract record with the
    new attributes provided, such as external libraries and secondary sources. During the update,
    the contract methods are also updated: existing methods are preserved, and any new methods
    from the provided ABI are added to ensure the contract's integrity and completeness.

    If the smart contract is not verified, it creates a new record in the database with the
    provided attributes, setting it up for verification. In this case, all contract methods
    from the ABI are freshly inserted as part of the new smart contract creation.

    If the contract is inserted concurrently by another verification, the insert fails on
    the unique address constraint and the contract is updated instead.

    A full match inserted concurrently is kept if the provided attributes are a full match too.

    When the contract ends up verified with a full match, pending verification statuses of
    the address are marked as passed.

    ## Parameters
    - `address_hash`: The hash of the address for the smart contract.
    - `attrs`: A map containing attributes such as external libraries and secondary sources.

    ## Returns
    - `{:ok, Explorer.Chain.SmartContract.t()}`: Successfully created or updated smart
      contract.
    - `{:error, data}`: on failure, returning `Ecto.Changeset.t()` or, if any issues
      happen during setting the address as verified, an error message.
  """
  @spec create_or_update_smart_contract(
          binary() | Explorer.Chain.Hash.t(),
          %{
            :external_libraries => list(),
            :secondary_sources => list(),
            optional(any()) => any()
          },
          boolean()
        ) :: {:error, Ecto.Changeset.t() | String.t()} | {:ok, Explorer.Chain.SmartContract.t()}
  def create_or_update_smart_contract(address_hash, attrs, verification_with_files?) do
    case VerificationLimits.check_contract(attrs) do
      :ok ->
        do_create_or_update_smart_contract(address_hash, attrs, verification_with_files?)

      {:error, reason} ->
        {:error, limit_exceeded_changeset(address_hash, attrs, reason, verification_with_files?)}
    end
  end

  defp do_create_or_update_smart_contract(address_hash, attrs, verification_with_files?) do
    # The lookup goes to the primary database: a lagging replica could report an
    # already verified contract as missing.
    result =
      case address_hash_to_smart_contract(address_hash) do
        nil ->
          create_smart_contract_or_update_on_conflict(address_hash, attrs, verification_with_files?)

        smart_contract ->
          update_existing_smart_contract(smart_contract, address_hash, attrs, verification_with_files?)
      end

    with {:ok, %__MODULE__{partially_verified: partially_verified}} when partially_verified != true <- result do
      # The contract is now verified with a full match through some path, so it can't be
      # re-verified. Reconcile any verification-status rows for this address that are
      # pending (e.g. verification completed via a path which does not write the status
      # table). A partial match doesn't resolve other attempts: they may still get a full
      # match or fail. See Explorer.Chain.SmartContract.VerificationStatus.
      VerificationStatus.set_pending_statuses_to_passed(address_hash)
    end

    result
  end

  @doc """
  Builds the changeset reporting that a verification request exceeds the limits.

  The submitted values are kept, so the verification form rendered with the changeset is
  not cleared. The only exception is a too large source code, which is not sent back.

  ## Parameters
  - `address_hash`: The hash of the address of the smart contract.
  - `attrs`: The attributes of the contract or the parameters of the verification form.
  - `reason`: The exceeded limit.
  - `verification_with_files?`: Whether the source code was submitted as files.

  ## Returns
  - The changeset with the error.
  """
  @spec limit_exceeded_changeset(Hash.t() | binary() | nil, map(), VerificationLimits.reason(), boolean()) ::
          Changeset.t()
  def limit_exceeded_changeset(address_hash, attrs, reason, verification_with_files?) do
    field = if verification_with_files?, do: :files, else: :contract_source_code

    # `cast/3` keeps all the given attributes in the changeset, and the form reads them
    kept_attrs =
      if reason == :source_too_large,
        do: Map.drop(attrs, [:contract_source_code, "contract_source_code"]),
        else: attrs

    changeset =
      %__MODULE__{address_hash: address_hash}
      |> cast(kept_attrs, @form_attrs ++ @chain_type_optional_attrs)
      |> Changeset.add_error(field, VerificationLimits.error_message(reason))

    %{changeset | action: :insert}
  end

  # Creates the smart contract, falling back to the update path when a concurrent
  # verification of the same address has inserted the row between the caller's
  # lookup and this insert (the lookup is not covered by the insert transaction).
  @spec create_smart_contract_or_update_on_conflict(binary() | Hash.t(), map(), boolean()) ::
          {:ok, __MODULE__.t()} | {:error, Ecto.Changeset.t() | String.t()}
  defp create_smart_contract_or_update_on_conflict(address_hash, attrs, verification_with_files?) do
    with {:error, %Changeset{} = changeset} = error <-
           create_smart_contract(attrs, attrs.external_libraries, attrs.secondary_sources),
         true <- address_hash_taken?(changeset) || error,
         %__MODULE__{} = smart_contract <- address_hash_to_smart_contract(address_hash) || error do
      if smart_contract.partially_verified || attrs.partially_verified do
        Logger.info(fn ->
          [
            "Smart contract for ",
            to_string(address_hash),
            " was created concurrently, updating it instead"
          ]
        end)

        update_existing_smart_contract(smart_contract, address_hash, attrs, verification_with_files?)
      else
        # The concurrent verification has inserted a full match, which can't be re-verified.
        {:ok, smart_contract}
      end
    end
  end

  @spec update_existing_smart_contract(__MODULE__.t(), binary() | Hash.t(), map(), boolean()) ::
          {:ok, __MODULE__.t()} | {:error, Ecto.Changeset.t()}
  defp update_existing_smart_contract(smart_contract, address_hash, attrs, verification_with_files?) do
    if smart_contract.partially_verified && attrs.partially_verified &&
         Application.get_env(:block_scout_web, :contract)[:partial_reverification_disabled] do
      changeset =
        invalid_contract_changeset(
          %SmartContract{address_hash: address_hash},
          Helper.add_contract_code_md5(attrs),
          "Cannot update partially verified smart contract with another partially verified contract",
          nil,
          verification_with_files?
        )

      {:error, %{changeset | action: :insert}}
    else
      update_smart_contract(attrs, attrs.external_libraries, attrs.secondary_sources)
    end
  end

  # Checks whether the changeset of a smart contract failed on the unique
  # constraint of `address_hash`.
  @spec address_hash_taken?(Ecto.Changeset.t()) :: boolean()
  defp address_hash_taken?(%Changeset{data: %__MODULE__{}, errors: errors}) do
    Enum.any?(errors, fn
      {:address_hash, {_message, opts}} -> opts[:constraint] == :unique
      _ -> false
    end)
  end

  defp address_hash_taken?(_changeset), do: false

  @doc """
    Inserts a new smart contract and associated data into the database.

    This function creates a new smart contract entry in the database. It calculates an MD5 hash of
    the contract's bytecode, upserts contract methods, and handles the linkage of external libraries and
    additional secondary sources. It also updates the associated address to mark the contract as
    verified and manages the naming records for the address.

    ## Parameters
    - `attrs`: Attributes for the new smart contract.
    - `external_libraries`: A list of external libraries used by the contract.
    - `secondary_sources`: Additional source data related to the contract.

    ## Returns
    - `{:ok, smart_contract}` on successful insertion.
    - `{:error, data}` on failure, returning the changeset or, if any issues happen during setting the address as verified, an error message.
  """
  @spec create_smart_contract(map(), list(), list()) ::
          {:ok, __MODULE__.t()} | {:error, Ecto.Changeset.t() | String.t()}
  def create_smart_contract(attrs \\ %{}, external_libraries \\ [], secondary_sources \\ []) do
    new_contract = %__MODULE__{}

    # Updates contract attributes with calculated MD5 for the contract's bytecode
    attrs =
      attrs
      |> Helper.add_contract_code_md5()

    # Prepares changeset and extends it with external libraries.
    # As part of changeset preparation and verification, contract methods are upserted
    smart_contract_changeset =
      new_contract
      |> __MODULE__.changeset(attrs)
      |> Changeset.put_change(:external_libraries, external_libraries)

    smart_contract_additional_sources_changesets =
      if secondary_sources do
        secondary_sources
        |> Enum.map(fn changeset ->
          %SmartContractAdditionalSource{}
          |> SmartContractAdditionalSource.changeset(changeset)
        end)
      else
        []
      end

    address_hash = Changeset.get_field(smart_contract_changeset, :address_hash)

    # Prepares the queries to update Explorer.Chain.Address to mark the contract as
    # verified, clear the primary flag for the contract address in
    # Explorer.Chain.Address.Name if any (enforce ShareLocks tables order (see
    # docs: sharelocks.md)), insert the contract details and set the primary mark for
    # the contract name. The primary name is set inside the transaction so it is rolled
    # back together with the contract if any step fails.
    insert_contract_query =
      Multi.new()
      |> Multi.run(:set_address_verified, fn repo, _ -> set_address_verified(repo, address_hash) end)
      |> Multi.run(:clear_primary_address_names, fn repo, _ ->
        AddressName.clear_primary_address_names(repo, address_hash)
      end)
      |> Multi.insert(:smart_contract, smart_contract_changeset)
      |> Multi.run(:set_primary_address_name, fn repo, %{smart_contract: %SmartContract{name: name}} ->
        result = AddressName.create_primary_address_name(repo, name, address_hash)
        {:ok, result}
      end)

    # Updates the queries from the previous step with inserting additional sources
    # of the contract
    insert_contract_query_with_additional_sources =
      smart_contract_additional_sources_changesets
      |> Enum.with_index()
      |> Enum.reduce(insert_contract_query, fn {changeset, index}, multi ->
        Multi.insert(multi, "smart_contract_additional_source_#{Integer.to_string(index)}", changeset)
      end)

    # Applying the queries to the database
    insert_result =
      insert_contract_query_with_additional_sources
      |> Repo.transaction()

    case insert_result do
      {:ok, %{smart_contract: smart_contract}} ->
        {:ok, smart_contract}

      {:error, failed_operation, failed_value, _changes_so_far} ->
        Logger.error(fn ->
          [
            "Failed to create smart contract for ",
            to_string(address_hash),
            " at step ",
            inspect(failed_operation),
            ": ",
            inspect(failed_value)
          ]
        end)

        {:error, failed_value}
    end
  end

  @doc """
    Updates an existing smart contract and associated data into the database.

    This function is similar to `create_smart_contract/1` but is used for updating an existing smart
    contract, such as changing its verification status from `partially verified` to `fully verified`.
    It handles the updates including external libraries and secondary sources associated with the contract.
    Notably, it updates contract methods based on the new ABI provided: if the new ABI does not contain
    some of the previously listed methods, those methods are retained in the database.

    ## Parameters
    - `attrs`: Attributes for the smart contract to be updated.
    - `external_libraries`: A list of external libraries associated with the contract.
    - `secondary_sources`: A list of secondary source data associated with the contract.

    ## Returns
    - `{:ok, smart_contract}` on successful update.
    - `{:error, changeset}` on failure, indicating issues with the data provided for update.
  """
  @spec update_smart_contract(map(), list(), list()) :: {:ok, __MODULE__.t()} | {:error, Ecto.Changeset.t()}
  def update_smart_contract(attrs \\ %{}, external_libraries \\ [], secondary_sources \\ []) do
    address_hash = Map.get(attrs, :address_hash)

    # Prepares the queries to clear the primary flag for the contract address in
    # Explorer.Chain.Address.Name if any (enforce ShareLocks tables order (see
    # docs: sharelocks.md)) and updated the contract details.
    insert_contract_query =
      Multi.new()
      |> Multi.run(:acquire_smart_contract, fn repo, _ ->
        # Get smart contract with lock INSIDE the transaction
        smart_contract =
          address_hash
          |> get_by_address_hash_query()
          |> lock("FOR UPDATE")
          |> repo.one()

        cond do
          # The row may be gone by now: the caller's lookup is not covered by
          # this transaction.
          is_nil(smart_contract) ->
            {:error, smart_contract_not_found_changeset(address_hash)}

          # Re-check under the row lock: a concurrent verification may have stored a
          # full match after the caller's own `verified_with_full_match?/2` check.
          partial_match_over_full_match?(smart_contract, attrs) ->
            {:error, full_match_downgrade_changeset(smart_contract)}

          true ->
            {:ok, smart_contract}
        end
      end)
      |> Multi.run(:delete_sources, fn repo, _ ->
        {count, _} =
          repo.delete_all(
            from(
              source in SmartContractAdditionalSource,
              where: source.address_hash == ^address_hash
            )
          )

        {:ok, count}
      end)
      |> Multi.run(:clear_primary_address_names, fn repo, _ ->
        AddressName.clear_primary_address_names(repo, address_hash)
      end)
      |> Multi.run(
        :smart_contract,
        fn repo, %{acquire_smart_contract: smart_contract} ->
          smart_contract
          |> __MODULE__.changeset(attrs)
          |> Changeset.put_change(:external_libraries, external_libraries)
          |> repo.update()
        end
      )
      |> Multi.run(
        :set_primary_address_name,
        fn repo, %{smart_contract: %SmartContract{name: name}} ->
          result = AddressName.create_primary_address_name(repo, name, address_hash)
          {:ok, result}
        end
      )

    smart_contract_additional_sources_changesets =
      if secondary_sources do
        secondary_sources
        |> Enum.map(fn changeset ->
          %SmartContractAdditionalSource{}
          |> SmartContractAdditionalSource.changeset(changeset)
        end)
      else
        []
      end

    # Updates the queries from the previous step with inserting additional sources
    # of the contract
    insert_contract_query_with_additional_sources =
      smart_contract_additional_sources_changesets
      |> Enum.with_index()
      |> Enum.reduce(insert_contract_query, fn {changeset, index}, multi ->
        Multi.insert(multi, "smart_contract_additional_source_#{Integer.to_string(index)}", changeset)
      end)

    # Applying the queries to the database
    insert_result =
      insert_contract_query_with_additional_sources
      |> Repo.transaction()

    case insert_result do
      {:ok, %{smart_contract: smart_contract}} ->
        {:ok, smart_contract}

      {:error, failed_operation, failed_value, _changes_so_far} ->
        Logger.error(fn ->
          [
            "Failed to update smart contract for ",
            to_string(address_hash),
            " at step ",
            inspect(failed_operation),
            ": ",
            inspect(failed_value)
          ]
        end)

        {:error, failed_value}
    end
  end

  # `partially_verified: nil` is treated as a full match, consistent with
  # `verified_with_full_match?/2`. The incoming value is cast the same way the
  # changeset casts it, so e.g. `"true"` is also recognized as a partial match.
  defp partial_match_over_full_match?(%__MODULE__{partially_verified: partially_verified}, attrs) do
    partially_verified != true and
      Ecto.Type.cast(:boolean, Map.get(attrs, :partially_verified)) == {:ok, true}
  end

  defp partial_match_over_full_match?(_smart_contract, _attrs), do: false

  defp smart_contract_not_found_changeset(address_hash) do
    changeset =
      %__MODULE__{address_hash: address_hash}
      |> Changeset.change()
      |> Changeset.add_error(:address_hash, "Smart contract to update is not found")

    %{changeset | action: :update}
  end

  defp full_match_downgrade_changeset(smart_contract) do
    changeset =
      smart_contract
      |> Changeset.change()
      |> Changeset.add_error(
        :partially_verified,
        "Cannot update fully verified smart contract with partially verified contract"
      )

    %{changeset | action: :update}
  end

  @doc """
  Converts address hash to smart-contract object
  """
  @spec address_hash_to_smart_contract(Hash.Address.t(), [api?]) :: __MODULE__.t() | nil
  def address_hash_to_smart_contract(address_hash, options \\ []) do
    query = get_by_address_hash_query(address_hash)

    Chain.select_repo(options).one(query)
  end

  @doc """
  Converts address hash to smart-contract object with metadata_from_verified_bytecode_twin=true
  """
  @spec address_hash_to_smart_contract_with_bytecode_twin(Hash.Address.t(), [api?], boolean()) ::
          {__MODULE__.t() | nil, boolean()}
  def address_hash_to_smart_contract_with_bytecode_twin(address_hash, options \\ [], fetch_implementation? \\ true) do
    current_smart_contract = address_hash_to_smart_contract(address_hash, options)

    with true <- is_nil(current_smart_contract),
         {:ok, address} <- Chain.hash_to_address(address_hash),
         true <- Address.smart_contract?(address) do
      {implementation_smart_contract, implementation_address_fetched?} =
        if fetch_implementation? do
          implementation_smart_contract =
            SmartContract.single_implementation_smart_contract_from_proxy(
              %{
                updated: %SmartContract{
                  address_hash: address_hash,
                  abi: nil
                },
                implementation_updated_at: nil,
                implementation_address_fetched?: false,
                refetch_necessity_checked?: false
              },
              options
            )

          {implementation_smart_contract, true}
        else
          {nil, false}
        end

      address_verified_bytecode_twin_contract =
        implementation_smart_contract ||
          get_address_verified_bytecode_twin_contract(address_hash, options)

      smart_contract = put_from_verified_bytecode_twin(address_verified_bytecode_twin_contract, address_hash)

      {smart_contract, implementation_address_fetched?}
    else
      _ ->
        {current_smart_contract, false}
    end
  end

  defp put_from_verified_bytecode_twin(nil, _address_hash), do: nil

  defp put_from_verified_bytecode_twin(address_verified_bytecode_twin_contract, address_hash) do
    address_verified_bytecode_twin_contract
    |> Map.put(:verified_bytecode_twin_address_hash, address_verified_bytecode_twin_contract.address_hash)
    |> Map.put(:address_hash, address_hash)
    |> Map.put(:metadata_from_verified_bytecode_twin, true)
  end

  @doc """
  Checks if it exists a verified `t:Explorer.Chain.SmartContract.t/0` for the
  `t:Explorer.Chain.Address.t/0` with the provided `hash` and `partially_verified` property is not true.

  Returns `true` if found and `false` otherwise.
  """
  @spec verified_with_full_match?(Hash.Address.t() | String.t()) :: boolean()
  def verified_with_full_match?(address_hash, options \\ [])

  def verified_with_full_match?(address_hash_string, options) when is_binary(address_hash_string) do
    case Chain.string_to_address_hash(address_hash_string) do
      {:ok, address_hash} ->
        check_verified_with_full_match(address_hash, options)

      _ ->
        false
    end
  end

  def verified_with_full_match?(address_hash, options) do
    check_verified_with_full_match(address_hash, options)
  end

  @doc """
  Checks if it exists a verified `t:Explorer.Chain.SmartContract.t/0` for the
  `t:Explorer.Chain.Address.t/0` with the provided `hash`.

  Returns `:ok` if found and `:not_found` otherwise.
  """
  @spec check_verified_smart_contract_exists(Hash.Address.t()) :: :ok | :not_found
  def check_verified_smart_contract_exists(address_hash) do
    address_hash
    |> verified_smart_contract_exists?()
    |> Chain.boolean_to_check_result()
  end

  @doc """
  Gets smart-contract ABI from the DB for the given address hash of smart-contract
  """
  @spec get_abi(String.t() | Hash.Address.t(), any()) :: any()
  def get_abi(address_hash, options \\ [])

  def get_abi(address_hash_string, options) when is_binary(address_hash_string) do
    case Chain.string_to_address_hash(address_hash_string) do
      {:ok, address_hash} ->
        get_abi(address_hash, options)

      _ ->
        []
    end
  end

  def get_abi(%Hash{} = address_hash, options) do
    {smart_contract, _} = address_hash_to_smart_contract_with_bytecode_twin(address_hash, options, false)
    (smart_contract && smart_contract.abi) || []
  end

  def get_abi(address_hash_string, _) when is_nil(address_hash_string) do
    []
  end

  @doc """
  Gets ABIs of the verified smart contracts among the given address hashes in a
  single query.

  Only the `abi` column is selected. Address hashes without a verified smart
  contract are absent from the result.

  ## Parameters
  - `address_hashes`: The address hashes to look up.
  - `options`: An optional keyword list of options, such as selecting a specific repository.

  ## Returns
  - A map of address hash to ABI.
  """
  @spec abis_by_address_hashes([Hash.Address.t()], Keyword.t()) :: %{Hash.Address.t() => abi() | nil}
  def abis_by_address_hashes(address_hashes, options \\ [])

  def abis_by_address_hashes([], _options), do: %{}

  def abis_by_address_hashes(address_hashes, options) do
    query =
      from(
        smart_contract in __MODULE__,
        where: smart_contract.address_hash in ^address_hashes,
        select: {smart_contract.address_hash, smart_contract.abi}
      )

    query
    |> Chain.select_repo(options).all()
    |> Map.new()
  end

  @doc """
    Composes a query for fetching a smart contract by its address hash.

    ## Parameters
    - `address_hash`: The hash of the smart contract's address.

    ## Returns
    - An `Ecto.Query.t()` that represents the query to fetch the smart contract.
  """
  @spec get_by_address_hash_query(Hash.Address.t() | binary) :: Ecto.Query.t()
  def get_by_address_hash_query(address_hash) do
    from(
      smart_contract in __MODULE__,
      where: smart_contract.address_hash == ^address_hash
    )
  end

  defp upsert_contract_methods(%Changeset{changes: %{abi: abi}} = changeset) do
    ContractMethod.upsert_from_abi(abi, get_field(changeset, :address_hash))

    changeset
  rescue
    exception ->
      message = Exception.format(:error, exception, __STACKTRACE__)

      Logger.error(fn -> ["Error while upserting contract methods: ", message] end)

      changeset
  end

  defp upsert_contract_methods(changeset), do: changeset

  defp error_message(:compilation), do: error_message_with_log("There was an error compiling your contract.")

  defp error_message(:compiler_version),
    do: error_message_with_log("Compiler version does not match, please try again.")

  defp error_message(:generated_bytecode), do: error_message_with_log("Bytecode does not match, please try again.")

  defp error_message(:constructor_arguments),
    do: error_message_with_log("Constructor arguments do not match, please try again.")

  defp error_message(:name), do: error_message_with_log("Wrong contract name, please try again.")
  defp error_message(:json), do: error_message_with_log("Invalid JSON file.")

  defp error_message(:autodetect_constructor_arguments_failed),
    do:
      error_message_with_log(
        "Autodetection of constructor arguments failed. Please try to input constructor arguments manually."
      )

  defp error_message(:no_creation_data),
    do:
      error_message_with_log(
        "The contract creation transaction has not been indexed yet. Please wait a few minutes and try again."
      )

  defp error_message(:unknown_error), do: error_message_with_log("Unable to verify: unknown error.")

  defp error_message(:deployed_bytecode),
    do: error_message_with_log("Deployed bytecode does not correspond to contract creation code.")

  defp error_message(:contract_source_code), do: error_message_with_log("Empty contract source code.")

  defp error_message(string) when is_binary(string), do: error_message_with_log(string)
  defp error_message(%{"message" => string} = error) when is_map(error), do: error_message_with_log(string)

  defp error_message(error) do
    Logger.warning(fn -> ["Unknown verifier error: ", inspect(error)] end)
    "There was an error validating your contract, please try again."
  end

  defp error_message(:compilation, error_message),
    do: error_message_with_log("There was an error compiling your contract: #{error_message}")

  defp error_message_with_log(error_string) do
    Logger.error("Smart-contract verification error: #{error_string}")
    error_string
  end

  defp select_error_field(:no_creation_data), do: :address_hash
  defp select_error_field(:compiler_version), do: :compiler_version

  defp select_error_field(constructor_arguments)
       when constructor_arguments in [:constructor_arguments, :autodetect_constructor_arguments_failed],
       do: :constructor_arguments

  defp select_error_field(:name), do: :name
  defp select_error_field(_), do: :contract_source_code

  defp to_address_hash(string) when is_binary(string) do
    {:ok, address_hash} = Chain.string_to_address_hash(string)
    address_hash
  end

  defp to_address_hash(address_hash), do: address_hash

  # Checks if a smart contract exists in `Explorer.Chain.SmartContract` for a given
  # address hash.
  @spec verified_smart_contract_exists?(Hash.Address.t()) :: boolean()
  defp verified_smart_contract_exists?(address_hash) do
    query = get_by_address_hash_query(address_hash)

    Repo.exists?(query)
  end

  defp set_address_verified(repo, address_hash) do
    query = Address.address_query(address_hash)

    case repo.update_all(query, set: [verified: true]) do
      {1, _} -> {:ok, []}
      _ -> {:error, "There was an error annotating that the address has been verified."}
    end
  end

  @doc """
  Sets smart-contract certified flag
  """
  @spec set_smart_contracts_certified_flag(list()) ::
          {:ok, []} | {:error, String.t()}
  def set_smart_contracts_certified_flag([]), do: {:ok, []}

  def set_smart_contracts_certified_flag(address_hash_strings) do
    address_hashes =
      address_hash_strings
      |> Enum.map(&Chain.string_to_address_hash_or_nil(&1))
      |> Enum.reject(&is_nil/1)

    currently_certified_address_hashes_query =
      from(
        contract in __MODULE__,
        where: contract.certified == true,
        select: contract.address_hash
      )

    currently_certified_address_hashes =
      currently_certified_address_hashes_query
      |> Chain.select_repo(api?: true).all()

    address_hashes_clear_certified_flag_for =
      currently_certified_address_hashes -- address_hashes

    address_hashes_set_certified_flag_for = address_hashes -- currently_certified_address_hashes

    address_hashes_to_clear_query =
      from(
        contract in __MODULE__,
        where: contract.address_hash in ^address_hashes_clear_certified_flag_for
      )

    Repo.update_all(address_hashes_to_clear_query, set: [certified: false])

    address_hashes_to_set_query =
      from(
        contract in __MODULE__,
        where: contract.address_hash in ^address_hashes_set_certified_flag_for
      )

    Repo.update_all(address_hashes_to_set_query, set: [certified: true])
  end

  defp check_verified_with_full_match(address_hash, options) do
    smart_contract = address_hash_to_smart_contract(address_hash, options)

    if smart_contract, do: !smart_contract.partially_verified, else: false
  end

  @doc """
  Retrieves a list of verified smart contracts with their associated addresses
  based on the provided options.

  This function fetches verified smart contracts from the database and applies
  filtering, searching, sorting, and pagination based on the provided options.
  It implements different query strategies depending on whether custom sorting
  is provided.

  ## Options

  * `:necessity_by_association` - Preloads associations based on necessity
    (`:required` or `:optional`)
  * `:paging_options` - Pagination options including `:page_size` and `:key`
  * `:filter` - Filter contracts by language (`:solidity`, `:vyper`, `:yul`,
    etc.)
  * `:search` - Search term to filter contracts by name or address hash
  * `:sorting` - Sorting parameters for the results
  * `:api?` - Boolean flag to indicate if query is for API usage
  * `:show_scam_tokens?` - Whether to include or exclude known scam tokens

  ## Returns

  A list of `Explorer.Chain.Address` structs with their associated
  `SmartContract` and other preloads if specified in the options. Each entry
  represents a verified smart contract with its address data.
  """
  @spec verified_contract_addresses([
          Chain.paging_options()
          | Chain.necessity_by_association_option()
          | {:filter, :solidity | :vyper | :yul}
          | {:search, String.t()}
          | {:sorting, SortingHelper.sorting_params()}
          | Chain.api?()
          | Chain.show_scam_tokens?()
        ]) :: [Address.t()]
  def verified_contract_addresses(options \\ []),
    do: VerifiedContractAddressesQuery.list(options)

  @doc """
  Retrieves the constructor arguments for a zkSync smart contract.
  Using @create_zksync_abi function decodes transaction input of contract creation

  ## Parameters
  - `binary()`: The binary data representing the smart contract.

  ## Returns
  - `nil`: If the constructor arguments cannot be retrieved.
  - `binary()`: The constructor arguments in binary format.
  """
  @spec zksync_get_constructor_arguments(binary()) :: nil | binary()
  def zksync_get_constructor_arguments(address_hash_string) do
    creation_input = Chain.contract_creation_input_data_from_transaction(address_hash_string)

    case @create_zksync_abi |> ABI.parse_specification() |> ABI.find_and_decode(creation_input) do
      {%FunctionSelector{}, [_, _, constructor_args]} ->
        Base.encode16(constructor_args, case: :lower)

      _ ->
        nil
    end
  end

  @spec format_constructor_arguments(list() | nil, binary() | nil) :: list() | nil
  def format_constructor_arguments(abi, constructor_arguments)
      when not is_nil(abi) and not is_nil(constructor_arguments) do
    constructor_abi = Enum.find(abi, fn el -> el["type"] == "constructor" && el["inputs"] != [] end)

    input_types = Enum.map(constructor_abi["inputs"], &FunctionSelector.parse_specification_type/1)

    constructor_arguments
    |> ExplorerHelper.decode_data(input_types)
    |> Enum.zip(constructor_abi["inputs"])
    |> Enum.map(fn {value, input_arg} ->
      [DecodingHelper.value_json(input_arg, value), input_arg]
    end)
  rescue
    exception ->
      Logger.warning(fn ->
        [
          "Error formatting constructor arguments for abi: #{inspect(abi)}, args: #{inspect(constructor_arguments)}: ",
          Exception.format(:error, exception)
        ]
      end)

      nil
  end

  def format_constructor_arguments(_abi, _constructor_arguments), do: nil
end
