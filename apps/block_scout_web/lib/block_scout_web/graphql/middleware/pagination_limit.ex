# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.GraphQL.Middleware.PaginationLimit do
  @moduledoc """
  Middleware to reject connection fields with a too large pagination offset.

  Relay connections are paginated with SQL `OFFSET`, which clients control through
  the `count`, `after` and `before` arguments. The database reads every skipped
  row, while the complexity analysis takes only `first` and `last` into account.
  """
  alias Absinthe.Relay.Connection
  alias Absinthe.Resolution

  @behaviour Absinthe.Middleware

  def call(%{state: :unresolved, arguments: arguments} = resolution, _config)
      when is_map_key(arguments, :first) or is_map_key(arguments, :last) do
    max_offset = Application.get_env(:block_scout_web, Api.GraphQL)[:max_offset]

    # Errors are left to the resolver: not all of them are errors there, e.g.
    # `last` without `count` is valid for connections built from a list.
    case Connection.offset_and_limit_for_query(arguments, options(arguments)) do
      {:ok, offset, _limit} when offset > max_offset ->
        Resolution.put_result(
          resolution,
          {:error, "Pagination offset is too large: offset is #{offset} and maximum is #{max_offset}."}
        )

      _ ->
        resolution
    end
  end

  def call(resolution, _config), do: resolution

  # Resolvers ignore `count` when `before` is present
  defp options(%{before: _}), do: []
  defp options(%{count: count}), do: [count: count]
  defp options(_), do: []
end
