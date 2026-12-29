# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Transform.MintTransfersTest do
  use ExUnit.Case, async: false

  alias Indexer.Transform.MintTransfers

  @bridge_hash "0x3c798bbcf33115b42c728b8504cff11dd58736e9fa789f1cda2738db7d696b2a"

  @valid_log %{
    address_hash: "0x867305d19606aadba405ce534e303d0e225f9556",
    block_number: 137_194,
    data: "0x0000000000000000000000000000000000000000000000001bc16d674ec80000",
    first_topic: @bridge_hash,
    fourth_topic: nil,
    index: 1,
    second_topic: "0x0000000000000000000000009a4a90e2732f3fa4087b0bb4bf85c76d14833df1",
    third_topic: "0x0000000000000000000000007301cfa0e1756b71869e93d4e4dca5c7d0eb0aa6",
    transaction_hash: "0x1d5066d30ff3404a9306733136103ac2b0b989951c38df637f464f3667f8d4ee"
  }

  @valid_mint_transfer %{
    from_address_hash: "0x7301cfa0e1756b71869e93d4e4dca5c7d0eb0aa6",
    to_address_hash: "0x9a4a90e2732f3fa4087b0bb4bf85c76d14833df1",
    block_number: 137_194
  }

  defp set_chain_identity(chain_identity) do
    initial_chain_identity = Application.get_env(:explorer, :chain_identity)
    Application.put_env(:explorer, :chain_identity, chain_identity)

    on_exit(fn -> Application.put_env(:explorer, :chain_identity, initial_chain_identity) end)
  end

  describe "parse/1 with the ethereum-gnosis chain identity" do
    setup do
      set_chain_identity({:ethereum, :gnosis})
    end

    test "parses logs for fetch the mint transfer" do
      assert MintTransfers.parse([@valid_log]) == %{mint_transfers: [@valid_mint_transfer]}
    end

    test "returns an empty list when the first topic isn't the bridge hash" do
      assert MintTransfers.parse([%{@valid_log | first_topic: nil}]) == %{mint_transfers: []}
    end

    test "skips a log that has only the first topic" do
      log = %{@valid_log | second_topic: nil, third_topic: nil}

      assert MintTransfers.parse([log]) == %{mint_transfers: []}
    end

    test "skips a log that has no third topic" do
      assert MintTransfers.parse([%{@valid_log | third_topic: nil}]) == %{mint_transfers: []}
    end

    test "skips a log whose topics are not zero-padded addresses" do
      not_an_address = "0x" <> String.duplicate("ff", 32)

      assert MintTransfers.parse([%{@valid_log | second_topic: not_an_address}]) == %{mint_transfers: []}
      assert MintTransfers.parse([%{@valid_log | third_topic: not_an_address}]) == %{mint_transfers: []}
    end

    test "keeps well-formed logs next to skipped ones" do
      skipped_log = %{@valid_log | second_topic: nil, third_topic: nil, index: 0}

      assert MintTransfers.parse([skipped_log, @valid_log]) == %{mint_transfers: [@valid_mint_transfer]}
    end
  end

  describe "parse/1 with other chain identities" do
    test "returns an empty list for the ethereum chain identity" do
      set_chain_identity({:ethereum, nil})

      assert MintTransfers.parse([@valid_log]) == %{mint_transfers: []}
    end

    test "returns an empty list for the default chain identity" do
      set_chain_identity({:default, nil})

      assert MintTransfers.parse([@valid_log]) == %{mint_transfers: []}
    end

    test "does not raise on a log that has only the first topic" do
      set_chain_identity({:default, nil})
      log = %{@valid_log | second_topic: nil, third_topic: nil}

      assert MintTransfers.parse([log]) == %{mint_transfers: []}
    end
  end
end
