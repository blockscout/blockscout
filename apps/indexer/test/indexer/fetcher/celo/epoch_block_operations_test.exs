# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.Celo.EpochBlockOperationsTest do
  use EthereumJSONRPC.Case, async: false
  use Explorer.DataCase

  use Utils.CompileTimeEnvHelper, chain_identity: [:explorer, :chain_identity]

  if @chain_identity == {:optimism, :celo} do
    import Explorer.QuerySources, only: [with_query_sources: 1]

    alias Explorer.Chain.Celo.Epoch
    alias Explorer.Chain.Import
    alias Explorer.Utility.DeferredImportQueue
    alias Indexer.Fetcher.Celo.EpochBlockOperations

    setup do
      epochs =
        Enum.map(1..3, fn number ->
          block = insert(:block, number: number * 10)

          insert(:celo_epoch,
            number: number,
            start_processing_block_hash: block.hash,
            end_processing_block_hash: block.hash
          )
        end)

      DeferredImportQueue.enqueue(Repo, :logs, [20], Import.timestamps())

      %{epochs: epochs}
    end

    describe "init/3" do
      test "skips the epochs with deferred logs and makes no queries per epoch", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        {numbers, sources} =
          with_query_sources(fn ->
            EpochBlockOperations.init([], &[&1.number | &2], json_rpc_named_arguments)
          end)

        assert numbers == [1, 3]
        assert sources |> Enum.reject(&is_nil/1) |> Enum.uniq() == ["celo_epochs"]
      end
    end

    describe "run/2" do
      test "leaves the epoch unfetched while the logs of its processing blocks are deferred", %{
        epochs: [_, epoch, _],
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        # no expectations: any request to the node fails the test
        assert EpochBlockOperations.run([epoch], json_rpc_named_arguments) == :ok
        assert %Epoch{fetched?: false} = Repo.get(Epoch, epoch.number)
      end
    end
  end
end
