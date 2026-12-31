# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.InternalTransaction do
  @moduledoc "Models internal transactions."

  use Explorer.Schema

  alias Explorer.{Chain, Helper, PagingOptions, QueryHelper, Repo}

  alias Explorer.Chain.{
    Address,
    Block,
    Data,
    Hash,
    PendingOperationsHelper,
    PendingTransactionOperation,
    Transaction,
    TransactionError,
    Wei
  }

  alias Explorer.Chain.Block.Reader.General, as: BlockReaderGeneral
  alias Explorer.Chain.Cache.BackgroundMigrations
  alias Explorer.Chain.InternalTransaction.{CallType, Type}
  alias Explorer.Migrator.DeleteZeroValueInternalTransactions
  alias Explorer.Utility.AddressIdToAddressHash

  import Explorer.Chain.SmartContract.Proxy.Models.Implementation, only: [proxy_implementations_association: 0]

  @typep paging_options :: {:paging_options, PagingOptions.t()}
  @typep api? :: {:api?, true | false}

  @default_paging_options %PagingOptions{page_size: 50}

  @typedoc """
   * `block_number` - the `t:Explorer.Chain.Block.t/0` `number` that the `transaction` is collated into.
   * `call_type` - the type of call.  `nil` when `type` is not `:call`.
   * `created_contract_code` - the code of the contract that was created when `type` is `:create`.
   * `error` - error message when `:call` or `:create` `type` errors
   * `error_id` - foreign key for `t:Explorer.Chain.TransactionError.t/0`
   * `from_address` - the source of the `value`
   * `from_address_hash` - hash of the source of the `value`
   * `gas` - the amount of gas allowed
   * `gas_used` - the amount of gas used.  `nil` when a call errors.
   * `index` - the index of this internal transaction inside the `transaction`
   * `init` - the constructor arguments for creating `created_contract_code` when `type` is `:create`.
   * `input` - input bytes to the call
   * `output` - output bytes from the call.  `nil` when a call errors.
   * `to_address` - the sink of the `value`
   * `to_address_hash` - hash of the sink of the `value`
   * `trace_address` - list of traces
   * `transaction` - transaction in which this internal transaction occurred
   * `transaction_index` - the `t:Explorer.Chain.Transaction.t/0` `index` of `transaction` in `block_number`.
   * `type` - type of internal transaction
   * `value` - value of transferred from `from_address` to `to_address`
   * `block` - block in which this internal transaction occurred
  """
  @primary_key false
  typed_schema "internal_transactions" do
    # todo: consider using enum: `field(:call_type, Ecto.Enum, values: [:call, :callcode, :delegatecall, :staticcall])`
    field(:call_type, CallType)
    field(:call_type_enum, Ecto.Enum, values: [:call, :callcode, :delegatecall, :staticcall, :invalid])
    field(:created_contract_code, Data)
    field(:error, :string, virtual: true)
    field(:error_id, :integer)
    field(:gas, :decimal)
    field(:gas_used, :decimal)
    field(:index, :integer, primary_key: true, null: false)
    field(:init, Data)
    field(:input, Data)
    field(:output, Data)
    field(:trace_address, {:array, :integer})
    # todo: consider using enum
    field(:type, Type, null: false)
    field(:value, Wei)
    field(:transaction_index, :integer, primary_key: true, null: false)

    field(:transaction, :map, virtual: true)
    field(:transaction_hash, Hash.Full, virtual: true)
    field(:created_contract_address_hash, Hash.Address, virtual: true)
    field(:from_address_hash, Hash.Address, virtual: true)
    field(:to_address_hash, Hash.Address, virtual: true)

    timestamps()

    belongs_to(:created_contract_address_mapping, AddressIdToAddressHash,
      foreign_key: :created_contract_address_id,
      references: :address_id,
      type: :integer
    )

    has_one(:created_contract_address, through: [:created_contract_address_mapping, :address])

    belongs_to(:from_address_mapping, AddressIdToAddressHash,
      foreign_key: :from_address_id,
      references: :address_id,
      type: :integer
    )

    has_one(:from_address, through: [:from_address_mapping, :address])

    belongs_to(:to_address_mapping, AddressIdToAddressHash,
      foreign_key: :to_address_id,
      references: :address_id,
      type: :integer
    )

    has_one(:to_address, through: [:to_address_mapping, :address])

    belongs_to(:block, Block,
      foreign_key: :block_number,
      references: :number,
      primary_key: true,
      type: :integer,
      where: [consensus: true]
    )
  end

  @doc """
  Validates that the `attrs` are valid.

  `:create` type traces generated when a contract is created are valid. `type` is converted to
  `t:Explorer.Chain.InternalTransaction.Type.t/0`

      iex> changeset = Explorer.Chain.InternalTransaction.changeset(
      ...>   %Explorer.Chain.InternalTransaction{},
      ...>   %{
      ...>     created_contract_address_id: 3,
      ...>     created_contract_code: "0x606060405260043610610062576000357c0100000000000000000000000000000000000000000000000000000000900463ffffffff1680630900f01014610067578063445df0ac146100a05780638da5cb5b146100c9578063fdacd5761461011e575b600080fd5b341561007257600080fd5b61009e600480803573ffffffffffffffffffffffffffffffffffffffff16906020019091905050610141565b005b34156100ab57600080fd5b6100b3610224565b6040518082815260200191505060405180910390f35b34156100d457600080fd5b6100dc61022a565b604051808273ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff16815260200191505060405180910390f35b341561012957600080fd5b61013f600480803590602001909190505061024f565b005b60008060009054906101000a900473ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff163373ffffffffffffffffffffffffffffffffffffffff161415610220578190508073ffffffffffffffffffffffffffffffffffffffff1663fdacd5766001546040518263ffffffff167c010000000000000000000000000000000000000000000000000000000002815260040180828152602001915050600060405180830381600087803b151561020b57600080fd5b6102c65a03f1151561021c57600080fd5b5050505b5050565b60015481565b6000809054906101000a900473ffffffffffffffffffffffffffffffffffffffff1681565b6000809054906101000a900473ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff163373ffffffffffffffffffffffffffffffffffffffff1614156102ac57806001819055505b505600a165627a7a72305820a9c628775efbfbc17477a472413c01ee9b33881f550c59d21bee9928835c854b0029",
      ...>     from_address_id: 1,
      ...>     gas: 4597044,
      ...>     gas_used: 166651,
      ...>     index: 0,
      ...>     init: "0x6060604052341561000f57600080fd5b336000806101000a81548173ffffffffffffffffffffffffffffffffffffffff021916908373ffffffffffffffffffffffffffffffffffffffff1602179055506102db8061005e6000396000f300606060405260043610610062576000357c0100000000000000000000000000000000000000000000000000000000900463ffffffff1680630900f01014610067578063445df0ac146100a05780638da5cb5b146100c9578063fdacd5761461011e575b600080fd5b341561007257600080fd5b61009e600480803573ffffffffffffffffffffffffffffffffffffffff16906020019091905050610141565b005b34156100ab57600080fd5b6100b3610224565b6040518082815260200191505060405180910390f35b34156100d457600080fd5b6100dc61022a565b604051808273ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff16815260200191505060405180910390f35b341561012957600080fd5b61013f600480803590602001909190505061024f565b005b60008060009054906101000a900473ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff163373ffffffffffffffffffffffffffffffffffffffff161415610220578190508073ffffffffffffffffffffffffffffffffffffffff1663fdacd5766001546040518263ffffffff167c010000000000000000000000000000000000000000000000000000000002815260040180828152602001915050600060405180830381600087803b151561020b57600080fd5b6102c65a03f1151561021c57600080fd5b5050505b5050565b60015481565b6000809054906101000a900473ffffffffffffffffffffffffffffffffffffffff1681565b6000809054906101000a900473ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff163373ffffffffffffffffffffffffffffffffffffffff1614156102ac57806001819055505b505600a165627a7a72305820a9c628775efbfbc17477a472413c01ee9b33881f550c59d21bee9928835c854b0029",
      ...>     trace_address: [],
      ...>     transaction_index: 0,
      ...>     type: "create",
      ...>     value: 0,
      ...>     block_number: 35
      ...>   }
      ...> )
      iex> changeset.valid?
      true
      iex> changeset.changes.type
      :create

  `:create` type can fail due to a Bad Instruction in the `init`, but these need to be valid, so we can display the
  failures.

      iex> changeset = Explorer.Chain.InternalTransaction.changeset(
      ...>   %Explorer.Chain.InternalTransaction{},
      ...>   %{
      ...>     error_id: 1,
      ...>     from_address_id: 1,
      ...>     gas: 3946728,
      ...>     index: 0,
      ...>     init: "0x4bb278f3",
      ...>     trace_address: [],
      ...>     type: "create",
      ...>     value: 0,
      ...>     block_number: 35,
      ...>     transaction_index: 0
      ...>   }
      iex> )
      iex> changeset.valid?
      true

  `:call` type traces are generated when a method in a contract is call.

      iex> changeset = Explorer.Chain.InternalTransaction.changeset(
      ...>   %Explorer.Chain.InternalTransaction{},
      ...>   %{
      ...>     block_number: 35,
      ...>     transaction_index: 0,
      ...>     index: 0,
      ...>     trace_address: [],
      ...>     call_type: "call",
      ...>     type: "call",
      ...>     from_address_id: 1,
      ...>     to_address_id: 2,
      ...>     gas: 4677320,
      ...>     gas_used: 27770,
      ...>     input: "0x",
      ...>     output: "0x",
      ...>     value: 0,
      ...>   }
      ...> )
      iex> changeset.valid?
      true

  `:call` type traces can also fail, in which case it will be reverted.

      iex> changeset = Explorer.Chain.InternalTransaction.changeset(
      ...>   %Explorer.Chain.InternalTransaction{},
      ...>   %{
      ...>     block_number: 35,
      ...>     transaction_index: 0,
      ...>     index: 0,
      ...>     trace_address: [],
      ...>     type: "call",
      ...>     call_type: "call",
      ...>     from_address_id: 1,
      ...>     to_address_id: 2,
      ...>     gas: 7578728,
      ...>     input: "0x",
      ...>     error_id: 1,
      ...>     value: 10000000000000000
      ...>   }
      ...> )
      iex> changeset.valid?
      true

  Failed `:call`s are not allowed to set `gas_used` or `output` because they are part of the successful `result` object
  in the Nethermind JSONRPC response.  They still need `input`, however.
  The changeset will be fixed by `validate_call_error_or_result`, therefore the changeset is still valid.

      iex> changeset = Explorer.Chain.InternalTransaction.changeset(
      ...>   %Explorer.Chain.InternalTransaction{},
      ...>   %{
      ...>     block_number: 35,
      ...>     transaction_index: 0,
      ...>     index: 0,
      ...>     trace_address: [],
      ...>     type: "call",
      ...>     call_type: "call",
      ...>     from_address_id: 1,
      ...>     to_address_id: 2,
      ...>     gas: 7578728,
      ...>     gas_used: 7578727,
      ...>     input: "0x",
      ...>     output: "0x",
      ...>     error_id: 1,
      ...>     value: 10000000000000000
      ...>   }
      ...> )
      iex> changeset.valid?
      true

  Likewise, successful `:call`s require `input`, `gas_used` and `output` to be set.

      iex> changeset = Explorer.Chain.InternalTransaction.changeset(
      ...>   %Explorer.Chain.InternalTransaction{},
      ...>   %{
      ...>     block_number: 35,
      ...>     transaction_index: 0,
      ...>     index: 0,
      ...>     trace_address: [],
      ...>     type: "call",
      ...>     call_type: "call",
      ...>     from_address_id: 1,
      ...>     to_address_id: 2,
      ...>     input: "0x",
      ...>     gas: 7578728,
      ...>     value: 10000000000000000
      ...>   }
      ...> )
      iex> changeset.valid?
      false
      iex> changeset.errors
      [
        gas_used: {"can't be blank for successful call", [validation: :required]},
        output: {"can't be blank for successful call", [validation: :required]}
      ]

  For failed `:create`, `created_contract_code`, `created_contract_address_id`, and `gas_used` are not allowed to be
  set because they come from `result` object, which shouldn't be returned from Nethermind.
  The changeset will be fixed by `validate_create_error_or_result`, therefore the changeset is still valid.

      iex> changeset = Explorer.Chain.InternalTransaction.changeset(
      ...>   %Explorer.Chain.InternalTransaction{},
      ...>   %{
      ...>     created_contract_address_id: 3,
      ...>     created_contract_code: "0x606060405260043610610062576000357c0100000000000000000000000000000000000000000000000000000000900463ffffffff1680630900f01014610067578063445df0ac146100a05780638da5cb5b146100c9578063fdacd5761461011e575b600080fd5b341561007257600080fd5b61009e600480803573ffffffffffffffffffffffffffffffffffffffff16906020019091905050610141565b005b34156100ab57600080fd5b6100b3610224565b6040518082815260200191505060405180910390f35b34156100d457600080fd5b6100dc61022a565b604051808273ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff16815260200191505060405180910390f35b341561012957600080fd5b61013f600480803590602001909190505061024f565b005b60008060009054906101000a900473ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff163373ffffffffffffffffffffffffffffffffffffffff161415610220578190508073ffffffffffffffffffffffffffffffffffffffff1663fdacd5766001546040518263ffffffff167c010000000000000000000000000000000000000000000000000000000002815260040180828152602001915050600060405180830381600087803b151561020b57600080fd5b6102c65a03f1151561021c57600080fd5b5050505b5050565b60015481565b6000809054906101000a900473ffffffffffffffffffffffffffffffffffffffff1681565b6000809054906101000a900473ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff163373ffffffffffffffffffffffffffffffffffffffff1614156102ac57806001819055505b505600a165627a7a72305820a9c628775efbfbc17477a472413c01ee9b33881f550c59d21bee9928835c854b0029",
      ...>     error_id: 1,
      ...>     from_address_id: 1,
      ...>     gas: 3946728,
      ...>     gas_used: 166651,
      ...>     index: 0,
      ...>     init: "0x4bb278f3",
      ...>     trace_address: [],
      ...>     type: "create",
      ...>     value: 0,
      ...>     block_number: 35,
      ...>     transaction_index: 0
      ...>   }
      iex> )
      iex> changeset.valid?
      true

  For successful `:create`,  `created_contract_code`, `created_contract_address_id`, and `gas_used` are required.

      iex> changeset = Explorer.Chain.InternalTransaction.changeset(
      ...>   %Explorer.Chain.InternalTransaction{},
      ...>   %{
      ...>     from_address_id: 1,
      ...>     gas: 4597044,
      ...>     index: 0,
      ...>     init: "0x6060604052341561000f57600080fd5b336000806101000a81548173ffffffffffffffffffffffffffffffffffffffff021916908373ffffffffffffffffffffffffffffffffffffffff1602179055506102db8061005e6000396000f300606060405260043610610062576000357c0100000000000000000000000000000000000000000000000000000000900463ffffffff1680630900f01014610067578063445df0ac146100a05780638da5cb5b146100c9578063fdacd5761461011e575b600080fd5b341561007257600080fd5b61009e600480803573ffffffffffffffffffffffffffffffffffffffff16906020019091905050610141565b005b34156100ab57600080fd5b6100b3610224565b6040518082815260200191505060405180910390f35b34156100d457600080fd5b6100dc61022a565b604051808273ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff16815260200191505060405180910390f35b341561012957600080fd5b61013f600480803590602001909190505061024f565b005b60008060009054906101000a900473ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff163373ffffffffffffffffffffffffffffffffffffffff161415610220578190508073ffffffffffffffffffffffffffffffffffffffff1663fdacd5766001546040518263ffffffff167c010000000000000000000000000000000000000000000000000000000002815260040180828152602001915050600060405180830381600087803b151561020b57600080fd5b6102c65a03f1151561021c57600080fd5b5050505b5050565b60015481565b6000809054906101000a900473ffffffffffffffffffffffffffffffffffffffff1681565b6000809054906101000a900473ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff163373ffffffffffffffffffffffffffffffffffffffff1614156102ac57806001819055505b505600a165627a7a72305820a9c628775efbfbc17477a472413c01ee9b33881f550c59d21bee9928835c854b0029",
      ...>     trace_address: [],
      ...>     type: "create",
      ...>     value: 0,
      ...>     block_number: 35,
      ...>     transaction_index: 0
      ...>   }
      ...> )
      iex> changeset.valid?
      false
      iex> changeset.errors
      [
        created_contract_code: {"can't be blank for successful create", [validation: :required]},
        created_contract_address_id: {"can't be blank for successful create", [validation: :required]},
        gas_used: {"can't be blank for successful create", [validation: :required]}
      ]

  For `:selfdestruct`s, it looks like a simple value transfer between the addresses.

      iex> changeset = Explorer.Chain.InternalTransaction.changeset(
      ...>   %Explorer.Chain.InternalTransaction{},
      ...>   %{
      ...>     from_address_id: 1,
      ...>     index: 1,
      ...>     to_address_id: 2,
      ...>     trace_address: [0],
      ...>     type: "selfdestruct",
      ...>     value: 0,
      ...>     block_number: 35,
      ...>     transaction_index: 0
      ...>   }
      ...> )
      iex> changeset.valid?
      true

  """
  def changeset(%__MODULE__{} = internal_transaction, attrs \\ %{}) do
    base_attributes = ~w(block_number transaction_index index type)a

    internal_transaction
    |> cast(attrs, base_attributes)
    |> validate_required(base_attributes)
    |> type_changeset(attrs)
  end

  @doc """
  Accepts changes without `:type` but with `:block_number`, if `:type` is defined
  works like `changeset`, except allowing `:block_number` to be undefined.

  This is used because the `internal_transactions` runner can derive such values
  on its own or use empty types to know that a block has no internal transactions.
  """
  def blockless_changeset(%__MODULE__{} = internal_transaction, attrs \\ %{}) do
    changeset = cast(internal_transaction, attrs, ~w(type block_number transaction_index index)a)

    if validate_required(changeset, ~w(type)a).valid? do
      type_changeset(changeset, attrs)
    else
      validate_required(changeset, ~w(block_number)a)
    end
  end

  defp type_changeset(changeset, attrs) do
    type = get_field(changeset, :type)

    type_changeset(changeset, attrs, type)
  end

  @call_optional_fields ~w(error_id gas_used output value)a
  @call_required_fields ~w(block_number call_type_enum from_address_id gas input to_address_id)a
  @call_allowed_fields @call_optional_fields ++ @call_required_fields

  defp type_changeset(changeset, attrs, :call) do
    changeset
    |> cast(adjust_call_type(attrs), @call_allowed_fields)
    |> validate_required(@call_required_fields)
    # TODO consider removing
    |> validate_call_error_or_result()
    |> check_constraint(:call_type_enum,
      message: ~S|can't be blank when type is 'call'|,
      name: :call_has_call_type_enum
    )
    |> check_constraint(:input, message: ~S|can't be blank when type is 'call'|, name: :call_has_input)
  end

  @create_optional_fields ~w(error_id created_contract_code created_contract_address_id gas_used value)a
  @create_required_fields ~w(block_number from_address_id gas init)a
  @create_allowed_fields @create_optional_fields ++ @create_required_fields

  defp type_changeset(changeset, attrs, type) when type in [:create, :create2] do
    changeset
    |> cast(attrs, @create_allowed_fields)
    |> validate_required(@create_required_fields)
    # TODO consider removing
    |> validate_create_error_or_result()
    |> check_constraint(:init, message: ~S|can't be blank when type is 'create'|, name: :create_has_init)
  end

  @selfdestruct_optional_fields ~w(value)a
  @selfdestruct_required_fields ~w(block_number from_address_id to_address_id type)a
  @selfdestruct_allowed_fields @selfdestruct_optional_fields ++ @selfdestruct_required_fields

  defp type_changeset(changeset, attrs, :selfdestruct) do
    changeset
    |> cast(attrs, @selfdestruct_allowed_fields)
    |> validate_required(@selfdestruct_required_fields)
  end

  @stop_optional_fields ~w(from_address_id gas gas_used error_id value)a
  @stop_required_fields ~w(block_number type)a
  @stop_allowed_fields @stop_optional_fields ++ @stop_required_fields

  defp type_changeset(changeset, attrs, :stop) do
    changeset
    |> cast(attrs, @stop_allowed_fields)
    |> validate_required(@stop_required_fields)
  end

  defp type_changeset(changeset, _, nil), do: changeset

  defp adjust_call_type(%{call_type_enum: _} = attrs), do: attrs

  defp adjust_call_type(%{call_type: call_type} = attrs) when not is_nil(call_type) do
    attrs
    |> Map.delete(:call_type)
    |> Map.put(:call_type_enum, call_type)
  end

  defp adjust_call_type(attrs), do: attrs

  defp validate_disallowed(changeset, field, named_arguments) when is_atom(field) do
    case get_field(changeset, field) do
      nil -> changeset
      _ -> add_error(changeset, field, Keyword.get(named_arguments, :message, "can't be present"))
    end
  end

  defp validate_disallowed(changeset, fields, named_arguments) when is_list(fields) do
    Enum.reduce(fields, changeset, fn field, acc_changeset ->
      validate_disallowed(acc_changeset, field, named_arguments)
    end)
  end

  # Validates that :call `type` changeset either has an `error` or both `gas_used` and `output`
  defp validate_call_error_or_result(changeset) do
    case get_field(changeset, :error_id) do
      nil ->
        validate_required(changeset, [:gas_used, :output], message: "can't be blank for successful call")

      _ ->
        changeset
        |> delete_change(:gas_used)
        |> delete_change(:output)
        |> validate_disallowed([:output], message: "can't be present for failed call")
    end
  end

  @create_success_fields ~w(created_contract_code created_contract_address_id gas_used)a

  # Validates that :create `type` changeset either has an `:error_id` or both `:created_contract_code` and
  # `:created_contract_address_id`
  defp validate_create_error_or_result(changeset) do
    case get_field(changeset, :error_id) do
      nil ->
        validate_required(changeset, @create_success_fields, message: "can't be blank for successful create")

      _ ->
        changeset
        |> delete_change(:created_contract_code)
        |> delete_change(:created_contract_address_id)
        |> delete_change(:gas_used)
        |> validate_disallowed(@create_success_fields, message: "can't be present for failed create")
    end
  end

  @doc """
  Adds to the given transaction's query a `where` with one of the conditions that the matched
  function returns.

  `where_address_fields_match(query, address_hash, :to)`
  - returns a query considering that the given address_hash is equal to to_address_hash from
    transactions' table.

  `where_address_fields_match(query, address_hash, :from)`
  - returns a query considering that the given address_hash is equal to from_address_hash from
    transactions' table.

  `where_address_fields_match(query, address_hash, nil)`
  - returns a query considering that the given address_hash can be: to_address_hash,
    from_address_hash, created_contract_address_hash from internal_transactions' table.
  """
  def where_address_fields_match(query, address_hash, direction, options) do
    address_id = AddressIdToAddressHash.hash_to_id(address_hash, options)

    case direction do
      :to -> do_where_address_match(query, :to_address, address_id)
      :from -> do_where_address_match(query, :from_address, address_id)
      :to_address_hash -> where(query, [it], ^to_address_hash_match_dynamic(address_id))
      :from_address_hash -> do_where_address_match(query, :from_address, address_id)
      :created_contract_address_hash -> do_where_address_match(query, :created_contract_address, address_id)
      _ -> where(query, [it], ^all_address_fields_match_dynamic(address_id))
    end
  end

  @doc """
  Adds an address filter for the given internal transaction address field.

  The function accepts either a single address hash or a list of address hashes.
  It resolves corresponding address IDs through `Explorer.Chain.AddressIdToAddressHash`
  and builds a `where` clause that matches:

    * the migrated `*_address_id` field when mapping entries exist
    * the legacy `*_address_hash` field as a fallback for partially migrated rows

  This helper is intended for filtering internal transactions by one of the
  logical address roles, such as `:from_address`, `:to_address`, or
  `:created_contract_address`.

  ## Parameters

    * `query` - the base query to extend
    * `address_field` - the logical internal transaction address field
    * `address_hash_or_hashes` - a single address hash or a list of address hashes

  ## Returns

    An `Ecto.Query.t/0` with the address filter applied.
  """
  @spec where_address_match_by_hash(
          Ecto.Query.t() | module(),
          :from_address | :to_address | :created_contract_address,
          Hash.Address.t() | [Hash.Address.t()],
          [Chain.api?()]
        ) :: Ecto.Query.t()
  def where_address_match_by_hash(query, address_field, address_hash_or_hashes, options) do
    address_hashes = List.wrap(address_hash_or_hashes)
    address_ids = AddressIdToAddressHash.hashes_to_ids(address_hashes, options)

    where(query, [it], ^address_match_dynamic(address_field, address_ids))
  end

  defp do_where_address_match(query, address_field, address_ids) when is_list(address_ids) do
    where(query, [it], ^address_match_dynamic(address_field, address_ids))
  end

  defp do_where_address_match(query, address_field, address_id) do
    address_ids =
      address_id
      |> List.wrap()
      |> Enum.reject(&is_nil/1)

    do_where_address_match(query, address_field, address_ids)
  end

  defp to_address_hash_match_dynamic(nil), do: dynamic(false)

  defp to_address_hash_match_dynamic(address_id) do
    dynamic([it], it.to_address_id == ^address_id and is_nil(it.created_contract_address_id))
  end

  defp all_address_fields_match_dynamic(nil), do: dynamic(false)

  defp all_address_fields_match_dynamic(address_id) do
    dynamic(
      [it],
      it.to_address_id == ^address_id or it.from_address_id == ^address_id or
        it.created_contract_address_id == ^address_id
    )
  end

  defp address_match_dynamic(_address_field, []), do: dynamic(false)

  defp address_match_dynamic(address_field, address_ids) do
    address_id_field = String.to_existing_atom("#{address_field}_id")

    adjust_address_match_dynamic(address_id_field, address_ids)
  end

  defp adjust_address_match_dynamic(field, [value]), do: dynamic([it], field(it, ^field) == ^value)
  defp adjust_address_match_dynamic(field, values), do: dynamic([it], field(it, ^field) in ^values)

  def where_is_different_from_parent_transaction(query) do
    # The types are parameters on purpose. With literals a generic plan of a named prepared statement matches the
    # partial indexes on `internal_transactions` and may look cheaper than the custom ones, but it's built for an average
    # address: for an address with millions of rows it reads all of them instead of stopping at the limit.
    where(
      query,
      [it],
      (it.type == ^:call and it.index > 0) or it.type != ^:call
    )
  end

  @doc """
  Filters out internal_transactions of blocks or transactions that are flagged as needing fetching
  of internal_transactions
  """
  @spec where_nonpending_operation(Ecto.Query.t() | module()) :: Ecto.Query.t()
  def where_nonpending_operation(query \\ __MODULE__) do
    case PendingOperationsHelper.pending_operations_type() do
      "blocks" ->
        where(
          query,
          [it],
          fragment("(SELECT 1 FROM pending_block_operations WHERE block_number = ? LIMIT 1) IS NULL", it.block_number)
        )

      "transactions" ->
        query
        |> join_transaction_query()
        |> where(
          [transaction: t],
          fragment(
            "(SELECT 1 FROM pending_transaction_operations WHERE transaction_hash = ? LIMIT 1) IS NULL",
            t.hash
          )
        )
    end
  end

  @doc """
  Rejects the internal transactions of the block with the given number that are hidden by
  `where_nonpending_operation/1`, for a list that was fetched without that filter.

  ## Parameters
  - `internal_transactions`: internal transactions of the block
  - `block_number`: the number of the block
  - `options`: the options selecting the repo; they must be the ones the internal transactions were fetched with,
    so that the pending operations are read from the same database

  ## Returns
  - The internal transactions which the lists of internal transactions of the block return: those whose block or
    transaction does not wait for fetching of internal transactions
  """
  @spec reject_pending_operations([t()], non_neg_integer(), [Chain.api?()]) :: [t()]
  def reject_pending_operations(internal_transactions, block_number, options \\ [])

  def reject_pending_operations([], _block_number, _options), do: []

  def reject_pending_operations(internal_transactions, block_number, options) do
    case PendingOperationsHelper.pending_operations_type() do
      "blocks" ->
        block_pending? =
          [block_number]
          |> PendingOperationsHelper.block_number_in_query()
          |> Chain.select_repo(options).exists?()

        if block_pending?, do: [], else: internal_transactions

      # as `where_nonpending_operation/1` joins the transactions, an internal transaction is visible only with a
      # consensus transaction of the block, which has no pending operation
      "transactions" ->
        visible_transaction_indexes =
          Transaction
          |> where([transaction], transaction.block_number == ^block_number and transaction.block_consensus == true)
          |> join(:left, [transaction], pending_operation in PendingTransactionOperation,
            on: pending_operation.transaction_hash == transaction.hash
          )
          |> where([transaction, pending_operation], is_nil(pending_operation.transaction_hash))
          |> select([transaction], transaction.index)
          |> Chain.select_repo(options).all()
          |> MapSet.new()

        Enum.filter(internal_transactions, &MapSet.member?(visible_transaction_indexes, &1.transaction_index))
    end
  end

  @doc """
  `t:Explorer.Chain.InternalTransaction/0`s in `t:Explorer.Chain.Transaction.t/0` with `hash`.

  ## Options

    * `:necessity_by_association` - use to load `t:association/0` as `:required` or `:optional`.  If an association is
      `:required`, and the `t:Explorer.Chain.InternalTransaction.t/0` has no associated record for that association,
      then the `t:Explorer.Chain.InternalTransaction.t/0` will not be included in the list.
    * `:paging_options` - a `t:Explorer.PagingOptions.t/0` used to specify the `:page_size` and
      `:key` (a tuple of the lowest/oldest `{index}`). Results will be the internal transactions older than
      the `index` that is passed.

  """
  @spec all_transaction_to_internal_transactions(Hash.Full.t(), [
          Chain.paging_options() | Chain.necessity_by_association_option() | Chain.api?()
        ]) :: [
          __MODULE__.t()
        ]
  def all_transaction_to_internal_transactions(hash, options \\ []) when is_list(options) do
    necessity_by_association = Keyword.get(options, :necessity_by_association, %{})
    paging_options = Keyword.get(options, :paging_options, @default_paging_options)

    __MODULE__
    |> for_parent_transaction(hash)
    |> Chain.join_associations(necessity_by_association)
    |> where_nonpending_operation()
    |> page_internal_transaction(paging_options)
    |> limit(^paging_options.page_size)
    |> order_by([internal_transaction], asc: internal_transaction.index)
    |> Chain.select_repo(options).all()
    |> preload_error(options)
    |> preload_transaction()
    |> preload_addresses(options)
  end

  @spec transaction_to_internal_transactions(Hash.Full.t(), [
          Chain.paging_options() | Chain.necessity_by_association_option() | Chain.api?()
        ]) ::
          [
            __MODULE__.t()
          ]
  def transaction_to_internal_transactions(hash, options \\ []) when is_list(options) do
    necessity_by_association = Keyword.get(options, :necessity_by_association, %{})
    paging_options = Keyword.get(options, :paging_options, @default_paging_options)
    include_zero_value? = Keyword.get(options, :include_zero_value, true)

    __MODULE__
    |> for_parent_transaction(hash)
    |> Chain.join_associations(necessity_by_association)
    |> where_is_different_from_parent_transaction()
    |> where_nonpending_operation()
    |> include_zero_value(include_zero_value?)
    |> page_internal_transaction(paging_options)
    |> limit(^paging_options.page_size)
    |> order_by([internal_transaction], asc: internal_transaction.index)
    |> preload(:block)
    |> Chain.select_repo(options).all()
    |> preload_error(options)
    |> preload_transaction()
    |> preload_addresses(options)
  end

  @doc """
  Finds the internal transactions of each of the given transactions with one
  query: the same ones `transaction_to_internal_transactions/2` returns for a
  transaction without paging and preloaded associations, including the
  `:include_zero_value` option, except that their `transaction` and `block` are
  the given transactions and their blocks instead of ones loaded again. The
  limit of #{@default_paging_options.page_size} internal transactions, the first
  ones by index, applies to each transaction separately, not to all of them
  together.

  The transactions must have the `:block` association loaded.

  Returns a map from a transaction hash to its internal transactions ordered by
  index.
  """
  @spec transactions_to_internal_transactions([Transaction.t()], [
          Chain.api?() | {:address_preloads, Keyword.t()} | {:include_zero_value, boolean()}
        ]) ::
          %{Hash.Full.t() => [__MODULE__.t()]}
  def transactions_to_internal_transactions([], _options), do: %{}

  def transactions_to_internal_transactions(transactions, options) when is_list(options) do
    include_zero_value? = Keyword.get(options, :include_zero_value, true)
    transactions_by_hash = Map.new(transactions, &{&1.hash, &1})

    transaction_internal_transactions_query =
      __MODULE__
      |> join_transaction_query()
      |> where(as(:transaction).hash == parent_as(:transaction_hashes).hash)
      |> where_is_different_from_parent_transaction()
      |> where_nonpending_operation()
      |> include_zero_value(include_zero_value?)
      |> limit(^@default_paging_options.page_size)
      |> order_by([internal_transaction], asc: internal_transaction.index)
      |> select_merge([transaction: transaction], %{transaction_hash: transaction.hash})

    transactions
    |> Enum.map(& &1.hash)
    |> Chain.transaction_hashes_lateral_query(transaction_internal_transactions_query)
    |> Chain.select_repo(options).all()
    # not by the block number and the index: a reorg may have moved the transactions since they were read
    |> Enum.map(fn internal_transaction ->
      transaction = transactions_by_hash[internal_transaction.transaction_hash]
      %{internal_transaction | transaction: transaction, block: transaction.block}
    end)
    |> preload_error(options)
    |> preload_addresses(options)
    |> Enum.group_by(& &1.transaction_hash)
    |> Map.new(fn {transaction_hash, internal_transactions} ->
      {transaction_hash, Enum.sort_by(internal_transactions, & &1.index)}
    end)
  end

  @spec block_to_internal_transactions(non_neg_integer(), [
          Chain.paging_options() | Chain.necessity_by_association_option() | Chain.api?()
        ]) ::
          [
            __MODULE__.t()
          ]
  def block_to_internal_transactions(block_number, options \\ []) when is_list(options) do
    necessity_by_association = Keyword.get(options, :necessity_by_association, %{})
    paging_options = Keyword.get(options, :paging_options, @default_paging_options)
    type_filter = Keyword.get(options, :type, [])
    call_type_filter = Keyword.get(options, :call_type, [])
    include_zero_value? = Keyword.get(options, :include_zero_value, true)

    __MODULE__
    |> where([internal_transaction], internal_transaction.block_number == ^block_number)
    |> Chain.join_associations(necessity_by_association)
    |> where_is_different_from_parent_transaction()
    |> where_nonpending_operation()
    |> include_zero_value(include_zero_value?)
    |> page_block_internal_transaction(paging_options)
    |> filter_by_type(type_filter, call_type_filter)
    |> filter_by_call_type(call_type_filter)
    |> limit(^paging_options.page_size)
    |> order_by([internal_transaction], asc: internal_transaction.transaction_index, asc: internal_transaction.index)
    |> Chain.select_repo(options).all()
    |> preload_error(options)
    |> preload_transaction()
    |> preload_addresses(options)
  end

  @doc """
  `t:Explorer.Chain.InternalTransaction/0`s from the address with the given `hash`.

  This function excludes any internal transactions in the results where the
  internal transaction has no siblings within the parent transaction.

  ## Options

    * `:direction` - if specified, will filter internal transactions by address type. If `:to` is specified, only
      internal transactions where the "to" address matches will be returned. Likewise, if `:from` is specified, only
      internal transactions where the "from" address matches will be returned. If `:direction` is omitted, internal
      transactions either to or from the address will be returned.
    * `:necessity_by_association` - use to load `t:association/0` as `:required` or `:optional`. If an association is
      `:required`, and the `t:Explorer.Chain.InternalTransaction.t/0` has no associated record for that association,
      then the `t:Explorer.Chain.InternalTransaction.t/0` will not be included in the page `entries`.
    * `:paging_options` - a `t:Explorer.PagingOptions.t/0` used to specify the `:page_size` and
      `:key` (a tuple of the lowest/oldest `{block_number, transaction_index, index}`) and. Results will be the internal
      transactions older than the `block_number`, `transaction index`, and `index` that are passed.

  """
  @spec address_to_internal_transactions(Hash.Address.t(), [paging_options | Chain.necessity_by_association_option()]) ::
          [
            __MODULE__.t()
          ]
  def address_to_internal_transactions(hash, options \\ []) do
    case Keyword.get(options, :paging_options, @default_paging_options) do
      %PagingOptions{key: {0, 0, 0}} -> []
      _ -> fetch_from_db_by_address(hash, options)
    end
  end

  @doc """
  Deduplicates and trims internal transactions based on the page_size specified in paging options.
  """
  @spec deduplicate_and_trim_internal_transactions([__MODULE__.t()], PagingOptions.t()) :: [__MODULE__.t()]
  def deduplicate_and_trim_internal_transactions(internal_transactions, paging_options) do
    internal_transactions
    |> Enum.uniq_by(fn internal_transaction ->
      {internal_transaction.block_number, internal_transaction.transaction_index, internal_transaction.index}
    end)
    |> Enum.take(paging_options.page_size)
  end

  @doc """
  Returns `true` if the internal transactions storage is disabled with `INDEXER_DISABLE_INTERNAL_TRANSACTIONS_STORAGE`.

  Traces are still fetched and processed in this mode: they update the transactions (status, error, created
  contract), the created contracts' code, the coin balances to fetch and the self-destructed contracts. Only the
  internal transactions creating contracts are stored: the nested ones are the source of the creator and of the
  creation bytecode of contracts deployed by other contracts, and the first traces of contract creation transactions
  are listed for their addresses. The rest is fetched on demand from the node (see `present_in_db?/2`), and
  `Explorer.Utility.InternalTransactionsAddressPlaceholder` keeps the blocks to trace for an address.

  Turning the storage back on doesn't restore the internal transactions of the blocks indexed without it: these
  blocks are read from the DB again, where only their contract creations are stored. They have to be refetched,
  e.g. with `Explorer.Chain.Block.full_refetch/1`.
  """
  @spec storage_disabled?() :: boolean()
  def storage_disabled? do
    Application.get_env(:explorer, __MODULE__, [])[:storage_disabled?] == true
  end

  @doc """
    Determines whether the requested internal transactions of the given block number are present in the database.

    When the internal transactions storage is disabled (see `storage_disabled?/0`), they are not stored at all.
    When the DeleteZeroValueInternalTransactions migration is enabled, zero-value calls of blocks older than
    the border_number may have been removed from the database, while the rest of internal transactions is kept.
    This function returns false in these cases, indicating that the data must be fetched on-demand from RPC instead.

    ## Parameters
    - `block_number`: The block number to check, or nil for pending transactions
    - `include_zero_value?`: Whether zero-value calls are requested

    ## Returns
    - `true` if internal transactions are present in the database
    - `false` if internal transactions are not stored or have been deleted and must be fetched on-demand
  """
  @spec present_in_db?(non_neg_integer() | nil, boolean()) :: boolean()
  def present_in_db?(block_number, include_zero_value? \\ true)

  def present_in_db?(nil, _include_zero_value?), do: true

  def present_in_db?(block_number, include_zero_value?) do
    cond do
      storage_disabled?() ->
        false

      not include_zero_value? ->
        true

      Application.get_env(:explorer, DeleteZeroValueInternalTransactions)[:enabled] ->
        border_number = DeleteZeroValueInternalTransactions.border_number()
        is_nil(border_number) or border_number < block_number

      true ->
        true
    end
  end

  @doc """
    Fetches internal transactions from the database for the given address hash with specified options.

    When direction is nil or empty, the function performs a union query across
    all three address roles (to_address, from_address, created_contract_address)
    and deduplicates the results. When direction is specified, it performs a
    single query filtering by the specified address field.

    ## Parameters
    - `hash`: The address hash to query internal transactions for
    - `options`: Keyword list with the following keys:
      - `:necessity_by_association` - associations to preload as required or optional
      - `:direction` - filter by address role (:to, :from, :to_address_hash, :from_address_hash, :created_contract_address_hash, or nil for all)
      - `:from_block` - starting block number for the query range
      - `:to_block` - ending block number for the query range
      - `:paging_options` - pagination options including page_size and key

    ## Returns
    - List of InternalTransaction structs matching the query, with deduplication applied when direction is nil
  """
  @spec fetch_from_db_by_address(Hash.Address.t(), Keyword.t()) :: [__MODULE__.t()]
  def fetch_from_db_by_address(hash, options) do
    necessity_by_association = Keyword.get(options, :necessity_by_association, %{})
    direction = Keyword.get(options, :direction)
    timeout = Keyword.get(options, :timeout)
    include_zero_value? = Keyword.get(options, :include_zero_value, true)

    from_block = Chain.from_block(options)
    to_block = Chain.to_block(options)

    paging_options = Keyword.get(options, :paging_options, @default_paging_options)

    if direction == nil || direction == "" do
      query_to_address_hash_wrapped =
        __MODULE__
        |> where_nonpending_operation()
        |> where_address_fields_match(hash, :to, options)
        |> BlockReaderGeneral.where_block_number_in_period(from_block, to_block)
        |> where_is_different_from_parent_transaction()
        |> include_zero_value(include_zero_value?)
        |> common_where_limit_order(paging_options)
        |> Chain.wrapped_union_subquery()

      query_from_address_hash_wrapped =
        __MODULE__
        |> where_nonpending_operation()
        |> where_address_fields_match(hash, :from_address_hash, options)
        |> BlockReaderGeneral.where_block_number_in_period(from_block, to_block)
        |> where_is_different_from_parent_transaction()
        |> include_zero_value(include_zero_value?)
        |> common_where_limit_order(paging_options)
        |> Chain.wrapped_union_subquery()

      query_to_address_hash_wrapped
      |> union_all(^query_from_address_hash_wrapped)
      |> Chain.wrapped_union_subquery()
      |> common_where_and_order(paging_options)
      |> preload(:block)
      |> Chain.join_associations(necessity_by_association)
      |> Chain.select_repo(options).all(Helper.maybe_timeout(timeout))
      |> deduplicate_and_trim_internal_transactions(paging_options)
      |> preload_error(options)
      |> preload_transaction()
      |> preload_addresses(options)
    else
      __MODULE__
      |> where_nonpending_operation()
      |> where_address_fields_match(hash, direction, options)
      |> BlockReaderGeneral.where_block_number_in_period(from_block, to_block)
      |> where_is_different_from_parent_transaction()
      |> include_zero_value(include_zero_value?)
      |> common_where_limit_order(paging_options)
      |> preload(:block)
      |> Chain.join_associations(necessity_by_association)
      |> Chain.select_repo(options).all(Helper.maybe_timeout(timeout))
      |> preload_error(options)
      |> preload_transaction()
      |> preload_addresses(options)
    end
  end

  @doc """
  Joins the parent transaction to an internal transaction query by
  `block_number` and `transaction_index`.

  The join uses an inner join against `Explorer.Chain.Transaction` and matches
  each internal transaction with its parent transaction where:
  - `internal_transactions.block_number == transactions.block_number`
  - `internal_transactions.transaction_index == transactions.index`
  - `transactions.block_consensus == true`

  The joined binding is added under the named binding `:transaction`. If the
  query already contains that named binding, it is reused and no duplicate join
  is added.

  ## Parameters
  - `query`: The Ecto query to join the parent transaction into

  ## Returns
  - Query with named `:transaction` binding available for further filtering,
    selection, or preloading
  """
  @spec join_transaction_query(Ecto.Query.t() | module()) :: Ecto.Query.t()
  def join_transaction_query(query) do
    with_named_binding(query, :transaction, fn query, binding ->
      join(query, :inner, [it], t in Transaction,
        on: it.block_number == t.block_number and it.transaction_index == t.index and t.block_consensus == true,
        as: ^binding
      )
    end)
  end

  @doc """
  Joins an internal transaction query with the address mapping and resolved
  address for the given address field.

  This helper supports both migrated and partially migrated data:

  - it first left joins the `AddressIdToAddressHash` mapping using the
    corresponding `*_address_id` field
  - it then left joins `Explorer.Chain.Address` using the mapped hash
  - if no mapping is found, it falls back to joining by the legacy
    `*_address_hash` field

  This allows downstream query code to reference the joined address through
  `as/1`, for example `as(:created_contract_address).hash`.

  ## Parameters

    - `query`: The base query to extend
    - `address_field`: The logical address field to join. Expected values
      include `:from_address`, `:to_address`, or `:created_contract_address`

  ## Returns

    An `Ecto.Query.t/0` with the mapping and address joins added.
  """
  @spec join_address_query(Ecto.Query.t() | module(), :from_address | :to_address | :created_contract_address, atom()) ::
          Ecto.Query.t()
  def join_address_query(query, address_field, join_type \\ :left) do
    mapping_binding = String.to_existing_atom("#{address_field}_mapping")
    address_binding = address_field
    address_id_field = String.to_existing_atom("#{address_field}_id")

    query
    |> with_named_binding(mapping_binding, fn query, binding ->
      join(query, join_type, [it], m in AddressIdToAddressHash,
        as: ^binding,
        on: field(it, ^address_id_field) == m.address_id
      )
    end)
    |> with_named_binding(address_binding, fn query, binding ->
      join(query, join_type, [it], a in Address,
        as: ^binding,
        on: a.hash == as(^mapping_binding).address_hash
      )
    end)
  end

  @doc """
  Joins an internal transaction query with the address mapping table for the
  given address field.

  The helper joins `Explorer.Chain.AddressIdToAddressHash` using the
  corresponding `*_address_id` field and exposes the join under the named
  binding `:"address_field_mapping"`.

  This is useful when callers need access to the resolved mapping row, while the
  main address filtering logic can stay on `internal_transactions.*_address_id`
  with a fallback to the legacy `*_address_hash` fields.

  ## Parameters

    - `query`: The base query to extend
    - `address_field`: The logical address field to join. Expected values
      include `:from_address`, `:to_address`, or `:created_contract_address`
    - `join_type`: Ecto join type, defaults to `:left`

  ## Returns

    An `Ecto.Query.t/0` with the mapping join added.
  """
  @spec join_address_mapping_query(
          Ecto.Query.t() | module(),
          :from_address | :to_address | :created_contract_address,
          atom()
        ) ::
          Ecto.Query.t()
  def join_address_mapping_query(query, address_field, join_type \\ :left) do
    mapping_binding = String.to_existing_atom("#{address_field}_mapping")
    address_id_field = String.to_existing_atom("#{address_field}_id")

    with_named_binding(query, mapping_binding, fn query, binding ->
      join(query, join_type, [it], m in AddressIdToAddressHash,
        as: ^binding,
        on: field(it, ^address_id_field) == m.address_id
      )
    end)
  end

  defp common_where_limit_order(query, paging_options) do
    query
    |> common_where_and_order(paging_options)
    |> limit(^paging_options.page_size)
  end

  defp common_where_and_order(query, paging_options) do
    query
    |> page_internal_transaction(paging_options, %{index_internal_transaction_desc_order: true})
    |> order_by(
      [it],
      desc: it.block_number,
      desc: it.transaction_index,
      desc: it.index
    )
  end

  defp page_internal_transaction(_, _, _ \\ %{index_internal_transaction_desc_order: false})

  defp page_internal_transaction(query, %PagingOptions{key: nil}, _), do: query

  defp page_internal_transaction(query, %PagingOptions{key: {block_number, transaction_index, index}}, %{
         index_internal_transaction_desc_order: desc_order
       }) do
    hardcoded_where_for_page_internal_transaction(query, block_number, transaction_index, index, desc_order)
  end

  defp page_internal_transaction(query, %PagingOptions{key: {0}}, %{index_internal_transaction_desc_order: desc_order}) do
    if desc_order do
      query
    else
      where(query, [internal_transaction], internal_transaction.index > 0)
    end
  end

  defp page_internal_transaction(query, %PagingOptions{key: {index}}, %{
         index_internal_transaction_desc_order: desc_order
       }) do
    if desc_order do
      where(query, [internal_transaction], internal_transaction.index < ^index)
    else
      where(query, [internal_transaction], internal_transaction.index > ^index)
    end
  end

  defp hardcoded_where_for_page_internal_transaction(query, 0, 0, index, false),
    do:
      where(
        query,
        [internal_transaction],
        internal_transaction.block_number == 0 and
          internal_transaction.transaction_index == 0 and internal_transaction.index > ^index
      )

  defp hardcoded_where_for_page_internal_transaction(query, block_number, 0, index, false),
    do:
      where(
        query,
        [internal_transaction],
        internal_transaction.block_number < ^block_number or
          (internal_transaction.block_number == ^block_number and
             internal_transaction.transaction_index == 0 and internal_transaction.index > ^index)
      )

  defp hardcoded_where_for_page_internal_transaction(query, block_number, transaction_index, index, false),
    do:
      where(
        query,
        [internal_transaction],
        internal_transaction.block_number < ^block_number or
          (internal_transaction.block_number == ^block_number and
             internal_transaction.transaction_index < ^transaction_index) or
          (internal_transaction.block_number == ^block_number and
             internal_transaction.transaction_index == ^transaction_index and internal_transaction.index > ^index)
      )

  defp hardcoded_where_for_page_internal_transaction(query, 0, 0, index, true),
    do:
      where(
        query,
        [internal_transaction],
        internal_transaction.block_number == 0 and
          internal_transaction.transaction_index == 0 and internal_transaction.index < ^index
      )

  defp hardcoded_where_for_page_internal_transaction(query, block_number, 0, 0, true),
    do:
      where(
        query,
        [internal_transaction],
        internal_transaction.block_number < ^block_number
      )

  defp hardcoded_where_for_page_internal_transaction(query, block_number, 0, index, true),
    do:
      where(
        query,
        [internal_transaction],
        internal_transaction.block_number < ^block_number or
          (internal_transaction.block_number == ^block_number and
             internal_transaction.transaction_index == 0 and internal_transaction.index < ^index)
      )

  defp hardcoded_where_for_page_internal_transaction(query, block_number, transaction_index, 0, true),
    do:
      where(
        query,
        [internal_transaction],
        internal_transaction.block_number < ^block_number or
          (internal_transaction.block_number == ^block_number and
             internal_transaction.transaction_index < ^transaction_index)
      )

  defp hardcoded_where_for_page_internal_transaction(query, block_number, transaction_index, index, true),
    do:
      where(
        query,
        [internal_transaction],
        internal_transaction.block_number < ^block_number or
          (internal_transaction.block_number == ^block_number and
             internal_transaction.transaction_index < ^transaction_index) or
          (internal_transaction.block_number == ^block_number and
             internal_transaction.transaction_index == ^transaction_index and internal_transaction.index < ^index)
      )

  defp for_parent_transaction(query, %Hash{byte_count: unquote(Hash.Full.byte_count())} = hash) do
    query
    |> join_transaction_query()
    |> where(as(:transaction).hash == ^hash)
  end

  # filter by `type` is automatically ignored if `call_type_filter` is not empty,
  # as applying both filter simultaneously have no sense
  defp filter_by_type(query, _, [_ | _]), do: query
  defp filter_by_type(query, [], _), do: query

  defp filter_by_type(query, types, _) do
    query
    |> where([internal_transaction], internal_transaction.type in ^types)
  end

  defp filter_by_call_type(query, []), do: query

  defp filter_by_call_type(query, call_types) do
    query
    |> where(
      [internal_transaction],
      internal_transaction.call_type_enum in ^call_types or internal_transaction.call_type in ^call_types
    )
  end

  @doc """
  Returns the ordered paginated list of internal transactions (consensus blocks only) from the DB with address, block preloads

  ## Options
    * `:exclude_origin_internal_transaction` - when `true`, filters out the origin sender transaction (index 0 with type :call)
    * `:paging_options` - a `t:Explorer.PagingOptions.t/0` for pagination
    * `:transaction_hash` - optional transaction hash to filter by
    * `:api?` - whether this is an API request
  """
  @spec fetch([paging_options | api?]) :: []
  def fetch(options) do
    paging_options = Keyword.get(options, :paging_options, @default_paging_options)
    exclude_zero_index_internal_transaction = Keyword.get(options, :exclude_origin_internal_transaction, false)
    include_zero_value? = Keyword.get(options, :include_zero_value, true)

    case paging_options do
      %PagingOptions{key: {0, 0}} ->
        []

      _ ->
        preload_options =
          Keyword.merge(options,
            address_preloads: [
              from_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()],
              to_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()],
              created_contract_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()]
            ]
          )

        __MODULE__
        |> where_nonpending_operation()
        |> maybe_filter_origin_transaction(exclude_zero_index_internal_transaction)
        |> include_zero_value(include_zero_value?)
        |> page_internal_transaction(paging_options, %{index_internal_transaction_desc_order: true})
        |> where_internal_transactions_by_transaction_hash(Keyword.get(options, :transaction_hash))
        |> order_by([internal_transaction],
          desc: internal_transaction.block_number,
          desc: internal_transaction.transaction_index,
          desc: internal_transaction.index
        )
        |> limit(^paging_options.page_size)
        |> preload(:block)
        |> Chain.select_repo(options).all()
        |> preload_error(options)
        |> preload_transaction()
        |> preload_addresses(preload_options)
    end
  end

  defp page_block_internal_transaction(query, %PagingOptions{key: %{transaction_index: transaction_index, index: index}}) do
    query
    |> where(
      [internal_transaction],
      (internal_transaction.transaction_index == ^transaction_index and internal_transaction.index > ^index) or
        internal_transaction.transaction_index > ^transaction_index
    )
  end

  defp page_block_internal_transaction(query, _), do: query

  def internal_transaction_to_block_paging_options(%__MODULE__{transaction_index: transaction_index, index: index}) do
    %{"transaction_index" => transaction_index, "index" => index}
  end

  defp where_internal_transactions_by_transaction_hash(query, nil), do: query

  defp where_internal_transactions_by_transaction_hash(query, transaction_hash) do
    query
    |> join_transaction_query()
    |> where(as(:transaction).hash == ^transaction_hash)
  end

  defp maybe_filter_origin_transaction(query, true), do: where_is_different_from_parent_transaction(query)
  defp maybe_filter_origin_transaction(query, false), do: query

  @doc """
  Conditionally filters internal transactions to include or exclude zero-value transfers.

  When `include_zero` is `true`, the query remains unchanged and will return all
  internal transactions regardless of their value. When `include_zero` is `false`,
  the query is modified to exclude internal transactions where the transferred
  value is zero, returning only transactions with positive Wei values.

  ## Parameters
  - `query`: An Ecto query for internal transactions
  - `include_zero`: Whether to include zero-value internal transactions

  ## Returns
  - Modified Ecto query that either includes or excludes zero-value transfers
  """
  @spec include_zero_value(Ecto.Query.t(), boolean()) :: Ecto.Query.t()
  def include_zero_value(query, true), do: query

  def include_zero_value(query, false) do
    # The condition repeats the predicate of the `internal_transactions_to_address_id_nonzero_partial_index` index, keep
    # them in sync. The zero is a literal, as in the predicate. It's written as a fragment, since Ecto can't dump an
    # integer literal to `Explorer.Chain.Wei`.
    where(
      query,
      [internal_transaction],
      (internal_transaction.type == :call and internal_transaction.value > fragment("0")) or
        internal_transaction.type != :call
    )
  end

  @doc """
  Builds an `Ecto.Query` to fetch internal transactions by {block_number, transaction_index} pairs
  """
  @spec by_block_number_transaction_index_query([{non_neg_integer(), non_neg_integer()}]) :: Ecto.Query.t()
  def by_block_number_transaction_index_query(block_number_transaction_index_pairs) do
    from(
      t in __MODULE__,
      where: ^QueryHelper.tuple_in([:block_number, :transaction_index], block_number_transaction_index_pairs)
    )
  end

  @doc """
  Fetches and formats the first internal transaction trace for the given transaction parameters from the EthereumJSONRPC.

  This function retrieves the first trace by delegating to
  EthereumJSONRPC.fetch_first_trace and then formats the result into a
  structure suitable for insertion into the database, including type
  conversions and block index calculation.

  ## Parameters
  - `transactions_params`: List of transaction parameter maps containing
    block_hash, block_number, hash_data, and transaction_index
  - `json_rpc_named_arguments`: Named arguments for the JSON RPC call

  ## Returns
  - `{:ok, [formatted_trace]}` if the trace is successfully fetched and
    formatted
  - `{:error, reason}` if there's an error fetching the trace
  - `:ignore` if the trace should be ignored
  """
  @spec fetch_first_trace(list(map()), keyword()) :: {:ok, [map()]} | {:error, term()} | :ignore
  def fetch_first_trace(transactions_params, json_rpc_named_arguments) do
    case EthereumJSONRPC.fetch_first_trace(transactions_params, json_rpc_named_arguments) do
      {:ok, [%{first_trace: first_trace, block_hash: block_hash, block_number: block_number}]} ->
        format_transaction_first_trace(first_trace, block_hash, block_number)

      {:error, error} ->
        {:error, error}

      :ignore ->
        :ignore
    end
  end

  defp format_transaction_first_trace(first_trace, block_hash, block_number) do
    {:ok, to_address_hash} =
      if Map.has_key?(first_trace, :to_address_hash) do
        Chain.string_to_address_hash(first_trace.to_address_hash)
      else
        {:ok, nil}
      end

    {:ok, from_address_hash} = Chain.string_to_address_hash(first_trace.from_address_hash)

    {:ok, created_contract_address_hash} =
      if Map.has_key?(first_trace, :created_contract_address_hash) do
        Chain.string_to_address_hash(first_trace.created_contract_address_hash)
      else
        {:ok, nil}
      end

    {:ok, transaction_hash} = Chain.string_to_full_hash(first_trace.transaction_hash)

    {:ok, call_type} =
      if Map.has_key?(first_trace, :call_type) do
        CallType.load(first_trace.call_type)
      else
        {:ok, nil}
      end

    {:ok, type} = Type.load(first_trace.type)

    {:ok, input} =
      if Map.has_key?(first_trace, :input) do
        Data.cast(first_trace.input)
      else
        {:ok, nil}
      end

    {:ok, output} =
      if Map.has_key?(first_trace, :output) do
        Data.cast(first_trace.output)
      else
        {:ok, nil}
      end

    {:ok, created_contract_code} =
      if Map.has_key?(first_trace, :created_contract_code) do
        Data.cast(first_trace.created_contract_code)
      else
        {:ok, nil}
      end

    {:ok, init} =
      if Map.has_key?(first_trace, :init) do
        Data.cast(first_trace.init)
      else
        {:ok, nil}
      end

    value =
      if is_nil(first_trace.value), do: %Wei{value: Decimal.new("0")}, else: %Wei{value: Decimal.new(first_trace.value)}

    first_trace_formatted =
      first_trace
      |> Map.merge(%{
        block_hash: block_hash,
        block_number: block_number,
        call_type: call_type,
        to_address_hash: to_address_hash,
        created_contract_address_hash: created_contract_address_hash,
        from_address_hash: from_address_hash,
        input: input,
        output: output,
        created_contract_code: created_contract_code,
        init: init,
        transaction_hash: transaction_hash,
        type: type,
        value: value
      })

    {:ok, [first_trace_formatted]}
  end

  @doc """
  Finds internal transactions by {block_number, transaction_index} pairs
  """
  @spec get_by_block_number_transaction_index([{non_neg_integer(), non_neg_integer()}]) :: [__MODULE__.t()]
  def get_by_block_number_transaction_index(block_number_transaction_index_pairs) do
    block_number_transaction_index_pairs
    |> by_block_number_transaction_index_query()
    |> Repo.all()
  end

  @spec call_type(map()) :: atom() | nil
  def call_type(%{call_type: call_type, call_type_enum: call_type_enum}) do
    if BackgroundMigrations.get_empty_internal_transactions_data_finished() do
      call_type_enum
    else
      call_type_enum || call_type
    end
  end

  @doc """
  Fills internal transaction `error` field based on `error_id`
  """
  @spec preload_error(__MODULE__.t() | [__MODULE__.t()], Keyword.t()) :: __MODULE__.t() | [__MODULE__.t()]
  def preload_error(internal_transactions, options \\ [api?: true])

  def preload_error(internal_transactions, options) when is_list(internal_transactions) do
    error_ids =
      internal_transactions
      |> Enum.map(& &1.error_id)
      |> Enum.uniq()
      |> Enum.reject(&is_nil/1)

    error_id_to_error_map =
      if error_ids == [] do
        %{}
      else
        TransactionError
        |> where([te], te.id in ^error_ids)
        |> select([te], {te.id, te.message})
        |> Chain.select_repo(options).all()
        |> Map.new()
      end

    Enum.map(internal_transactions, &Map.put(&1, :error, Map.get(&1, :error) || error_id_to_error_map[&1.error_id]))
  end

  def preload_error(internal_transaction, options) do
    [internal_transaction]
    |> preload_error(options)
    |> List.first()
  end

  @doc """
  Preloads parent transactions for internal transaction records.

  When a list of internal transactions is provided and `transactions` is `nil`,
  the function fetches the corresponding parent transactions by
  `{block_number, transaction_index}` and attaches each transaction to the
  `:transaction` field of the matching internal transaction.

  It also ensures that `:transaction_hash` is populated from the loaded parent
  transaction when available, while preserving the existing value if no parent
  transaction is found.

  ## Parameters
  - `internal_transactions`: A single internal transaction, a list of internal
    transactions, or `nil`
  - `repo`: The repo used to fetch parent transactions when they are not passed
    explicitly
  - `transactions`: Optional preloaded parent transactions to reuse instead of
    querying the database

  ## Returns
  - `nil` when `internal_transactions` is `nil`
  - A list of internal transactions with the `:transaction` field populated
  - A single internal transaction with the `:transaction` field populated
  """
  @spec preload_transaction(__MODULE__.t() | [__MODULE__.t()] | nil, module() | nil, [Transaction.t()] | nil) ::
          __MODULE__.t() | [__MODULE__.t()] | nil
  def preload_transaction(internal_transactions, repo \\ nil, transactions \\ nil)

  def preload_transaction(nil, _repo, _transactions), do: nil

  def preload_transaction(internal_transactions, repo, existing_transactions) when is_list(internal_transactions) do
    repo = repo || Repo.replica()

    transactions =
      case existing_transactions do
        nil ->
          internal_transactions
          |> Enum.map(&{&1.block_number, &1.transaction_index})
          |> Transaction.by_block_number_index_query()
          |> repo.all()

        transactions ->
          transactions
      end

    block_number_index_to_transaction_map = Map.new(transactions, &{{&1.block_number, &1.index}, &1})

    Enum.map(internal_transactions, fn it ->
      transaction = block_number_index_to_transaction_map[{it.block_number, it.transaction_index}]

      Map.merge(it, %{
        transaction: transaction,
        transaction_hash: (transaction && transaction.hash) || it.transaction_hash
      })
    end)
  end

  def preload_transaction(internal_transaction, repo, transactions) do
    [internal_transaction]
    |> preload_transaction(repo, transactions)
    |> List.first()
  end

  @default_address_preloads [from_address: [], to_address: [], created_contract_address: []]

  @doc """
  Preloads address associations for the given internal transaction or list of
  internal transactions.

  After preloading, the function normalizes the result so that
  `:from_address`, `:to_address`, and `:created_contract_address` are populated
  consistently, and the corresponding `*_address_hash` fields are aligned with
  the resolved addresses.

  ## Parameters

    - `internal_transactions`: An `Explorer.Chain.InternalTransaction.t/0`, a
      list of internal transactions, `[]`, or `nil`
    - `options`: Keyword options. Supports `:address_preloads` to specify nested
      preloads for `:from_address`, `:to_address`, and
      `:created_contract_address`
    - `repo`: The repo module used for preloading. When omitted, it is resolved
      via `Explorer.Chain.select_repo/1`

  ## Returns

    - A list of internal transactions with addresses preloaded when the input is
      a list
    - A single internal transaction with addresses preloaded when the input is a
      single struct
  """
  @spec preload_addresses([__MODULE__.t()] | __MODULE__.t() | nil, Keyword.t(), module() | nil) ::
          [__MODULE__.t()] | __MODULE__.t() | nil
  def preload_addresses(internal_transactions, options \\ [], repo \\ nil)

  def preload_addresses([], _options, _repo), do: []
  def preload_addresses(nil, _options, _repo), do: nil

  def preload_addresses(internal_transactions, options, repo) when is_list(internal_transactions) do
    preloads = Keyword.merge(@default_address_preloads, Keyword.get(options, :address_preloads, []))
    repo = repo || Chain.select_repo(options)

    internal_transactions
    |> repo.preload(preloads)
    |> Enum.map(fn internal_transaction ->
      Enum.reduce(
        [
          {:from_address_hash, :from_address},
          {:to_address_hash, :to_address},
          {:created_contract_address_hash, :created_contract_address}
        ],
        internal_transaction,
        fn {hash_field, address_field}, acc ->
          corresponding_address = Map.get(acc, address_field)
          Map.put(acc, hash_field, Map.get(acc, hash_field) || (corresponding_address && corresponding_address.hash))
        end
      )
    end)
  end

  def preload_addresses(internal_transaction, options, repo) do
    [internal_transaction]
    |> preload_addresses(options, repo)
    |> List.first()
  end
end
