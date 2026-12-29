# SPDX-License-Identifier: LicenseRef-Blockscout
if Application.compile_env(:explorer, :chain_type) !== :zksync do
  defmodule Explorer.SmartContract.Vyper.PublisherTest do
    # not async: the setup changes the global config and switches Mox to the global mode
    use ExUnit.Case, async: false

    use Explorer.DataCase

    import Mox, only: [set_mox_global: 1]

    doctest Explorer.SmartContract.Vyper.Publisher

    @moduletag timeout: :infinity

    alias Explorer.Chain.{SmartContract}
    alias Explorer.{Factory, TestHelper}
    alias Explorer.SmartContract.Vyper.Publisher

    setup :set_mox_global

    setup do
      configuration = Application.get_env(:explorer, Explorer.SmartContract.RustVerifierInterfaceBehaviour)
      Application.put_env(:explorer, Explorer.SmartContract.RustVerifierInterfaceBehaviour, enabled: false)
      TestHelper.stub_vyper_releases_request()

      on_exit(fn ->
        Application.put_env(:explorer, Explorer.SmartContract.RustVerifierInterfaceBehaviour, configuration)
      end)
    end

    describe "publish/2" do
      test "with valid data creates a smart_contract" do
        contract_code_info = Factory.contract_code_info_vyper()

        contract_address = insert(:contract_address, contract_code: contract_code_info.bytecode)

        :transaction
        |> insert(created_contract_address_hash: contract_address.hash, input: contract_code_info.tx_input)
        |> with_block(status: :ok)

        valid_attrs = %{
          "contract_source_code" => contract_code_info.source_code,
          "compiler_version" => contract_code_info.version,
          "name" => contract_code_info.name
        }

        response = Publisher.publish(contract_address.hash, valid_attrs)
        assert {:ok, %SmartContract{} = smart_contract} = response

        assert smart_contract.address_hash == contract_address.hash
        assert smart_contract.name == valid_attrs["name"]
        assert smart_contract.compiler_version == valid_attrs["compiler_version"]
        assert smart_contract.contract_source_code == valid_attrs["contract_source_code"]
        assert is_nil(smart_contract.constructor_arguments)
        assert smart_contract.abi == contract_code_info.abi
      end

      test "allows to re-verify vyper contracts" do
        contract_code_info = Factory.contract_code_info_vyper()

        contract_address = insert(:contract_address, contract_code: contract_code_info.bytecode)

        :transaction
        |> insert(created_contract_address_hash: contract_address.hash, input: contract_code_info.tx_input)
        |> with_block(status: :ok)

        valid_attrs = %{
          "contract_source_code" => contract_code_info.source_code,
          "compiler_version" => contract_code_info.version,
          "name" => contract_code_info.name
        }

        response = Publisher.publish(contract_address.hash, valid_attrs)
        assert {:ok, %SmartContract{}} = response

        updated_name = "AnotherContractName"

        valid_attrs =
          valid_attrs
          |> Map.put("name", updated_name)

        response = Publisher.publish(contract_address.hash, valid_attrs)
        assert {:ok, %SmartContract{} = smart_contract} = response

        assert smart_contract.name == valid_attrs["name"]
      end
    end

    describe "publish_smart_contract/4" do
      test "stores bare hex constructor arguments with 0x prefix" do
        contract_code_info = Factory.contract_code_info_vyper()

        contract_address = insert(:contract_address, contract_code: contract_code_info.bytecode)

        constructor_arguments =
          [42]
          |> ABI.TypeEncoder.encode([{:uint, 256}])
          |> Base.encode16(case: :lower)

        params = %{
          "contract_source_code" => contract_code_info.source_code,
          "compiler_version" => contract_code_info.version,
          "name" => contract_code_info.name,
          "constructor_arguments" => constructor_arguments
        }

        assert {:ok, %SmartContract{} = smart_contract} =
                 Publisher.publish_smart_contract(contract_address.hash, params, contract_code_info.abi, false)

        assert to_string(smart_contract.constructor_arguments) == "0x" <> constructor_arguments
      end
    end
  end
end
