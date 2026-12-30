# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.VerificationLimitsTest do
  # not async because the config, the job storage and the rate limits are shared
  use BlockScoutWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Mox

  alias Explorer.Chain.Events.Subscriber
  alias Explorer.SmartContract.Solidity.PublisherWorker
  alias Explorer.SmartContract.VerificationLimits
  alias Que.{Job, Persistence}

  @source_too_large "Smart-contract source code is too large, the maximum size is 1000 bytes."
  @queue_full "Too many smart-contract verification requests are being processed, please try again later."

  setup :set_mox_global

  setup do
    # the lists of compiler versions
    stub(Explorer.Mock.TeslaAdapter, :call, fn _env, _opts -> {:error, :econnrefused} end)

    config = Application.get_env(:explorer, VerificationLimits)
    on_exit(fn -> Application.put_env(:explorer, VerificationLimits, config) end)

    Application.put_env(
      :explorer,
      VerificationLimits,
      Keyword.merge(config, max_source_size: 1_000, max_queue_size: 2_000)
    )

    {:ok, address: insert(:contract_address), large_source: String.duplicate("a", 1_001)}
  end

  describe "large source code is rejected by" do
    test "API v2", %{conn: conn, address: address, large_source: large_source} do
      base = "/api/v2/smart-contracts/#{address.hash}/verification/via"
      upload = upload(large_source)

      requests = [
        {"flattened-code", %{"compiler_version" => "", "source_code" => large_source}},
        {"standard-input", %{"compiler_version" => "", "files" => %{"0" => upload}}},
        {"multi-part",
         %{
           "compiler_version" => "",
           "evm_version" => "default",
           "files" => %{"0" => upload},
           "is_optimization_enabled" => false
         }},
        {"vyper-code", %{"compiler_version" => "", "source_code" => large_source}},
        {"vyper-standard-input", %{"compiler_version" => "", "files" => %{"0" => upload}}}
      ]

      for {method, params} <- requests do
        response = conn |> post("#{base}/#{method}", params) |> json_response(413)
        assert {method, response} == {method, %{"message" => @source_too_large}}
      end
    end

    test "RPC API", %{conn: conn, address: address, large_source: large_source} do
      requests = [
        %{
          "action" => "verify",
          "addressHash" => to_string(address.hash),
          "name" => "Test",
          "compilerVersion" => "v0.8.19",
          "optimization" => "false",
          "contractSourceCode" => large_source
        },
        %{
          "action" => "verify_vyper_contract",
          "addressHash" => to_string(address.hash),
          "name" => "Test",
          "compilerVersion" => "v0.3.10",
          "contractSourceCode" => large_source
        },
        %{
          "action" => "verifysourcecode",
          "codeformat" => "solidity-standard-json-input",
          "contractaddress" => to_string(address.hash),
          "contractname" => "Test",
          "compilerversion" => "v0.8.19",
          "sourceCode" => large_source
        }
      ]

      for params <- requests do
        response = conn |> post("/api", Map.put(params, "module", "contract")) |> json_response(200)
        assert %{"status" => "0", "message" => @source_too_large} = response
      end
    end

    test "API v1", %{conn: conn, address: address, large_source: large_source} do
      params = %{"address_hash" => to_string(address.hash), "contract_source_code" => large_source}

      response = conn |> post("/api/v1/verified_smart_contracts", params) |> response(413)
      assert JSON.decode!(response) == %{"error" => @source_too_large}
    end

    test "the old UI, which gets the error by the event", %{conn: conn, address: address, large_source: large_source} do
      Subscriber.to(:contract_verification_result, :on_demand)
      address_hash = to_string(address.hash)

      params = %{
        "smart_contract" => %{"address_hash" => address_hash, "contract_source_code" => large_source},
        "external_libraries" => %{}
      }

      assert conn |> post("/verify_smart_contract/contract_verifications", params) |> response(204)

      assert_receive {:chain_event, :contract_verification_result, :on_demand,
                      {^address_hash, {:error, %Ecto.Changeset{errors: [files: {@source_too_large, []}]}}, _conn}},
                     5_000
    end
  end

  test "requests are rejected when the queue is full", %{conn: conn, address: address} do
    jobs = for _ <- 1..2, do: PublisherWorker |> Job.new({String.duplicate("a", 1_000)}) |> Persistence.insert()
    on_exit(fn -> Enum.each(jobs, &Persistence.destroy(&1.id)) end)

    params = %{"compiler_version" => "", "source_code" => "contract Test {}"}

    capture_log(fn ->
      assert conn
             |> post("/api/v2/smart-contracts/#{address.hash}/verification/via/flattened-code", params)
             |> json_response(503) == %{"message" => @queue_full}
    end)
  end

  describe "verification rate limit" do
    setup do
      rate_limit = Application.get_env(:block_scout_web, :api_rate_limit)
      recaptcha = Application.get_env(:block_scout_web, :recaptcha)
      config = :persistent_term.get(:rate_limit_config)

      on_exit(fn ->
        Application.put_env(:block_scout_web, :api_rate_limit, rate_limit)
        Application.put_env(:block_scout_web, :recaptcha, recaptcha)
        :persistent_term.put(:rate_limit_config, config)
        :ets.delete_all_objects(BlockScoutWeb.RateLimit.Hammer.ETS)
      end)

      :ets.delete_all_objects(BlockScoutWeb.RateLimit.Hammer.ETS)
      Application.put_env(:block_scout_web, :api_rate_limit, Keyword.put(rate_limit, :disabled, false))
      Application.put_env(:block_scout_web, :recaptcha, Keyword.put(recaptcha, :is_disabled, false))

      assert config[:static_match]["smart-contract-verification"][:ip] == %{limit: 30, period: 60_000}

      :persistent_term.put(
        :rate_limit_config,
        put_in(config, [:static_match, "smart-contract-verification", :ip, :limit], 1)
      )
    end

    test "is shared by the APIs and doesn't affect the other requests", %{conn: conn} do
      contract = insert(:smart_contract, partially_verified: false)
      v2_path = "/api/v2/smart-contracts/#{contract.address_hash}/verification/via/flattened-code"
      v2_params = %{"compiler_version" => "", "source_code" => ""}
      rpc_params = %{"module" => "contract", "action" => "verify", "addressHash" => to_string(contract.address_hash)}

      assert conn |> post(v2_path, v2_params) |> json_response(200) == %{"message" => "Already verified"}

      assert %{"message" => "Too many requests" <> _} = conn |> post(v2_path, v2_params) |> json_response(429)
      assert %{"message" => "Too many requests" <> _} = conn |> post("/api", rpc_params) |> json_response(429)

      assert conn |> get("/api/v2/smart-contracts/verification/config") |> json_response(200)
      getabi_params = %{"module" => "contract", "action" => "getabi", "address" => to_string(contract.address_hash)}
      assert conn |> get("/api", getabi_params) |> json_response(200)
    end
  end

  defp upload(content) do
    path = Path.join(System.tmp_dir!(), "verification_limits_#{System.unique_integer([:positive])}.json")
    File.write!(path, content)
    on_exit(fn -> File.rm(path) end)

    %Plug.Upload{path: path, filename: "input.json", content_type: "application/json"}
  end
end
