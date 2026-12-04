# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Transform.Blocks.Clique do
  @moduledoc """
  Handles block transforms for Clique chain.

  The miner of a Clique block is recovered from the sealer signature stored in
  `extra_data`, because the header `miner` field is used for validator voting.

  Blocks with `difficulty == 0` are post-merge proof-of-stake blocks of a chain
  that migrated from Clique. They carry no seal, and their header `miner` is
  already the fee recipient, so they are returned unchanged.
  """

  alias Indexer.Transform.Blocks

  @behaviour Blocks

  @impl Blocks
  def transform(%{number: 0} = block), do: block

  def transform(%{difficulty: 0} = block), do: block

  def transform(block) when is_map(block) do
    miner_address = Blocks.signer(block)

    %{block | miner_hash: miner_address}
  end
end
