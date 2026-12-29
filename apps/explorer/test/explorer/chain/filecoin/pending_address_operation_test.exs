# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Filecoin.PendingAddressOperationTest do
  use Explorer.DataCase
  use Utils.CompileTimeEnvHelper, chain_type: [:explorer, :chain_type]

  if @chain_type == :filecoin do
    alias Explorer.Chain.Filecoin.PendingAddressOperation

    describe "fresh_operations_page/2" do
      test "returns never fetched operations page by page" do
        [hash_1, hash_2, hash_3] = 1..3 |> Enum.map(fn _ -> insert_operation(nil) end) |> Enum.sort(:desc)
        insert_operation(DateTime.utc_now())

        assert [%{address_hash: ^hash_1}, %{address_hash: ^hash_2} = last] =
                 PendingAddressOperation.fresh_operations_page(nil, 2)

        assert [%{address_hash: ^hash_3}] = PendingAddressOperation.fresh_operations_page(last, 2)
      end

      defp insert_operation(refetch_after) do
        address = insert(:address)
        Repo.insert!(%PendingAddressOperation{address_hash: address.hash, refetch_after: refetch_after})
        address.hash
      end
    end
  end
end
