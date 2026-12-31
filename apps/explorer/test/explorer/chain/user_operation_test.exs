# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.UserOperationTest do
  use Explorer.DataCase

  import Explorer.Chain.UserOperationHelper

  alias Explorer.Chain.{Data, UserOperation}

  setup :setup_user_operations

  describe "hash_to_user_operation/2" do
    test "finds the operation" do
      %UserOperation{hash: operation_hash} = insert_user_operation(insert_bundle(1), [])

      assert {:ok, %UserOperation{hash: ^operation_hash}} = UserOperation.hash_to_user_operation(operation_hash)
    end

    test "finds the operation in the table of an old version of `user-ops-indexer`" do
      %UserOperation{hash: operation_hash} = insert_user_operation(insert_bundle(1), [])
      # added in February 2024
      Repo.query!("ALTER TABLE user_operations DROP COLUMN entry_point_version")

      assert {:ok, %UserOperation{hash: ^operation_hash}} = UserOperation.hash_to_user_operation(operation_hash)
    end
  end

  describe "execute_call/1" do
    # from the tests of `user-ops-indexer`
    @call_data "0x5194544700000000000000000000000014778860e937f509e651192a90589de711fb88a90000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000008000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000044a9059cbb0000000000000000000000001d993968fbd7669690384eab1b4d23aeb1132bf40000000000000000000000000000000000000000000000004563918244f4000000000000000000000000000000000000000000000000000000000000"
    @target "0x14778860e937f509e651192a90589de711fb88a9"
    @execute_call_data "0xa9059cbb0000000000000000000000001d993968fbd7669690384eab1b4d23aeb1132bf40000000000000000000000000000000000000000000000004563918244f40000"

    test "returns the target and the call data of the call" do
      assert {target, execute_call_data} = execute_call(@call_data)
      assert to_string(target) == @target
      assert to_string(execute_call_data) == @execute_call_data

      # `transfer` is not a call by an account
      assert nil == execute_call(@execute_call_data)
    end

    test "supports the methods `user-ops-indexer` does" do
      "0x" <> <<_method_id::binary-size(8), params::binary>> = @call_data

      for signature <- [
            "execute(address,uint256,bytes,uint8)",
            "execute(address,uint256,bytes)",
            "execute_ncC(address,uint256,bytes)",
            "execTransactionFromEntrypoint(address,uint256,bytes)",
            "executeAndRevert(address,uint256,bytes,uint8)",
            "execFromEntryPoint(address,uint256,bytes)",
            "execTransactionFromEntrypoint(address,uint256,bytes,uint8,address,address,uint256)",
            "executeCall(address,uint256,bytes)",
            "executeUserOp(address,uint256,bytes,uint8)",
            "execFromEntryPointWithFee(address,uint256,bytes,(address,address,uint256))",
            "execTransactionFromEntrypoint(address,uint256,bytes,uint8)",
            "send(address,uint256,bytes)",
            "execute(address,uint256,bytes,bytes)",
            "callContract(address,uint256,bytes,bool)",
            "exec(address,uint256,bytes)"
          ] do
        <<method_id::binary-size(4), _::binary>> = ExKeccak.hash_256(signature)

        assert {target, _} = execute_call("0x" <> Base.encode16(method_id, case: :lower) <> params), signature
        assert to_string(target) == @target
      end

      # `execute(address,uint256,bytes)`
      assert {_, _} = execute_call("0xb61d27f6" <> params)
    end

    test "returns nil for malformed call data" do
      "0x" <> call_data = @call_data
      word = &(&1 |> Integer.to_string(16) |> String.pad_leading(64, "0"))
      # the method id, the target and the value
      head = String.slice(call_data, 0, 8 + 64 * 2)

      assert nil == execute_call("0x")
      assert nil == execute_call("0x5194")
      assert nil == execute_call("0x" <> String.slice(call_data, 0, 8))
      assert nil == execute_call("0x" <> head)
      # the offset is out of the data
      assert nil == execute_call("0x" <> head <> word.(1000) <> word.(0))
      assert nil == execute_call("0x" <> head <> String.duplicate("f", 64) <> word.(0))
      # the length is greater than the rest of the data
      assert nil == execute_call("0x" <> head <> word.(96) <> word.(1))
      assert nil == execute_call("0x" <> head <> word.(96) <> String.duplicate("f", 64))

      assert {_, %Data{bytes: ""}} = execute_call("0x" <> head <> word.(96) <> word.(0))
    end

    defp execute_call(call_data) do
      {:ok, call_data} = Data.cast(call_data)
      UserOperation.execute_call(%UserOperation{call_data: call_data})
    end
  end

  describe "preload_call_data/2" do
    test "loads the call data, which the other queries skip" do
      sender = insert(:address)

      for block_number <- 1..2 do
        insert_user_operation(insert_bundle(block_number), sender_address: sender, call_data: "0x0#{block_number}")
      end

      {:ok, operations} = UserOperation.sender_to_user_operations(sender.hash, limit: 10)
      assert [nil, nil] == Enum.map(operations, & &1.call_data)

      assert ["0x02", "0x01"] ==
               operations |> UserOperation.preload_call_data([]) |> Enum.map(&to_string(&1.call_data))

      assert [] == UserOperation.preload_call_data([], [])
    end
  end

  describe "sender?/2" do
    test "tells whether the address has operations" do
      sender = insert(:address)
      insert_user_operation(insert_bundle(1), sender_address: sender)

      assert {:ok, true} == UserOperation.sender?(sender.hash)
      assert {:ok, false} == UserOperation.sender?(insert(:address).hash)

      put_account_abstraction_config(enabled: false)

      assert {:ok, false} == UserOperation.sender?(sender.hash)
    end

    test "skips the operations of the blocks that lost consensus" do
      sender = insert(:address)
      lost_bundle = insert_bundle(1)
      insert_user_operation(lost_bundle, sender_address: sender)
      lost_bundle |> Ecto.Changeset.change(block_consensus: false) |> Repo.update!()

      assert {:ok, false} == UserOperation.sender?(sender.hash)

      # the bundle is in another block now, and the operation is still of the lost one
      moved_bundle = insert_bundle(2)
      insert_user_operation(moved_bundle, sender_address: sender)
      with_reorg([moved_bundle])

      assert {:ok, false} == UserOperation.sender?(sender.hash)

      insert_user_operation(insert_bundle(3), sender_address: sender)

      assert {:ok, true} == UserOperation.sender?(sender.hash)
    end
  end

  describe "sender?/2 timeout" do
    test "returns an error when the query takes longer than the statement timeout" do
      sender = insert(:address)
      insert_user_operation(insert_bundle(1), sender_address: sender)
      slow_down_user_operations()

      assert {:error, :statement_timeout} = UserOperation.sender?(sender.hash, statement_timeout: 10)
    end
  end

  describe "sender_to_user_operations/2" do
    test "returns the operations of the sender, newest first, the failed ones too" do
      sender = insert(:address)

      bundle = insert_bundle(2)
      insert_user_operation(bundle, sender_address: sender, bundle_index: 0, index: 1)
      insert_user_operation(bundle, sender_address: sender, bundle_index: 1, index: 0)
      insert_user_operation(bundle, sender_address: sender, bundle_index: 0, index: 0)
      insert_user_operation(bundle, bundle_index: 2, index: 0)

      insert_user_operation(insert_bundle(1), sender_address: sender, status: false)

      assert {:ok, operations} = UserOperation.sender_to_user_operations(sender.hash, limit: 10)

      assert [{2, 1, 0, true}, {2, 0, 1, true}, {2, 0, 0, true}, {1, 0, 0, false}] ==
               Enum.map(operations, &{&1.block_number, &1.bundle_index, &1.index, &1.status})

      assert Enum.all?(operations, &(&1.transaction_index == 0 and &1.timestamp))
    end

    test "orders the operations of a block by their transactions" do
      sender = insert(:address)
      block = insert(:block, number: 1)

      for index <- 0..1 do
        :transaction
        |> insert()
        |> with_block(block, status: :ok)
        |> insert_user_operation(sender_address: sender, bundle_index: 1 - index)
      end

      assert {:ok, operations} = UserOperation.sender_to_user_operations(sender.hash, limit: 10)
      assert [1, 0] == Enum.map(operations, & &1.transaction_index)
    end

    test "skips the operations of the bundles sent by the sender and of the blocks without consensus" do
      sender = insert(:address)

      insert_user_operation(insert_bundle(1, from_address: sender), sender_address: sender)
      insert_user_operation(insert_bundle(2), sender_address: sender, block_hash: block_hash())

      :transaction
      |> insert()
      |> with_block(insert(:block, number: 3), status: :ok, block_consensus: false)
      |> insert_user_operation(sender_address: sender)

      assert {:ok, []} = UserOperation.sender_to_user_operations(sender.hash, limit: 10)
    end

    test "returns the newest operations by the transaction index when the limit ends inside a block" do
      sender = insert(:address)
      block = insert(:block, number: 1)

      for _index <- 0..2 do
        :transaction
        |> insert()
        |> with_block(block, status: :ok)
        |> insert_user_operation(sender_address: sender)
      end

      assert {:ok, [operation]} = UserOperation.sender_to_user_operations(sender.hash, limit: 1)
      assert operation.transaction_index == 2
    end

    test "returns the operations older than the skipped ones" do
      sender = insert(:address)

      for block_number <- 1..2 do
        insert_user_operation(insert_bundle(block_number), sender_address: sender)
      end

      for block_number <- 3..5 do
        insert_user_operation(insert_bundle(block_number, from_address: sender), sender_address: sender)
      end

      assert {:ok, operations} = UserOperation.sender_to_user_operations(sender.hash, limit: 2)
      assert [2, 1] == Enum.map(operations, & &1.block_number)
    end

    test "returns the operations of the given block or of the older blocks" do
      sender = insert(:address)

      for block_number <- 1..4 do
        insert_user_operation(insert_bundle(block_number), sender_address: sender)
      end

      :transaction
      |> insert()
      |> with_block(Repo.get_by!(Explorer.Chain.Block, number: 3), status: :ok)
      |> insert_user_operation(sender_address: sender)

      assert {:ok, operations} = UserOperation.sender_to_user_operations(sender.hash, block_number: 3)
      assert [3, 3] == Enum.map(operations, & &1.block_number)

      assert {:ok, operations} =
               UserOperation.sender_to_user_operations(sender.hash, before_block_number: 3, limit: 1)

      assert [2] == Enum.map(operations, & &1.block_number)
    end

    test "returns an error when the query takes longer than the statement timeout" do
      sender = insert(:address)
      insert_user_operation(insert_bundle(1), sender_address: sender)
      slow_down_user_operations()

      assert {:error, :statement_timeout} =
               UserOperation.sender_to_user_operations(sender.hash, limit: 1, statement_timeout: 10)

      # the aborted query closes the connection, and the data of the test goes with it
      assert %{rows: [[1]]} = Repo.query!("SELECT 1")
    end
  end

  defp insert_bundle(block_number, attrs \\ []) do
    :transaction
    |> insert(attrs)
    |> with_block(insert(:block, number: block_number), status: :ok)
  end
end
