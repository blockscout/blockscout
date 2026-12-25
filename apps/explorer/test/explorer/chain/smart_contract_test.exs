# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.SmartContractTest do
  use Explorer.DataCase, async: false

  import ExUnit.CaptureLog
  import Mock
  import Mox
  alias Explorer.Chain.{Address, SmartContract, SmartContractAdditionalSource}
  alias Explorer.Chain.SmartContract.VerificationStatus
  alias Explorer.SmartContract.Helper

  doctest Explorer.Chain.SmartContract

  defmodule StaleLookup do
    @moduledoc false
    # still sees the contract as partially verified
    def one(query), do: query |> Repo.one() |> Map.put(:partially_verified, true)
  end

  setup :verify_on_exit!
  setup :set_mox_global

  describe "create_smart_contract/1" do
    setup do
      smart_contract_bytecode =
        "0x608060405234801561001057600080fd5b5060df8061001f6000396000f3006080604052600436106049576000357c0100000000000000000000000000000000000000000000000000000000900463ffffffff16806360fe47b114604e5780636d4ce63c146078575b600080fd5b348015605957600080fd5b5060766004803603810190808035906020019092919050505060a0565b005b348015608357600080fd5b50608a60aa565b6040518082815260200191505060405180910390f35b8060008190555050565b600080549050905600a165627a7a7230582040d82a7379b1ee1632ad4d8a239954fd940277b25628ead95259a85c5eddb2120029"

      created_contract_address =
        insert(
          :address,
          hash: "0x0f95fa9bc0383e699325f2658d04e8d96d87b90c",
          contract_code: smart_contract_bytecode
        )

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(
        :internal_transaction_create,
        transaction: transaction,
        index: 0,
        created_contract_address: created_contract_address,
        created_contract_code: smart_contract_bytecode,
        block_number: transaction.block_number,
        transaction_index: transaction.index
      )

      valid_attrs = %{
        address_hash: "0x0f95fa9bc0383e699325f2658d04e8d96d87b90c",
        name: "SimpleStorage",
        compiler_version: "0.4.23",
        optimization: false,
        contract_source_code:
          "pragma solidity ^0.4.23; contract SimpleStorage {uint storedData; function set(uint x) public {storedData = x; } function get() public constant returns (uint) {return storedData; } }",
        abi: [
          %{
            "constant" => false,
            "inputs" => [%{"name" => "x", "type" => "uint256"}],
            "name" => "set",
            "outputs" => [],
            "payable" => false,
            "stateMutability" => "nonpayable",
            "type" => "function"
          },
          %{
            "constant" => true,
            "inputs" => [],
            "name" => "get",
            "outputs" => [%{"name" => "", "type" => "uint256"}],
            "payable" => false,
            "stateMutability" => "view",
            "type" => "function"
          }
        ]
      }

      {:ok, valid_attrs: valid_attrs, address: created_contract_address}
    end

    test "with valid data creates a smart contract", %{valid_attrs: valid_attrs} do
      assert {:ok, %SmartContract{} = smart_contract} = SmartContract.create_smart_contract(valid_attrs)
      assert smart_contract.name == "SimpleStorage"
      assert smart_contract.compiler_version == "0.4.23"
      assert smart_contract.optimization == false
      assert smart_contract.contract_source_code != ""
      assert smart_contract.abi != ""

      assert Repo.get_by(
               Address.Name,
               address_hash: smart_contract.address_hash,
               name: smart_contract.name,
               primary: true
             )
    end

    test "clears an existing primary name and sets the new one", %{valid_attrs: valid_attrs, address: address} do
      insert(:address_name, address: address, primary: true)
      assert {:ok, %SmartContract{} = smart_contract} = SmartContract.create_smart_contract(valid_attrs)

      assert Repo.get_by(
               Address.Name,
               address_hash: smart_contract.address_hash,
               name: smart_contract.name,
               primary: true
             )
    end

    test "promotes an existing non-primary name with the same value to primary", %{
      valid_attrs: valid_attrs,
      address: address
    } do
      # e.g. the token fetcher already stored the token name, which equals the contract name
      insert(:address_name, address: address, name: valid_attrs.name, primary: false)
      insert(:address_name, address: address, name: "OtherName", primary: true)

      assert {:ok, %SmartContract{}} = SmartContract.create_smart_contract(valid_attrs)

      assert [%Address.Name{name: "SimpleStorage"}] =
               Repo.all(from(n in Address.Name, where: n.address_hash == ^address.hash and n.primary == true))
    end

    test "trims whitespace from address name", %{valid_attrs: valid_attrs} do
      attrs = %{valid_attrs | name: "     SimpleStorage     "}
      assert {:ok, _} = SmartContract.create_smart_contract(attrs)
      assert Repo.get_by(Address.Name, name: "SimpleStorage")
    end

    test "sets the address verified field to true", %{valid_attrs: valid_attrs} do
      assert {:ok, %SmartContract{} = smart_contract} = SmartContract.create_smart_contract(valid_attrs)

      assert Repo.get_by(Address, hash: smart_contract.address_hash).verified == true
    end

    test "returns an error tuple (does not raise) when a non-primary Multi step fails", %{valid_attrs: valid_attrs} do
      # An additional source is inserted under a string-keyed Multi step
      # ("smart_contract_additional_source_0"), which the result `case` used to leave
      # unmatched -> CaseClauseError. An invalid additional source must now surface as a
      # clean error tuple instead of crashing the verification worker.
      invalid_secondary_sources = [
        %{
          file_name: "storage.sol",
          # contract_source_code intentionally omitted -> invalid changeset
          address_hash: valid_attrs.address_hash
        }
      ]

      log =
        capture_log(fn ->
          assert {:error, %Ecto.Changeset{valid?: false}} =
                   SmartContract.create_smart_contract(valid_attrs, [], invalid_secondary_sources)
        end)

      assert log =~ "Failed to create smart contract"
      # transaction rolled back -> no contract and no primary name persisted
      refute Repo.get_by(SmartContract, address_hash: valid_attrs.address_hash)
      refute Repo.get_by(Address.Name, address_hash: valid_attrs.address_hash, primary: true)
    end
  end

  describe "create_or_update_smart_contract/3" do
    setup do
      smart_contract_bytecode =
        "0x608060405234801561001057600080fd5b5060df8061001f6000396000f3006080604052600436106049576000357c0100000000000000000000000000000000000000000000000000000000900463ffffffff16806360fe47b114604e5780636d4ce63c146078575b600080fd5b348015605957600080fd5b5060766004803603810190808035906020019092919050505060a0565b005b348015608357600080fd5b50608a60aa565b6040518082815260200191505060405180910390f35b8060008190555050565b600080549050905600a165627a7a7230582040d82a7379b1ee1632ad4d8a239954fd940277b25628ead95259a85c5eddb2120029"

      address =
        insert(
          :address,
          hash: "0x0f95fa9bc0383e699325f2658d04e8d96d87b90c",
          contract_code: smart_contract_bytecode
        )

      valid_attrs = %{
        address_hash: "0x0f95fa9bc0383e699325f2658d04e8d96d87b90c",
        name: "SimpleStorage",
        compiler_version: "0.4.23",
        optimization: false,
        contract_source_code:
          "pragma solidity ^0.4.23; contract SimpleStorage {uint storedData; function set(uint x) public {storedData = x; } function get() public constant returns (uint) {return storedData; } }",
        abi: [%{"type" => "function", "name" => "get", "inputs" => [], "outputs" => []}],
        partially_verified: false,
        external_libraries: [],
        secondary_sources: []
      }

      {:ok, valid_attrs: valid_attrs, address: address}
    end

    test "reconciles pending verification statuses to passed on successful verification", %{
      valid_attrs: valid_attrs,
      address: address
    } do
      {:ok, _} = VerificationStatus.insert_status("pending-uid", :pending, to_string(address.hash))

      assert {:ok, %SmartContract{}} = SmartContract.create_or_update_smart_contract(address.hash, valid_attrs, false)

      assert Repo.get_by(VerificationStatus, uid: "pending-uid").status == 1
    end

    test "does not reconcile pending statuses when verification does not succeed", %{address: address} do
      initial = Application.get_env(:block_scout_web, :contract) || []

      Application.put_env(
        :block_scout_web,
        :contract,
        Keyword.merge(initial, partial_reverification_disabled: true)
      )

      on_exit(fn -> Application.put_env(:block_scout_web, :contract, initial) end)

      # existing partially verified contract -> re-verifying with a partial one is rejected
      insert(:smart_contract, address_hash: address.hash, partially_verified: true, contract_code_md5: "123")

      {:ok, _} = VerificationStatus.insert_status("pending-uid", :pending, to_string(address.hash))

      attrs = %{partially_verified: true, external_libraries: [], secondary_sources: []}

      assert {:error, _} = SmartContract.create_or_update_smart_contract(address.hash, attrs, false)

      assert Repo.get_by(VerificationStatus, uid: "pending-uid").status == 0
    end

    test "updates the contract when a concurrent verification creates it after the lookup", %{
      valid_attrs: valid_attrs,
      address: address
    } do
      test_pid = self()

      # Simulates the lost race: the competing row appears after the existence
      # check of `create_or_update_smart_contract/3`, right before its insert.
      add_contract_code_md5 = fn attrs ->
        unless Process.get(:competing_contract_inserted) do
          Process.put(:competing_contract_inserted, true)

          insert(:smart_contract,
            address_hash: address.hash,
            name: "Competitor",
            partially_verified: true,
            contract_code_md5: "123"
          )

          send(test_pid, :competing_contract_inserted)
        end

        :meck.passthrough([attrs])
      end

      with_mock Helper, [:passthrough], add_contract_code_md5: add_contract_code_md5 do
        log =
          capture_log(fn ->
            assert {:ok, %SmartContract{name: "SimpleStorage", partially_verified: false}} =
                     SmartContract.create_or_update_smart_contract(address.hash, valid_attrs, false)
          end)

        assert log =~ "was created concurrently"
      end

      assert_received :competing_contract_inserted

      assert [%SmartContract{name: "SimpleStorage", partially_verified: false}] =
               Repo.all(from(sc in SmartContract, where: sc.address_hash == ^address.hash))
    end

    test "keeps a concurrently created full match when the losing verification is a partial match", %{
      valid_attrs: valid_attrs,
      address: address
    } do
      add_contract_code_md5 = fn attrs ->
        unless Process.get(:competing_contract_inserted) do
          Process.put(:competing_contract_inserted, true)

          insert(:smart_contract,
            address_hash: address.hash,
            name: "Competitor",
            partially_verified: false,
            contract_code_md5: "123"
          )
        end

        :meck.passthrough([attrs])
      end

      attrs = %{valid_attrs | partially_verified: true}

      with_mock Helper, [:passthrough], add_contract_code_md5: add_contract_code_md5 do
        capture_log(fn ->
          assert {:error, %Ecto.Changeset{errors: errors}} =
                   SmartContract.create_or_update_smart_contract(address.hash, attrs, false)

          assert Keyword.has_key?(errors, :partially_verified)
        end)
      end

      assert %SmartContract{name: "Competitor", partially_verified: false} =
               Repo.get_by(SmartContract, address_hash: address.hash)
    end

    test "keeps a concurrently created full match when the losing verification is a full match too", %{
      valid_attrs: valid_attrs,
      address: address
    } do
      {:ok, _} = VerificationStatus.insert_status("pending-uid", :pending, to_string(address.hash))

      add_contract_code_md5 = fn attrs ->
        unless Process.get(:competing_contract_inserted) do
          Process.put(:competing_contract_inserted, true)

          insert(:smart_contract,
            address_hash: address.hash,
            name: "Competitor",
            partially_verified: false,
            verified_via_eth_bytecode_db: false,
            license_type: :mit,
            contract_code_md5: "123"
          )

          insert(:smart_contract_additional_source,
            address_hash: address.hash,
            file_name: "storage.sol",
            contract_source_code: "contract Storage {}"
          )
        end

        :meck.passthrough([attrs])
      end

      attrs = Map.merge(valid_attrs, %{license_type: :none, verified_via_eth_bytecode_db: true})

      with_mock Helper, [:passthrough], add_contract_code_md5: add_contract_code_md5 do
        capture_log(fn ->
          assert {:ok, %SmartContract{name: "Competitor"}} =
                   SmartContract.create_or_update_smart_contract(address.hash, attrs, false)
        end)
      end

      assert %SmartContract{name: "Competitor", license_type: :mit, verified_via_eth_bytecode_db: false} =
               Repo.get_by(SmartContract, address_hash: address.hash)

      assert Repo.get_by(SmartContractAdditionalSource, address_hash: address.hash)
      assert Repo.get_by(VerificationStatus, uid: "pending-uid").status == 1
    end

    test "keeps the full match and its sources when the lookup sees a stale partial match", %{
      valid_attrs: valid_attrs,
      address: address
    } do
      initial = Application.get_env(:block_scout_web, :contract) || []

      Application.put_env(
        :block_scout_web,
        :contract,
        Keyword.merge(initial, partial_reverification_disabled: false)
      )

      on_exit(fn -> Application.put_env(:block_scout_web, :contract, initial) end)

      insert(:smart_contract, address_hash: address.hash, partially_verified: false, contract_code_md5: "123")

      insert(:smart_contract_additional_source,
        address_hash: address.hash,
        file_name: "storage.sol",
        contract_source_code: "contract Storage {}"
      )

      # The contract gets a full match concurrently between the lookup and the update.
      with_mock Explorer.Chain, [:passthrough], select_repo: fn _options -> __MODULE__.StaleLookup end do
        {result, _log} =
          with_log(fn ->
            SmartContract.create_or_update_smart_contract(
              address.hash,
              %{valid_attrs | partially_verified: true},
              false
            )
          end)

        assert {:error, %Ecto.Changeset{errors: [partially_verified: _]}} = result
      end

      assert %SmartContract{partially_verified: false} = Repo.get_by(SmartContract, address_hash: address.hash)
      assert Repo.get_by(SmartContractAdditionalSource, address_hash: address.hash)
    end

    test "doesn't reconcile pending statuses on a partial match", %{valid_attrs: valid_attrs, address: address} do
      {:ok, _} = VerificationStatus.insert_status("pending-uid", :pending, to_string(address.hash))

      assert {:ok, %SmartContract{partially_verified: true}} =
               SmartContract.create_or_update_smart_contract(
                 address.hash,
                 %{valid_attrs | partially_verified: true},
                 false
               )

      assert Repo.get_by(VerificationStatus, uid: "pending-uid").status == 0
    end
  end

  describe "update_smart_contract/3 without an existing contract" do
    test "returns an error instead of raising" do
      address = insert(:contract_address)

      attrs = %{
        address_hash: to_string(address.hash),
        name: "SimpleStorage",
        compiler_version: "0.4.23",
        optimization: false,
        contract_source_code: "contract SimpleStorage {}",
        abi: [],
        partially_verified: false
      }

      capture_log(fn ->
        assert {:error, %Ecto.Changeset{action: :update, errors: errors}} =
                 SmartContract.update_smart_contract(attrs, [], [])

        assert Keyword.has_key?(errors, :address_hash)
      end)

      refute Repo.get_by(SmartContract, address_hash: address.hash)
    end
  end

  describe "update_smart_contract/1" do
    setup do
      smart_contract_bytecode =
        "0x608060405234801561001057600080fd5b5060df8061001f6000396000f3006080604052600436106049576000357c0100000000000000000000000000000000000000000000000000000000900463ffffffff16806360fe47b114604e5780636d4ce63c146078575b600080fd5b348015605957600080fd5b5060766004803603810190808035906020019092919050505060a0565b005b348015608357600080fd5b50608a60aa565b6040518082815260200191505060405180910390f35b8060008190555050565b600080549050905600a165627a7a7230582040d82a7379b1ee1632ad4d8a239954fd940277b25628ead95259a85c5eddb2120029"

      created_contract_address =
        insert(
          :address,
          hash: "0x0f95fa9bc0383e699325f2658d04e8d96d87b90c",
          contract_code: smart_contract_bytecode
        )

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(
        :internal_transaction_create,
        transaction: transaction,
        index: 0,
        created_contract_address: created_contract_address,
        created_contract_code: smart_contract_bytecode,
        block_number: transaction.block_number,
        transaction_index: transaction.index
      )

      valid_attrs = %{
        address_hash: "0x0f95fa9bc0383e699325f2658d04e8d96d87b90c",
        name: "SimpleStorage",
        compiler_version: "0.4.23",
        optimization: false,
        contract_source_code:
          "pragma solidity ^0.4.23; contract SimpleStorage {uint storedData; function set(uint x) public {storedData = x; } function get() public constant returns (uint) {return storedData; } }",
        abi: [
          %{
            "constant" => false,
            "inputs" => [%{"name" => "x", "type" => "uint256"}],
            "name" => "set",
            "outputs" => [],
            "payable" => false,
            "stateMutability" => "nonpayable",
            "type" => "function"
          },
          %{
            "constant" => true,
            "inputs" => [],
            "name" => "get",
            "outputs" => [%{"name" => "", "type" => "uint256"}],
            "payable" => false,
            "stateMutability" => "view",
            "type" => "function"
          }
        ],
        partially_verified: true
      }

      secondary_sources = [
        %{
          file_name: "storage.sol",
          contract_source_code:
            "pragma solidity >=0.7.0 <0.9.0;contract Storage {uint256 number;function store(uint256 num) public {number = num;}function retrieve_() public view returns (uint256){return number;}}",
          address_hash: "0x0f95fa9bc0383e699325f2658d04e8d96d87b90c"
        },
        %{
          file_name: "storage_1.sol",
          contract_source_code:
            "pragma solidity >=0.7.0 <0.9.0;contract Storage_1 {uint256 number;function store(uint256 num) public {number = num;}function retrieve_() public view returns (uint256){return number;}}",
          address_hash: "0x0f95fa9bc0383e699325f2658d04e8d96d87b90c"
        }
      ]

      changed_sources = [
        %{
          file_name: "storage_2.sol",
          contract_source_code:
            "pragma solidity >=0.7.0 <0.9.0;contract Storage_2 {uint256 number;function store(uint256 num) public {number = num;}function retrieve_() public view returns (uint256){return number;}}",
          address_hash: "0x0f95fa9bc0383e699325f2658d04e8d96d87b90c"
        },
        %{
          file_name: "storage_3.sol",
          contract_source_code:
            "pragma solidity >=0.7.0 <0.9.0;contract Storage_3 {uint256 number;function store(uint256 num) public {number = num;}function retrieve_() public view returns (uint256){return number;}}",
          address_hash: "0x0f95fa9bc0383e699325f2658d04e8d96d87b90c"
        }
      ]

      _ = SmartContract.create_smart_contract(valid_attrs, [], secondary_sources)

      {:ok,
       valid_attrs: valid_attrs,
       address: created_contract_address,
       secondary_sources: secondary_sources,
       changed_sources: changed_sources}
    end

    test "change partially_verified field", %{valid_attrs: valid_attrs, address: address} do
      sc_before_call = Repo.get_by(SmartContract, address_hash: address.hash)
      assert sc_before_call.name == Map.get(valid_attrs, :name)
      assert sc_before_call.partially_verified == Map.get(valid_attrs, :partially_verified)

      assert {:ok, %SmartContract{}} =
               SmartContract.update_smart_contract(%{
                 address_hash: address.hash,
                 partially_verified: false,
                 contract_source_code: "new code"
               })

      sc_after_call = Repo.get_by(SmartContract, address_hash: address.hash)
      assert sc_after_call.name == Map.get(valid_attrs, :name)
      assert sc_after_call.partially_verified == false
      assert sc_after_call.compiler_version == Map.get(valid_attrs, :compiler_version)
      assert sc_after_call.optimization == Map.get(valid_attrs, :optimization)
      assert sc_after_call.contract_source_code == "new code"
    end

    test "re-verification switches the primary address name, including back to a previous name", %{
      address: address
    } do
      primary_names = fn ->
        Repo.all(from(n in Address.Name, where: n.address_hash == ^address.hash and n.primary == true, select: n.name))
      end

      assert primary_names.() == ["SimpleStorage"]

      assert {:ok, %SmartContract{name: "NewName"}} =
               SmartContract.update_smart_contract(%{address_hash: address.hash, name: "NewName"})

      assert primary_names.() == ["NewName"]

      assert {:ok, %SmartContract{name: "SimpleStorage"}} =
               SmartContract.update_smart_contract(%{address_hash: address.hash, name: "SimpleStorage"})

      assert primary_names.() == ["SimpleStorage"]
    end

    test "rejects a partial match over a full match and keeps the stored contract", %{address: address} do
      assert {:ok, %SmartContract{partially_verified: false}} =
               SmartContract.update_smart_contract(%{
                 address_hash: address.hash,
                 partially_verified: false,
                 name: "FullMatch"
               })

      log =
        capture_log(fn ->
          assert {:error, %Ecto.Changeset{valid?: false, errors: [partially_verified: _]}} =
                   SmartContract.update_smart_contract(
                     %{address_hash: address.hash, partially_verified: true, name: "PartialMatch"},
                     [],
                     [
                       %{
                         file_name: "partial.sol",
                         contract_source_code: "contract PartialMatch {}",
                         address_hash: address.hash
                       }
                     ]
                   )
        end)

      assert log =~ "Failed to update smart contract"

      assert %SmartContract{name: "FullMatch", partially_verified: false} =
               Repo.get_by(SmartContract, address_hash: address.hash)

      assert ["FullMatch"] ==
               Repo.all(
                 from(n in Address.Name, where: n.address_hash == ^address.hash and n.primary == true, select: n.name)
               )

      refute Repo.get_by(SmartContractAdditionalSource, address_hash: address.hash, file_name: "partial.sol")

      # values the changeset casts to `true` are rejected as well
      capture_log(fn ->
        assert {:error, %Ecto.Changeset{errors: [partially_verified: _]}} =
                 SmartContract.update_smart_contract(%{address_hash: address.hash, partially_verified: "true"})
      end)

      assert %SmartContract{partially_verified: false} = Repo.get_by(SmartContract, address_hash: address.hash)

      # a full match may still replace a full match
      assert {:ok, %SmartContract{name: "FullMatch2", partially_verified: false}} =
               SmartContract.update_smart_contract(%{
                 address_hash: address.hash,
                 partially_verified: false,
                 name: "FullMatch2"
               })
    end

    test "check nothing changed", %{valid_attrs: valid_attrs, address: address} do
      sc_before_call = Repo.get_by(SmartContract, address_hash: address.hash)
      assert sc_before_call.name == Map.get(valid_attrs, :name)
      assert sc_before_call.partially_verified == Map.get(valid_attrs, :partially_verified)

      assert {:ok, %SmartContract{}} = SmartContract.update_smart_contract(%{address_hash: address.hash})

      sc_after_call = Repo.get_by(SmartContract, address_hash: address.hash)
      assert sc_after_call.name == Map.get(valid_attrs, :name)
      assert sc_after_call.partially_verified == Map.get(valid_attrs, :partially_verified)
      assert sc_after_call.compiler_version == Map.get(valid_attrs, :compiler_version)
      assert sc_after_call.optimization == Map.get(valid_attrs, :optimization)
      assert sc_after_call.contract_source_code == Map.get(valid_attrs, :contract_source_code)
    end

    test "check additional sources update", %{
      address: address,
      secondary_sources: secondary_sources,
      changed_sources: changed_sources
    } do
      sc_before_call =
        Repo.get_by(Address, hash: address.hash) |> Repo.preload(smart_contract: :smart_contract_additional_sources)

      assert sc_before_call.smart_contract.smart_contract_additional_sources
             |> Enum.with_index()
             |> Enum.all?(fn {el, ind} ->
               {:ok, src} = Enum.fetch(secondary_sources, ind)

               el.file_name == Map.get(src, :file_name) and
                 el.contract_source_code == Map.get(src, :contract_source_code)
             end)

      assert {:ok, %SmartContract{}} =
               SmartContract.update_smart_contract(%{address_hash: address.hash}, [], changed_sources)

      sc_after_call =
        Repo.get_by(Address, hash: address.hash) |> Repo.preload(smart_contract: :smart_contract_additional_sources)

      assert sc_after_call.smart_contract.smart_contract_additional_sources
             |> Enum.with_index()
             |> Enum.all?(fn {el, ind} ->
               {:ok, src} = Enum.fetch(changed_sources, ind)

               el.file_name == Map.get(src, :file_name) and
                 el.contract_source_code == Map.get(src, :contract_source_code)
             end)
    end
  end

  test "get_abi/1 returns empty [] abi if implementation address is null" do
    assert SmartContract.get_abi(nil) == []
  end

  test "get_abi/1 returns [] if implementation is not verified" do
    implementation_contract_address = insert(:contract_address)

    implementation_contract_address_hash_string =
      Base.encode16(implementation_contract_address.hash.bytes, case: :lower)

    assert SmartContract.get_abi("0x" <> implementation_contract_address_hash_string) == []
  end

  @abi [
    %{
      "constant" => false,
      "inputs" => [%{"name" => "x", "type" => "uint256"}],
      "name" => "set",
      "outputs" => [],
      "payable" => false,
      "stateMutability" => "nonpayable",
      "type" => "function"
    },
    %{
      "constant" => true,
      "inputs" => [],
      "name" => "get",
      "outputs" => [%{"name" => "", "type" => "uint256"}],
      "payable" => false,
      "stateMutability" => "view",
      "type" => "function"
    }
  ]

  @proxy_abi [
    %{
      "type" => "function",
      "stateMutability" => "nonpayable",
      "payable" => false,
      "outputs" => [%{"type" => "bool", "name" => ""}],
      "name" => "upgradeTo",
      "inputs" => [%{"type" => "address", "name" => "newImplementation"}],
      "constant" => false
    },
    %{
      "type" => "function",
      "stateMutability" => "view",
      "payable" => false,
      "outputs" => [%{"type" => "uint256", "name" => ""}],
      "name" => "version",
      "inputs" => [],
      "constant" => true
    },
    %{
      "type" => "function",
      "stateMutability" => "view",
      "payable" => false,
      "outputs" => [%{"type" => "address", "name" => ""}],
      "name" => "implementation",
      "inputs" => [],
      "constant" => true
    },
    %{
      "type" => "function",
      "stateMutability" => "nonpayable",
      "payable" => false,
      "outputs" => [],
      "name" => "renounceOwnership",
      "inputs" => [],
      "constant" => false
    },
    %{
      "type" => "function",
      "stateMutability" => "view",
      "payable" => false,
      "outputs" => [%{"type" => "address", "name" => ""}],
      "name" => "getOwner",
      "inputs" => [],
      "constant" => true
    },
    %{
      "type" => "function",
      "stateMutability" => "view",
      "payable" => false,
      "outputs" => [%{"type" => "address", "name" => ""}],
      "name" => "getProxyStorage",
      "inputs" => [],
      "constant" => true
    },
    %{
      "type" => "function",
      "stateMutability" => "nonpayable",
      "payable" => false,
      "outputs" => [],
      "name" => "transferOwnership",
      "inputs" => [%{"type" => "address", "name" => "_newOwner"}],
      "constant" => false
    },
    %{
      "type" => "constructor",
      "stateMutability" => "nonpayable",
      "payable" => false,
      "inputs" => [
        %{"type" => "address", "name" => "_proxyStorage"},
        %{"type" => "address", "name" => "_implementationAddress"}
      ]
    },
    %{"type" => "fallback", "stateMutability" => "nonpayable", "payable" => false},
    %{
      "type" => "event",
      "name" => "Upgraded",
      "inputs" => [
        %{"type" => "uint256", "name" => "version", "indexed" => false},
        %{"type" => "address", "name" => "implementation", "indexed" => true}
      ],
      "anonymous" => false
    },
    %{
      "type" => "event",
      "name" => "OwnershipRenounced",
      "inputs" => [%{"type" => "address", "name" => "previousOwner", "indexed" => true}],
      "anonymous" => false
    },
    %{
      "type" => "event",
      "name" => "OwnershipTransferred",
      "inputs" => [
        %{"type" => "address", "name" => "previousOwner", "indexed" => true},
        %{"type" => "address", "name" => "newOwner", "indexed" => true}
      ],
      "anonymous" => false
    }
  ]

  test "get_abi/1 returns implementation abi if implementation is verified" do
    proxy_contract_address = insert(:contract_address)
    insert(:smart_contract, address_hash: proxy_contract_address.hash, abi: @proxy_abi, contract_code_md5: "123")

    implementation_contract_address = insert(:contract_address)

    insert(:smart_contract,
      address_hash: implementation_contract_address.hash,
      abi: @abi,
      contract_code_md5: "123"
    )

    implementation_contract_address_hash_string =
      Base.encode16(implementation_contract_address.hash.bytes, case: :lower)

    implementation_abi = SmartContract.get_abi("0x" <> implementation_contract_address_hash_string)

    assert implementation_abi == @abi
  end

  test "format_constructor_arguments/2 decodes tuple components without logging a warning" do
    tuple_input = %{
      "components" => [
        %{"name" => "twitter", "type" => "string"},
        %{"name" => "telegram", "type" => "string"},
        %{"name" => "discord", "type" => "string"},
        %{"name" => "website", "type" => "string"},
        %{"name" => "farcaster", "type" => "string"}
      ],
      "name" => "socials_",
      "type" => "tuple"
    }

    tuple_type = ABI.FunctionSelector.parse_specification_type(tuple_input)

    constructor_arguments =
      [{"", "", "", "", ""}]
      |> ABI.TypeEncoder.encode([tuple_type])
      |> Base.encode16(case: :lower)

    log =
      capture_log(fn ->
        assert SmartContract.format_constructor_arguments(
                 [%{"inputs" => [tuple_input], "type" => "constructor"}],
                 constructor_arguments
               ) == [[["", "", "", "", ""], tuple_input]]
      end)

    refute log =~ ~s(Error determining value json for "tuple")
  end

  describe "get_address_verified_bytecode_twin_contract/2" do
    test "returns verified contract with identical bytecode" do
      smart_contract = insert(:smart_contract)
      verified_address = Repo.get!(Address, smart_contract.address_hash)
      twin_address = insert(:address, contract_code: verified_address.contract_code)

      assert %SmartContract{} = twin = SmartContract.get_address_verified_bytecode_twin_contract(twin_address.hash, [])
      assert twin.address_hash == smart_contract.address_hash
    end

    test "does not return verified contract with different bytecode and the same MD5" do
      {verified_bytecode, colliding_bytecode} = Explorer.TestHelper.md5_colliding_bytecodes()

      verified_address = insert(:address, contract_code: verified_bytecode)
      colliding_address = insert(:address, contract_code: colliding_bytecode)

      assert verified_address.contract_code.bytes != colliding_address.contract_code.bytes

      contract_code_md5 = Explorer.SmartContract.Helper.md5(verified_address.contract_code.bytes)
      assert contract_code_md5 == Explorer.SmartContract.Helper.md5(colliding_address.contract_code.bytes)

      insert(:smart_contract, address_hash: verified_address.hash, contract_code_md5: contract_code_md5)

      assert is_nil(SmartContract.get_address_verified_bytecode_twin_contract(colliding_address.hash, []))

      # an exact copy of the verified bytecode is still resolved as a twin
      twin_address = insert(:address, contract_code: verified_bytecode)

      assert %SmartContract{address_hash: address_hash} =
               SmartContract.get_address_verified_bytecode_twin_contract(twin_address.hash, [])

      assert address_hash == verified_address.hash
    end
  end

  describe "check_and_update_constructor_args/1" do
    setup do
      # the last 2 bytes of the deployed bytecode hold the length of the CBOR metadata preceding them
      metadata = "a1b2c3d4" <> "0004"

      constructor_arguments =
        [42]
        |> ABI.TypeEncoder.encode([{:uint, 256}])
        |> Base.encode16(case: :lower)

      address = insert(:address, contract_code: "0x6080604052" <> metadata)

      :transaction
      |> insert(
        created_contract_address_hash: address.hash,
        input: "0x6080604052" <> metadata <> constructor_arguments
      )
      |> with_block(status: :ok)

      smart_contract =
        insert(:smart_contract,
          address_hash: address.hash,
          verified_via_sourcify: true,
          constructor_arguments: nil,
          abi: [
            %{
              "type" => "constructor",
              "inputs" => [%{"name" => "value", "type" => "uint256"}],
              "stateMutability" => "nonpayable"
            }
          ]
        )

      %{address: address, smart_contract: smart_contract, constructor_arguments: "0x" <> constructor_arguments}
    end

    test "stores 0x-prefixed constructor arguments parsed for a Sourcify-verified smart contract", %{
      address: address,
      smart_contract: smart_contract,
      constructor_arguments: constructor_arguments
    } do
      updated_smart_contract = SmartContract.check_and_update_constructor_args(smart_contract)

      assert to_string(updated_smart_contract.constructor_arguments) == constructor_arguments

      assert to_string(Repo.get_by(SmartContract, address_hash: address.hash).constructor_arguments) ==
               constructor_arguments
    end

    test "stores 0x-prefixed constructor arguments parsed for an address with a Sourcify-verified smart contract", %{
      address: address,
      smart_contract: smart_contract,
      constructor_arguments: constructor_arguments
    } do
      address = %{Repo.reload!(address) | smart_contract: smart_contract}

      updated_address = SmartContract.check_and_update_constructor_args(address)

      assert to_string(updated_address.smart_contract.constructor_arguments) == constructor_arguments

      assert to_string(Repo.get_by(SmartContract, address_hash: address.hash).constructor_arguments) ==
               constructor_arguments
    end
  end
end
