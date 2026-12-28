# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.SmartContract.Vyper.PublisherWorkerTest do
  # not async because of the `Publisher` mock
  use Explorer.DataCase, async: false

  import ExUnit.CaptureLog

  alias Explorer.Chain.Events.Publisher, as: EventsPublisher
  alias Explorer.Chain.Events.Subscriber
  alias Explorer.Chain.SmartContract
  alias Explorer.SmartContract.Vyper.{Publisher, PublisherWorker}

  describe "perform/1" do
    test "broadcasts a successful result without verifying a contract already verified with a full match" do
      address = insert(:address)
      insert(:smart_contract, address_hash: address.hash, partially_verified: false, contract_code_md5: "123")
      hash_string = to_string(address.hash)
      Subscriber.to(:contract_verification_result, :on_demand)

      PublisherWorker.perform({"vyper_flattened", %{"address_hash" => hash_string}})

      assert_receive {:chain_event, :contract_verification_result, :on_demand, {^hash_string, {:ok, nil}}}
    end
  end

  describe "on_failure/2" do
    test "broadcasts a failed verification result" do
      hash_string = to_string(insert(:address).hash)
      Subscriber.to(:contract_verification_result, :on_demand)

      capture_log(fn ->
        PublisherWorker.on_failure({"vyper_flattened", %{"address_hash" => hash_string}}, :boom)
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
        PublisherWorker.on_failure({"vyper_flattened", %{"address_hash" => hash_string}}, :boom)
      end)

      assert_receive {:chain_event, :contract_verification_result, :on_demand, {^hash_string, {:ok, nil}}}
    end

    test "broadcasts the verification result again if the job crashed while broadcasting it" do
      address = insert(:address)
      hash_string = to_string(address.hash)
      args = {"vyper_flattened", %{"address_hash" => hash_string}}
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

    test "only logs the crash of a job without an address" do
      for args <- [{"vyper_flattened", %{}}, {"vyper_multipart", %{}, []}, {nil, %{}, %Plug.Conn{}}] do
        assert capture_log(fn -> PublisherWorker.on_failure(args, :boom) end) =~ "crashed"
      end
    end

    test "only logs the crash of a job of another shape" do
      assert capture_log(fn -> PublisherWorker.on_failure({"unknown", %{}}, :boom) end) =~ "crashed"
    end
  end
end
