# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Celo.EpochTest do
  use Explorer.DataCase

  use Utils.CompileTimeEnvHelper, chain_identity: [:explorer, :chain_identity]

  if @chain_identity == {:optimism, :celo} do
    alias Explorer.Chain.Celo.Epoch
    alias Explorer.Chain.Import
    alias Explorer.Utility.DeferredImportQueue

    describe "stream_unfetched_epochs/3" do
      setup do
        insert_epoch(1, insert(:block, number: 10), nil)
        insert_epoch(2, insert(:block, number: 20), insert(:block, number: 22))

        :ok
      end

      test "skips an epoch while the logs of its processing blocks or of the blocks between them are deferred" do
        # neither the neighbor heights nor the other kinds matter
        defer(:logs, [9, 11, 19, 23])
        defer(:zilliqa_zrc2_tokens, [10, 21])

        assert unfetched_epoch_numbers() == [2, 1]

        Enum.each([20, 21, 22], fn block_number ->
          defer(:logs, [block_number])
          assert unfetched_epoch_numbers() == [1]

          DeferredImportQueue.dequeue(Repo, :logs, [block_number])
        end)

        defer(:logs, [10])
        assert unfetched_epoch_numbers() == [2]
      end

      test "doesn't count the skipped epochs in the limit" do
        initial_limit = Application.get_env(:indexer, :fetcher_init_limit)
        Application.put_env(:indexer, :fetcher_init_limit, 1)
        on_exit(fn -> Application.put_env(:indexer, :fetcher_init_limit, initial_limit) end)

        assert unfetched_epoch_numbers(true) == [2]

        defer(:logs, [21])
        assert unfetched_epoch_numbers(true) == [1]
      end
    end

    defp insert_epoch(number, start_processing_block, end_processing_block) do
      insert(:celo_epoch,
        number: number,
        start_processing_block_hash: start_processing_block.hash,
        end_processing_block_hash: (end_processing_block || start_processing_block).hash
      )
    end

    defp defer(kind, block_numbers), do: DeferredImportQueue.enqueue(Repo, kind, block_numbers, Import.timestamps())

    defp unfetched_epoch_numbers(limited? \\ false) do
      {:ok, numbers} = Epoch.stream_unfetched_epochs([], &[&1.number | &2], limited?)
      Enum.reverse(numbers)
    end
  end
end
