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

  # Its jobs are inserted to the storage directly, so they are never started
  defmodule IdleWorker do
    use Que.Worker

    def perform(_args), do: :ok
  end

  defmodule BlockedWorker do
    use Que.Worker

    # A job is unfinished until the given process exits
    def perform({_source, blocker}) do
      ref = Process.monitor(blocker)

      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      end
    end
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

    test "rejects a large JSON without strings" do
      for padded_json <- [JSON.encode!(List.duplicate(0, 150)), "{}" <> String.duplicate(" ", 300)] do
        assert VerificationLimits.check_payload({"flattened", %{"contract_source_code" => padded_json}}) ==
                 {:error, :source_too_large}
      end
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

  test "limit_exceeded_changeset/4 keeps the submitted values, except for a too large source code" do
    params = %{
      "name" => "Test",
      "compiler_version" => "v0.8.28",
      "evm_version" => "cancun",
      "optimization" => "true",
      "optimization_runs" => "300",
      "autodetect_constructor_args" => "false",
      "contract_source_code" => "contract Test {}"
    }

    changeset = SmartContract.limit_exceeded_changeset("0x01", params, :queue_full, false)

    assert %Ecto.Changeset{action: :insert, errors: [contract_source_code: {"Too many" <> _, _}]} = changeset
    assert %{name: "Test", evm_version: "cancun", optimization: true} = changeset.changes
    assert %{autodetect_constructor_args: false, contract_source_code: "contract Test {}"} = changeset.changes
    assert to_string(changeset.changes.optimization_runs) == "300"

    changeset = SmartContract.limit_exceeded_changeset("0x01", params, :source_too_large, true)

    assert %Ecto.Changeset{errors: [files: _], changes: %{name: "Test"} = changes} = changeset
    refute Map.has_key?(changes, :contract_source_code)
    refute Map.has_key?(changeset.params, "contract_source_code")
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
      delete_jobs = fn ->
        # a running job would be stored again when it finishes
        Enum.each([TestWorker, BlockedWorker], &wait_until_finished/1)

        [TestWorker, IdleWorker, BlockedWorker]
        |> Enum.flat_map(&Persistence.all/1)
        |> Enum.each(&Persistence.destroy(&1.id))
      end

      delete_jobs.()
      on_exit(delete_jobs)
    end

    test "adds a job" do
      assert VerificationQueue.add(TestWorker, {"source"}) == :ok
      assert [%Job{arguments: {"source"}}] = Persistence.all(TestWorker)
    end

    test "keeps only the counted request data" do
      junk = String.duplicate("a", 10_000)
      source = String.duplicate("s", 80)
      {:ok, body} = JSON.decode(JSON.encode!(%{"junk" => junk, "source" => source}))
      assert :binary.referenced_byte_size(body["source"]) > 10_000

      params = %{"verification_type" => "vyper", "junk" => junk}

      route_helpers_data = %{
        :phoenix_endpoint => Endpoint,
        :phoenix_router => Router,
        Router => {[], %{Api => ["api"]}}
      }

      conn = %Plug.Conn{
        params: params,
        body_params: params,
        query_params: params,
        query_string: junk,
        request_path: junk,
        path_info: [junk],
        req_headers: [{"x-junk", junk}],
        cookies: params,
        assigns: %{junk: junk},
        adapter: {Plug.MissingAdapter, junk},
        private: Map.put(route_helpers_data, :plug_session, params),
        script_name: ["network"]
      }

      assert VerificationQueue.add(TestWorker, {%{"source" => body["source"]}, conn}) == :ok

      assert [%Job{arguments: {%{"source" => ^source} = job_params, job_conn}}] = Persistence.all(TestWorker)
      assert :binary.referenced_byte_size(job_params["source"]) == byte_size(source)

      assert job_conn == %Plug.Conn{
               params: %{"verification_type" => "vyper"},
               private: route_helpers_data,
               script_name: ["network"]
             }

      conn = %Plug.Conn{params: %{"verification_type" => junk}}
      assert VerificationQueue.add(TestWorker, {conn}) == :ok

      assert Enum.any?(
               Persistence.all(TestWorker),
               &match?(%Job{arguments: {%Plug.Conn{params: params}}} when params == %{}, &1)
             )
    end

    test "concurrent requests don't exceed the limit" do
      source = String.duplicate("a", 100)
      blocker = start_supervised!({Agent, fn -> nil end})

      capture_log(fn ->
        results =
          1..10
          |> Enum.map(fn _ -> Task.async(fn -> VerificationQueue.add(BlockedWorker, {source, blocker}) end) end)
          |> Task.await_many(30_000)

        assert Enum.count(results, &(&1 == :ok)) == 2
        assert Enum.count(results, &(&1 == {:error, :queue_full})) == 8

        stop_supervised!(Agent)
        wait_until_finished(BlockedWorker)
      end)
    end

    test "rejects a large source" do
      assert VerificationQueue.add(TestWorker, {String.duplicate("a", 101)}) == {:error, :source_too_large}
      assert Persistence.all(TestWorker) == []
    end

    test "rejects a job when the size of the queue can't be read from the node storing it" do
      assert capture_log(fn ->
               assert VerificationQueue.check_capacity(:"unavailable@127.0.0.1", 1) == {:error, :queue_full}
             end) =~ "Failed to get the size of the verification queue"

      assert VerificationQueue.check_capacity(node(), 1) == :ok
    end

    test "rejects a job when the unfinished ones take up too much memory" do
      source = String.duplicate("a", 100)
      jobs = for _ <- 1..2, do: IdleWorker |> Job.new({source}) |> Persistence.insert()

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

  defp wait_until_finished(worker, retries \\ 50) do
    if Persistence.incomplete(worker) != [] do
      assert retries > 0, "the jobs are not finished"
      Process.sleep(100)
      wait_until_finished(worker, retries - 1)
    end
  end

  defp put_limits(limits) do
    config = Application.get_env(:explorer, VerificationLimits) || []
    Application.put_env(:explorer, VerificationLimits, Keyword.merge(config, limits))
  end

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
    assert {:error, %Ecto.Changeset{action: :insert, errors: [contract_source_code: {error, _}], changes: changes}} =
             create_contract(attrs)

    assert %{name: "Test", compiler_version: "0.8.28"} = changes

    assert error =~ message
    assert Repo.aggregate(SmartContract, :count) == 0
  end
end
