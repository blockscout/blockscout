# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Block.Reward do
  @moduledoc """
  Represents the total reward given to an address in a block.
  """

  use Explorer.Schema

  alias Explorer.Application.Constants
  alias Explorer.Chain
  alias Explorer.Chain.{Address, Block, Hash, Validator, Wei}
  alias Explorer.Chain.Block.Reward.AddressType
  alias Explorer.Chain.Fetcher.FetchValidatorInfoOnDemand
  alias Explorer.Chain.SmartContract
  alias Explorer.SmartContract.Reader

  @required_attrs ~w(address_hash address_type block_hash reward)a

  @get_payout_by_mining_abi %{
    "type" => "function",
    "stateMutability" => "view",
    "payable" => false,
    "outputs" => [%{"type" => "address", "name" => ""}],
    "name" => "getPayoutByMining",
    "inputs" => [%{"type" => "address", "name" => ""}],
    "constant" => true
  }

  @is_validator_abi %{
    "type" => "function",
    "stateMutability" => "view",
    "payable" => false,
    "outputs" => [%{"type" => "bool", "name" => ""}],
    "name" => "isValidator",
    "inputs" => [%{"type" => "address", "name" => ""}],
    "constant" => true
  }

  @typedoc """
  The validation reward given related to a block.

  * `:address_hash` - Hash of address who received the reward
  * `:address_type` - Type of the address_hash, either emission_funds, uncle or validator
  * `:block_hash` - Hash of the validated block
  * `:reward` - Total block reward
  """
  @primary_key false
  typed_schema "block_rewards" do
    field(:address_type, AddressType, null: false)
    field(:reward, Wei, null: false)

    belongs_to(
      :address,
      Address,
      foreign_key: :address_hash,
      references: :hash,
      type: Hash.Address,
      null: false
    )

    belongs_to(
      :block,
      Block,
      foreign_key: :block_hash,
      references: :hash,
      type: Hash.Full,
      null: false
    )

    timestamps()
  end

  def changeset(%__MODULE__{} = reward, attrs) do
    reward
    |> cast(attrs, @required_attrs)
    |> validate_required(@required_attrs)
  end

  defp validator?(mining_key) do
    validators_contract_address =
      Application.get_env(:explorer, Explorer.Chain.Block.Reward, %{})[:validators_contract_address]

    if validators_contract_address do
      # facd743b=keccak256(isValidator(address))
      is_validator_params = %{"facd743b" => [mining_key.bytes]}

      call_contract(validators_contract_address, @is_validator_abi, is_validator_params)
    else
      nil
    end
  end

  def get_validator_payout_key_by_mining_from_db(mining_key, options \\ []) do
    contract_address_from_db = Constants.get_keys_manager_contract_address(options)

    contract_address_from_env =
      Application.get_env(:explorer, Explorer.Chain.Block.Reward, %{})[:keys_manager_contract_address]

    cond do
      is_nil(contract_address_from_env) ->
        %{is_validator: nil, payout_key: mining_key}

      is_nil(contract_address_from_db) ->
        FetchValidatorInfoOnDemand.trigger_fetch(mining_key)
        %{is_validator: nil, payout_key: mining_key}

      contract_address_from_db.value |> String.downcase() == contract_address_from_env |> String.downcase() ->
        FetchValidatorInfoOnDemand.trigger_fetch(mining_key)
        validator = Validator.get_validator_by_address_hash(mining_key, options)
        is_validator = validator && validator.is_validator

        with {:is_validator, true} <- {:is_validator, is_validator},
             false <- is_nil(validator.payout_key_hash) do
          %{is_validator: is_validator, payout_key: validator.payout_key_hash}
        else
          _ ->
            %{is_validator: is_validator, payout_key: mining_key}
        end

      true ->
        FetchValidatorInfoOnDemand.trigger_fetch(mining_key)
        %{is_validator: nil, payout_key: mining_key}
    end
  end

  def get_validator_payout_key_by_mining(mining_key) do
    is_validator = validator?(mining_key)

    if is_validator do
      keys_manager_contract_address =
        Application.get_env(:explorer, Explorer.Chain.Block.Reward, %{})[:keys_manager_contract_address]

      if keys_manager_contract_address do
        payout_key = get_payout_key(keys_manager_contract_address, mining_key)

        %{is_validator: is_validator, payout_key: payout_key}
      else
        %{is_validator: is_validator, payout_key: mining_key}
      end
    else
      %{is_validator: is_validator, payout_key: mining_key}
    end
  end

  defp get_payout_key(keys_manager_contract_address, mining_key) do
    if keys_manager_contract_address do
      # 7cded930=keccak256(getPayoutByMining(address))
      get_payout_by_mining_params = %{"7cded930" => [mining_key.bytes]}

      payout_key_hash =
        call_contract(keys_manager_contract_address, @get_payout_by_mining_abi, get_payout_by_mining_params)

      if payout_key_hash == SmartContract.burn_address_hash_string() do
        mining_key
      else
        choose_key(payout_key_hash, mining_key)
      end
    else
      mining_key
    end
  end

  defp choose_key(payout_key_hash, mining_key) do
    case Chain.string_to_address_hash(payout_key_hash) do
      {:ok, payout_key} ->
        payout_key

      _ ->
        mining_key
    end
  end

  defp call_contract(address, abi, params) do
    abi = [abi]

    method_id =
      params
      |> Enum.map(fn {key, _value} -> key end)
      |> List.first()

    case Reader.query_contract(address, abi, params, false) do
      %{^method_id => {:ok, [result]}} -> result
      _ -> SmartContract.burn_address_hash_string()
    end
  end
end
