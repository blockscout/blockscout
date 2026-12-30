# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.SmartContract.VerificationLimitsTest do
  # not async because the config and the job storage are shared
  use Explorer.DataCase, async: false

  import ExUnit.CaptureLog

  alias Explorer.Chain.{ContractMethod, SmartContract}
  alias Explorer.SmartContract.{VerificationLimits, VerificationQueue}
  alias Que.{Job, Persistence}

  defmodule TestWorker do
    use Que.Worker

    def perform(_args), do: :ok
  end

  setup do
    config = Application.get_env(:explorer, VerificationLimits)
    on_exit(fn -> Application.put_env(:explorer, VerificationLimits, config) end)

    put_limits(max_source_size: 100, max_abi_entries: 3, max_abi_size: 500, max_queue_size: 250)
  end

  describe "check_payload/1" do
    test "sums up the texts in nested terms and skips structs" do
      half = String.duplicate("a", 50)

      assert VerificationLimits.check_payload({%{1 => half}, [half], nil, 1}) == :ok
      assert VerificationLimits.check_payload({%{1 => half}, [half <> "b"]}) == {:error, :source_too_large}
      assert VerificationLimits.check_payload({half, %Plug.Conn{request_path: half <> half}}) == :ok
    end

    test "measures a JSON without escaping" do
      source = String.duplicate("\n", 60)
      json = JSON.encode!(%{"content" => source})
      assert byte_size(json) > 100

      assert VerificationLimits.check_payload({"json_api", %{}, json}) == :ok

      too_large_json = JSON.encode!(%{"content" => source <> source})
      assert VerificationLimits.check_payload({"json_api", %{}, too_large_json}) == {:error, :source_too_large}
    end
  end

  test "check_files/1 checks the total size of the files" do
    path = Path.join(System.tmp_dir!(), "verification_limits_#{System.unique_integer([:positive])}")
    File.write!(path, String.duplicate("a", 60))
    on_exit(fn -> File.rm(path) end)
    upload = %Plug.Upload{path: path, filename: "a.sol"}

    assert VerificationLimits.check_files([upload, "not a file"]) == :ok
    assert VerificationLimits.check_files([upload, upload]) == {:error, :source_too_large}
  end

  describe "create_or_update_smart_contract/3" do
    test "stores a contract within the limits" do
      assert {:ok, %SmartContract{}} = create_contract(%{})
    end

    test "rejects large sources, including the secondary ones" do
      assert_rejected(%{contract_source_code: String.duplicate("a", 101)}, "source code is too large")

      assert_rejected(
        %{secondary_sources: [%{"file_name" => "a.sol", "contract_source_code" => String.duplicate("a", 100)}]},
        "source code is too large"
      )
    end

    test "rejects an ABI with too many entries or with long names" do
      assert_rejected(%{abi: List.duplicate(event("a"), 4)}, "ABI is too large")
      assert_rejected(%{abi: [event(String.duplicate("a", 500))]}, "ABI is too large")
    end
  end

  describe "VerificationQueue.add/2" do
    setup do
      delete_jobs = fn -> TestWorker |> Persistence.all() |> Enum.each(&Persistence.destroy(&1.id)) end
      delete_jobs.()
      on_exit(delete_jobs)
    end

    test "adds a job" do
      assert VerificationQueue.add(TestWorker, {"source"}) == :ok
      assert [%Job{arguments: {"source"}}] = Persistence.all(TestWorker)
    end

    test "rejects a large source" do
      assert VerificationQueue.add(TestWorker, {String.duplicate("a", 101)}) == {:error, :source_too_large}
      assert Persistence.all(TestWorker) == []
    end

    test "rejects a job when the unfinished ones take up too much memory" do
      source = String.duplicate("a", 100)
      jobs = for _ <- 1..2, do: TestWorker |> Job.new({source}) |> Persistence.insert()

      assert capture_log(fn ->
               assert VerificationQueue.add(TestWorker, {source}) == {:error, :queue_full}
             end) =~ "request is rejected"

      assert VerificationQueue.add(TestWorker, {"small"}) == :ok

      # finished jobs are not counted
      jobs |> hd() |> Job.set_status(:completed) |> Persistence.update()
      assert VerificationQueue.add(TestWorker, {source}) == :ok
    end
  end

  test "contract methods exceeding the limit of query parameters are inserted" do
    count = 14_000

    abi =
      for i <- 1..count do
        %{"type" => "function", "name" => "f#{i}", "inputs" => [], "outputs" => [], "stateMutability" => "view"}
      end

    ContractMethod.upsert_from_abi(abi, insert(:address).hash)

    assert Repo.aggregate(ContractMethod, :count) == count
  end

  defp put_limits(limits), do: Application.put_env(:explorer, VerificationLimits, limits)

  defp event(name), do: %{"type" => "event", "name" => name, "inputs" => [], "anonymous" => false}

  defp create_contract(attrs) do
    address = insert(:contract_address)

    attrs =
      Map.merge(
        %{
          address_hash: address.hash,
          name: "Test",
          compiler_version: "0.8.28",
          optimization: false,
          contract_source_code: "contract Test {}",
          external_libraries: [],
          secondary_sources: [],
          abi: [event("a")],
          partially_verified: false
        },
        attrs
      )

    SmartContract.create_or_update_smart_contract(to_string(address.hash), attrs, false)
  end

  defp assert_rejected(attrs, message) do
    assert {:error, %Ecto.Changeset{action: :insert, errors: [contract_source_code: {error, _}]}} =
             create_contract(attrs)

    assert error =~ message
    assert Repo.aggregate(SmartContract, :count) == 0
  end
end
