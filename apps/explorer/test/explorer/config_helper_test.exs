# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule ConfigHelperTest do
  use ExUnit.Case

  setup do
    current_env_vars = System.get_env()
    clear_env_variables()

    on_exit(fn ->
      System.put_env(current_env_vars)
    end)
  end

  describe "parse_urls_list/3" do
    test "common case" do
      System.put_env("ETHEREUM_JSONRPC_HTTP_URLS", "test")
      assert ConfigHelper.parse_urls_list(:http) == ["test"]
    end

    test "using defined default" do
      System.put_env("ETHEREUM_JSONRPC_HTTP_URL", "test")
      refute System.get_env("ETHEREUM_JSONRPC_ETH_CALL_URLS")
      refute System.get_env("ETHEREUM_JSONRPC_ETH_CALL_URL")
      assert ConfigHelper.parse_urls_list(:eth_call) == ["test"]
    end

    test "using defined fallback default" do
      System.put_env("ETHEREUM_JSONRPC_FALLBACK_HTTP_URL", "test")
      refute System.get_env("ETHEREUM_JSONRPC_FALLBACK_ETH_CALL_URLS")
      refute System.get_env("ETHEREUM_JSONRPC_FALLBACK_ETH_CALL_URL")

      assert ConfigHelper.parse_urls_list(:fallback_eth_call) == ["test"]
    end

    test "base http urls are used if fallback is not provided" do
      System.put_env("ETHEREUM_JSONRPC_HTTP_URL", "test")
      refute System.get_env("ETHEREUM_JSONRPC_FALLBACK_TRACE_URLS")
      refute System.get_env("ETHEREUM_JSONRPC_FALLBACK_TRACE_URL")

      assert ConfigHelper.parse_urls_list(:fallback_trace) == ["test"]
    end
  end

  describe "parse_integer_or_nil_env_var!/1" do
    test "returns nil when the env var is unset or blank" do
      System.delete_env("INDEXER_BLOCK_REWARD_LAST_BLOCK")
      assert ConfigHelper.parse_integer_or_nil_env_var!("INDEXER_BLOCK_REWARD_LAST_BLOCK") == nil

      System.put_env("INDEXER_BLOCK_REWARD_LAST_BLOCK", " ")
      assert ConfigHelper.parse_integer_or_nil_env_var!("INDEXER_BLOCK_REWARD_LAST_BLOCK") == nil
    end

    test "parses a non-negative integer" do
      System.put_env("INDEXER_BLOCK_REWARD_LAST_BLOCK", " 15537393 ")
      assert ConfigHelper.parse_integer_or_nil_env_var!("INDEXER_BLOCK_REWARD_LAST_BLOCK") == 15_537_393

      System.put_env("INDEXER_BLOCK_REWARD_LAST_BLOCK", "0")
      assert ConfigHelper.parse_integer_or_nil_env_var!("INDEXER_BLOCK_REWARD_LAST_BLOCK") == 0
    end

    test "raises on anything else" do
      for value <- ["15_537_393", "0xed14f1", "-1", "last"] do
        System.put_env("INDEXER_BLOCK_REWARD_LAST_BLOCK", value)

        assert_raise RuntimeError,
                     "INDEXER_BLOCK_REWARD_LAST_BLOCK must be a non-negative integer, got: #{value}",
                     fn ->
                       ConfigHelper.parse_integer_or_nil_env_var!("INDEXER_BLOCK_REWARD_LAST_BLOCK")
                     end
      end
    end
  end

  describe "parse_path_env_var/2" do
    test "common case" do
      System.put_env("NFT_MEDIA_HANDLER_BUCKET_FOLDER", "test")
      assert ConfigHelper.parse_path_env_var("NFT_MEDIA_HANDLER_BUCKET_FOLDER") == "/test"
    end

    test "don't use defined default" do
      System.put_env("NFT_MEDIA_HANDLER_BUCKET_FOLDER", "test")
      assert ConfigHelper.parse_path_env_var("NFT_MEDIA_HANDLER_BUCKET_FOLDER", "default") == "/test"
    end

    test "don't prepend / if path already has it" do
      System.put_env("NFT_MEDIA_HANDLER_BUCKET_FOLDER", "/test")
      assert ConfigHelper.parse_path_env_var("NFT_MEDIA_HANDLER_BUCKET_FOLDER", "default") == "/test"
    end

    test "using defined fallback default" do
      System.delete_env("NFT_MEDIA_HANDLER_BUCKET_FOLDER")
      assert ConfigHelper.parse_path_env_var("NFT_MEDIA_HANDLER_BUCKET_FOLDER", "default") == "/default"
    end

    test "invalid path" do
      System.put_env("NFT_MEDIA_HANDLER_BUCKET_FOLDER", "//test")

      assert_raise RuntimeError, "Invalid path in environment variable NFT_MEDIA_HANDLER_BUCKET_FOLDER: //test", fn ->
        ConfigHelper.parse_path_env_var("NFT_MEDIA_HANDLER_BUCKET_FOLDER")
      end
    end

    test "invalid path with default" do
      System.put_env("NFT_MEDIA_HANDLER_BUCKET_FOLDER", "//test")

      assert_raise RuntimeError, "Invalid path in environment variable NFT_MEDIA_HANDLER_BUCKET_FOLDER: //test", fn ->
        ConfigHelper.parse_path_env_var("NFT_MEDIA_HANDLER_BUCKET_FOLDER", "default")
      end
    end

    test "empty path with default" do
      System.delete_env("NFT_MEDIA_HANDLER_BUCKET_FOLDER")
      assert ConfigHelper.parse_path_env_var("NFT_MEDIA_HANDLER_BUCKET_FOLDER", "default") == "/default"
    end

    test "nil path" do
      System.delete_env("NFT_MEDIA_HANDLER_BUCKET_FOLDER")
      assert ConfigHelper.parse_path_env_var("NFT_MEDIA_HANDLER_BUCKET_FOLDER") == nil
    end

    test "nil path with default" do
      System.delete_env("NFT_MEDIA_HANDLER_BUCKET_FOLDER")
      assert ConfigHelper.parse_path_env_var("NFT_MEDIA_HANDLER_BUCKET_FOLDER", "default") == "/default"
    end
  end

  describe "chain identity" do
    test "ethereum-gnosis keeps the ethereum chain type and the Beacon repo" do
      System.put_env("CHAIN_TYPE", "ethereum-gnosis")

      assert ConfigHelper.chain_identity() == {:ethereum, :gnosis}
      assert ConfigHelper.chain_type() == :ethereum
      assert Explorer.Repo.Beacon in ConfigHelper.repos()
    end

    test "ethereum has no variant" do
      System.put_env("CHAIN_TYPE", "ethereum")

      assert ConfigHelper.chain_identity() == {:ethereum, nil}
      assert Explorer.Repo.Beacon in ConfigHelper.repos()
    end
  end

  defp clear_env_variables do
    System.delete_env("ETHEREUM_JSONRPC_HTTP_URLS")
    System.delete_env("ETHEREUM_JSONRPC_HTTP_URL")
    System.delete_env("ETHEREUM_JSONRPC_TRACE_URLS")
    System.delete_env("ETHEREUM_JSONRPC_TRACE_URL")
    System.delete_env("ETHEREUM_JSONRPC_ETH_CALL_URLS")
    System.delete_env("ETHEREUM_JSONRPC_ETH_CALL_URL")
    System.delete_env("ETHEREUM_JSONRPC_FALLBACK_HTTP_URLS")
    System.delete_env("ETHEREUM_JSONRPC_FALLBACK_HTTP_URL")
    System.delete_env("ETHEREUM_JSONRPC_FALLBACK_TRACE_URLS")
    System.delete_env("ETHEREUM_JSONRPC_FALLBACK_TRACE_URL")
    System.delete_env("ETHEREUM_JSONRPC_FALLBACK_ETH_CALL_URLS")
    System.delete_env("ETHEREUM_JSONRPC_FALLBACK_ETH_CALL_URL")
  end
end
