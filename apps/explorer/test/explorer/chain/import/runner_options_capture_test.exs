# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Import.RunnerOptionsCaptureTest do
  # The `options` given to `c:Explorer.Chain.Import.Runner.run/3` carry the raw params of every runner in the
  # import. The returned `Ecto.Multi` is run in a separate import task, so whatever its closures capture is copied
  # into that task: a closure that captures `options` copies the params of all runners.
  use ExUnit.Case, async: true

  alias Ecto.Multi
  alias Explorer.Chain.Import.Runner.{Addresses, Blocks, Tokens}

  for runner <- [Addresses, Blocks, Tokens] do
    test "#{inspect(runner)}.run/3 does not capture the params of other runners" do
      runner = unquote(runner)
      marker = :crypto.strong_rand_bytes(64)

      options = %{
        :timestamps => %{inserted_at: DateTime.utc_now(), updated_at: DateTime.utc_now()},
        runner.option_key() => %{params: [], fields_to_update: [:name]},
        :logs => %{params: [%{data: marker}]}
      }

      multi = runner.run(Multi.new(), [], options)

      # Serializing a closure serializes the variables it captured.
      assert :binary.match(:erlang.term_to_binary(multi), marker) == :nomatch
    end
  end
end
