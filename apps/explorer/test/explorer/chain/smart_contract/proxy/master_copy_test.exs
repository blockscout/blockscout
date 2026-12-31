# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.SmartContract.Proxy.MasterCopyTest do
  use Explorer.DataCase

  import Mox

  alias Explorer.Chain.SmartContract.Proxy.MasterCopy

  @safe_proxy_v1_3_0 "0x608060405273ffffffffffffffffffffffffffffffffffffffff600054167fa619486e0000000000000000000000000000000000000000000000000000000060003514156050578060005260206000f35b3660008037600080366000845af43d6000803e60008114156070573d6000fd5b3d6000f3fea2646970667358221220d1429297349653a4918076d650332de1a1068c5f3e07c5c82360c277770b955264736f6c63430007060033"
  @safe_proxy_v1_5_0 "0x608060405260005463a619486e60003560e01c14156024578060601b606c5260206060f35b3660008037600080366000845af43d6000803e806040573d6000fd5b3d6000f3fea2646970667358221220e61834ebd2d8cd909d362bf67c47ef58fd665df38e6dd036ce65611101d072e964736f6c63430007060033"
  @other_contract "0x60806040526004361061"

  setup :verify_on_exit!

  describe "safe_proxy?/1" do
    test "returns true for Safe proxy bytecodes" do
      assert MasterCopy.safe_proxy?(insert(:address, contract_code: @safe_proxy_v1_3_0))
      assert MasterCopy.safe_proxy?(insert(:address, contract_code: @safe_proxy_v1_5_0))
    end

    test "returns false for other contracts" do
      refute MasterCopy.safe_proxy?(insert(:address, contract_code: @other_contract))
    end

    test "returns false for addresses without code" do
      refute MasterCopy.safe_proxy?(insert(:address))
    end
  end

  describe "quick_resolve_implementations/2" do
    test "returns the singleton address from storage slot 0 of Safe proxy" do
      proxy_address = insert(:address, contract_code: @safe_proxy_v1_3_0)
      implementation_address = insert(:address)

      expect(EthereumJSONRPC.Mox, :json_rpc, fn %{method: "eth_getStorageAt", params: [_, "0x0", "latest"]}, _options ->
        {:ok, "0x000000000000000000000000" <> Base.encode16(implementation_address.hash.bytes, case: :lower)}
      end)

      assert MasterCopy.quick_resolve_implementations(proxy_address, :master_copy) ==
               {:ok, [implementation_address.hash]}
    end

    test "returns nil for other contracts" do
      proxy_address = insert(:address, contract_code: @other_contract)

      assert MasterCopy.quick_resolve_implementations(proxy_address, :master_copy) == nil
    end
  end
end
