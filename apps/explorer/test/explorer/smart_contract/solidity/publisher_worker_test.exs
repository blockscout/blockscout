# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.SmartContract.Solidity.PublisherWorkerTest do
  # not async because of the `Publisher` mock
  use Explorer.DataCase, async: false

  import ExUnit.CaptureLog

  alias Explorer.Chain.Events.Publisher, as: EventsPublisher
  alias Explorer.Chain.Events.Subscriber
  alias Explorer.Chain.SmartContract
  alias Explorer.Chain.SmartContract.VerificationStatus
  alias Explorer.SmartContract.Solidity.{Publisher, PublisherWorker}

  describe "perform/1 for a contract already verified with a full match" do
    setup do
      address = insert(:address)
      insert(:smart_contract, address_hash: address.hash, partially_verified: false, contract_code_md5: "123")

      {:ok, hash_string: to_string(address.hash)}
    end

    test "marks the RPC verification attempt as passed without verifying", %{hash_string: hash_string} do
      uid = VerificationStatus.generate_uid(hash_string)

      PublisherWorker.perform({"json_api", %{"address_hash" => hash_string}, "{}", uid})

      assert Repo.get_by(VerificationStatus, uid: uid).status == 1
    end

    test "doesn't process the RPC verification attempt sharing the uid with an earlier one", %{
      hash_string: hash_string
    } do
      uid = VerificationStatus.generate_uid(hash_string)
      {:ok, _} = VerificationStatus.insert_status(uid, :pending, hash_string)

      PublisherWorker.perform({"json_api", %{"address_hash" => hash_string}, "{}", uid})

      # the status is resolved by the earlier attempt
      assert Repo.get_by(VerificationStatus, uid: uid).status == 0
    end

    test "broadcasts a successful verification result without verifying", %{hash_string: hash_string} do
      Subscriber.to(:contract_verification_result, :on_demand)

      PublisherWorker.perform({"json_api_v2", %{"address_hash" => hash_string}, "{}"})

      assert_receive {:chain_event, :contract_verification_result, :on_demand, {^hash_string, {:ok, nil}}}
    end

    test "broadcasts a successful Sourcify verification result without verifying", %{hash_string: hash_string} do
      Subscriber.to(:contract_verification_result, :on_demand)

      PublisherWorker.perform({"sourcify_api_v2", hash_string, [], nil, nil})

      assert_receive {:chain_event, :contract_verification_result, :on_demand, {^hash_string, {:ok, nil}}}
    end
  end

  describe "perform/1 for a contract verified with a full match while the job is running" do
    test "marks the rejected RPC verification attempt as passed before the statuses are reconciled" do
      address = insert(:address)
      hash_string = to_string(address.hash)
      uid = VerificationStatus.generate_uid(hash_string)

      :meck.new(Publisher, [:passthrough])

      try do
        :meck.expect(Publisher, :publish_with_standard_json_input, fn _params, _json_input ->
          # Another verification commits a full match, but doesn't reconcile the statuses yet.
          insert(:smart_contract, address_hash: address.hash, partially_verified: false, contract_code_md5: "123")
          SmartContract.update_smart_contract(%{address_hash: address.hash, partially_verified: true})
        end)

        capture_log(fn ->
          PublisherWorker.perform({"json_api", %{"address_hash" => hash_string}, "{}", uid})
        end)
      after
        :meck.unload(Publisher)
      end

      assert Repo.get_by(VerificationStatus, uid: uid).status == 1
    end
  end

  describe "on_failure/2" do
    test "marks the RPC verification attempt as passed if the contract is verified with a full match" do
      address = insert(:address)
      insert(:smart_contract, address_hash: address.hash, partially_verified: false, contract_code_md5: "123")
      hash_string = to_string(address.hash)
      uid = VerificationStatus.generate_uid(hash_string)
      {:ok, _} = VerificationStatus.insert_status(uid, :pending, hash_string)

      capture_log(fn ->
        PublisherWorker.on_failure({"json_api", %{"address_hash" => hash_string}, "{}", uid}, :boom)
      end)

      assert Repo.get_by(VerificationStatus, uid: uid).status == 1
    end

    test "marks the RPC verification attempt as passed if the job crashed before registering it" do
      address = insert(:address)
      insert(:smart_contract, address_hash: address.hash, partially_verified: false, contract_code_md5: "123")
      hash_string = to_string(address.hash)
      uid = VerificationStatus.generate_uid(hash_string)

      capture_log(fn ->
        PublisherWorker.on_failure({"json_api", %{"address_hash" => hash_string}, "{}", uid}, :boom)
      end)

      assert %VerificationStatus{status: 1} = Repo.get_by(VerificationStatus, uid: uid)
    end

    test "marks the RPC verification attempt as passed if the job crashed after storing a partial match" do
      address = insert(:address)
      hash_string = to_string(address.hash)
      uid = VerificationStatus.generate_uid(hash_string)
      args = {"json_api", %{"address_hash" => hash_string}, "{}", uid}

      :meck.new([Publisher, VerificationStatus], [:passthrough])

      :meck.expect(Publisher, :publish_with_standard_json_input, fn _params, _json_input ->
        {:ok, insert(:smart_contract, address_hash: address.hash, partially_verified: true, contract_code_md5: "123")}
      end)

      :meck.expect(VerificationStatus, :update_status, fn _uid, :pass ->
        raise DBConnection.ConnectionError, "timeout"
      end)

      capture_log(fn ->
        # Que passes the exit reason of the job process to `on_failure/2`
        {_pid, ref} = spawn_monitor(fn -> PublisherWorker.perform(args) end)
        assert_receive {:DOWN, ^ref, :process, _pid, reason}, 5_000
        :meck.unload([Publisher, VerificationStatus])

        PublisherWorker.on_failure(args, reason)
      end)

      assert Repo.get_by(VerificationStatus, uid: uid).status == 1
    end

    test "marks the RPC verification attempt as failed" do
      hash_string = to_string(insert(:address).hash)
      uid = VerificationStatus.generate_uid(hash_string)
      {:ok, _} = VerificationStatus.insert_status(uid, :pending, hash_string)

      capture_log(fn ->
        PublisherWorker.on_failure({"json_api", %{"address_hash" => hash_string}, "{}", uid}, :boom)
      end)

      assert Repo.get_by(VerificationStatus, uid: uid).status == 2
    end

    test "broadcasts a failed verification result" do
      hash_string = to_string(insert(:address).hash)
      Subscriber.to(:contract_verification_result, :on_demand)

      capture_log(fn ->
        PublisherWorker.on_failure({"flattened_api_v2", %{"address_hash" => hash_string}}, :boom)
      end)

      assert_receive {:chain_event, :contract_verification_result, :on_demand,
                      {^hash_string, {:error, %Ecto.Changeset{valid?: false}}}}
    end

    test "broadcasts a successful verification result if the contract is verified with a full match" do
      address = insert(:address)
      insert(:smart_contract, address_hash: address.hash, partially_verified: false, contract_code_md5: "123")
      hash_string = to_string(address.hash)
      Subscriber.to(:contract_verification_result, :on_demand)

      capture_log(fn ->
        PublisherWorker.on_failure({"flattened_api_v2", %{"address_hash" => hash_string}}, :boom)
      end)

      assert_receive {:chain_event, :contract_verification_result, :on_demand, {^hash_string, {:ok, nil}}}
    end

    test "broadcasts a failed verification result if the contract has only an earlier partial match" do
      address = insert(:address)
      insert(:smart_contract, address_hash: address.hash, partially_verified: true, contract_code_md5: "123")
      hash_string = to_string(address.hash)
      Subscriber.to(:contract_verification_result, :on_demand)

      capture_log(fn ->
        PublisherWorker.on_failure({"flattened_api_v2", %{"address_hash" => hash_string}}, :boom)
      end)

      assert_receive {:chain_event, :contract_verification_result, :on_demand,
                      {^hash_string, {:error, %Ecto.Changeset{valid?: false}}}}
    end

    test "broadcasts the verification result again if the job crashed while broadcasting it" do
      address = insert(:address)
      hash_string = to_string(address.hash)
      args = {"flattened_api_v2", %{"address_hash" => hash_string}}
      Subscriber.to(:contract_verification_result, :on_demand)

      :meck.new([Publisher, EventsPublisher], [:passthrough])

      :meck.expect(Publisher, :publish, fn _address_hash, _params ->
        {:ok, insert(:smart_contract, address_hash: address.hash, partially_verified: true, contract_code_md5: "123")}
      end)

      :meck.expect(EventsPublisher, :broadcast, fn _events, :on_demand ->
        raise DBConnection.ConnectionError, "timeout"
      end)

      capture_log(fn ->
        # Que passes the exit reason of the job process to `on_failure/2`
        {_pid, ref} = spawn_monitor(fn -> PublisherWorker.perform(args) end)
        assert_receive {:DOWN, ^ref, :process, _pid, reason}, 5_000
        :meck.unload([Publisher, EventsPublisher])

        PublisherWorker.on_failure(args, reason)
      end)

      assert_receive {:chain_event, :contract_verification_result, :on_demand,
                      {^hash_string, {:ok, %SmartContract{partially_verified: true}}}}
    end

    test "only logs the crash of a job of another shape" do
      assert capture_log(fn -> PublisherWorker.on_failure({"", %{}, %{}, nil}, :boom) end) =~ "crashed"
    end
  end
end
