# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Optimism.SuperchainConfigTest do
  use Explorer.DataCase, async: false

  import ExUnit.CaptureLog

  alias Explorer.Chain.Optimism.SuperchainConfig

  @toml_factory "0xE5965Ab5962eDc7477C8520243A95517CD252fA9"
  @env_factory "0x05F9613aDB30026FFd634f38e5C4dFd30a197Fa1"
  @toml_batcher "0x8F23BB38F531600e5d8FDDaAEC41F13FaB46E98c"
  @env_batcher "0x64EDa4F93314ECd619bd4f79D8d1F8112A4E6e16"

  setup do
    original_env = Application.get_env(:indexer, Indexer.Fetcher.Optimism, [])

    on_exit(fn ->
      Application.put_env(:indexer, Indexer.Fetcher.Optimism, original_env)
    end)

    toml_path =
      Path.join(System.tmp_dir!(), "superchain_config_test_#{System.unique_integer([:positive])}.toml")

    File.write!(toml_path, """
    name = "Test Chain"

    [addresses]
    SystemConfigProxy = "0x229047fed2591dbec1eF1118d64F7aF3dB9EB290"
    DisputeGameFactoryProxy = "#{@toml_factory}"
    """)

    on_exit(fn -> File.rm(toml_path) end)

    %{toml_path: toml_path}
  end

  describe "optimism_l1_dispute_game_factory_contract/0" do
    test "takes DisputeGameFactoryProxy from the Superchain config when the env is not set", %{toml_path: toml_path} do
      put_optimism_env(superchain_config_file_path: toml_path, optimism_l1_dispute_game_factory: nil)

      assert :ok = SuperchainConfig.refresh()
      assert SuperchainConfig.optimism_l1_dispute_game_factory_contract() == String.downcase(@toml_factory)
    end

    test "prefers the explicit env value over the Superchain config", %{toml_path: toml_path} do
      put_optimism_env(superchain_config_file_path: toml_path, optimism_l1_dispute_game_factory: @env_factory)

      assert :ok = SuperchainConfig.refresh()
      assert SuperchainConfig.optimism_l1_dispute_game_factory_contract() == String.downcase(@env_factory)
    end

    test "returns nil when neither the env nor the Superchain config defines the address" do
      put_optimism_env(superchain_config_file_path: nil, optimism_l1_dispute_game_factory: nil)

      assert :ok = SuperchainConfig.refresh()
      assert is_nil(SuperchainConfig.optimism_l1_dispute_game_factory_contract())
    end
  end

  describe "batch submitter" do
    setup %{toml_path: toml_path} do
      original_batch_env = Application.get_env(:indexer, Indexer.Fetcher.Optimism.TransactionBatch)

      on_exit(fn ->
        Application.put_env(:indexer, Indexer.Fetcher.Optimism.TransactionBatch, original_batch_env || [])
      end)

      File.write!(toml_path, """
      name = "Test Chain"

      [genesis.system_config]
      batcherAddress = "#{@toml_batcher}"
      """)

      put_optimism_env(superchain_config_file_path: toml_path)

      :ok
    end

    test "does not expose the TOML genesis batcher as the configured submitter" do
      put_batch_env(submitter: nil)

      assert :ok = SuperchainConfig.refresh()
      assert is_nil(SuperchainConfig.optimism_l1_batch_submitter())
      assert SuperchainConfig.optimism_l1_batch_submitter_genesis() == String.downcase(@toml_batcher)
    end

    test "returns the env value as the configured submitter" do
      put_batch_env(submitter: @env_batcher)

      assert :ok = SuperchainConfig.refresh()
      assert SuperchainConfig.optimism_l1_batch_submitter() == String.downcase(@env_batcher)
      assert SuperchainConfig.optimism_l1_batch_submitter_genesis() == String.downcase(@toml_batcher)
    end

    test "clears a previously persisted TOML batcher from the configured submitter key" do
      Explorer.Application.Constants.set_constant_value("optimism_l1_batch_submitter", String.downcase(@toml_batcher))
      put_batch_env(submitter: nil)

      assert :ok = SuperchainConfig.refresh()
      assert is_nil(SuperchainConfig.optimism_l1_batch_submitter())
    end
  end

  describe "local Superchain config file validation" do
    test "ignores a file with an extension other than .toml", %{toml_path: toml_path} do
      txt_path = Path.rootname(toml_path) <> ".txt"
      File.cp!(toml_path, txt_path)
      on_exit(fn -> File.rm(txt_path) end)

      put_optimism_env(superchain_config_file_path: txt_path, optimism_l1_dispute_game_factory: nil)

      log = capture_log(fn -> assert :ok = SuperchainConfig.refresh() end)

      assert log =~ "invalid_file_extension"
      assert is_nil(SuperchainConfig.optimism_l1_dispute_game_factory_contract())
    end

    test "ignores a .toml file whose content is not valid TOML", %{toml_path: toml_path} do
      File.write!(toml_path, """
      root:x:0:0:root:/root:/bin/bash
      DisputeGameFactoryProxy = "#{@toml_factory}"
      """)

      put_optimism_env(superchain_config_file_path: toml_path, optimism_l1_dispute_game_factory: nil)

      log = capture_log(fn -> assert :ok = SuperchainConfig.refresh() end)

      assert log =~ "invalid_toml_content"
      refute log =~ "root:x"
      assert is_nil(SuperchainConfig.optimism_l1_dispute_game_factory_contract())
    end
  end

  defp put_optimism_env(overrides) do
    env =
      :indexer
      |> Application.get_env(Indexer.Fetcher.Optimism, [])
      |> Keyword.merge(overrides)

    Application.put_env(:indexer, Indexer.Fetcher.Optimism, env)
  end

  defp put_batch_env(overrides) do
    env =
      (Application.get_env(:indexer, Indexer.Fetcher.Optimism.TransactionBatch) || [])
      |> Keyword.merge(overrides)

    Application.put_env(:indexer, Indexer.Fetcher.Optimism.TransactionBatch, env)
  end
end
