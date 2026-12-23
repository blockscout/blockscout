# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.GraphQL.Middleware.PaginationLimit do
  @moduledoc """
  Middleware to normalize pagination arguments of connection fields, and to reject a too large offset.

  Relay connections are paginated with SQL `OFFSET`, which clients control through
  the `count`, `after` and `before` arguments. The database reads every skipped
  row, while the complexity analysis takes only `first` and `last` into account.

  The arguments are normalized before the check, so it uses the same offset as the resolvers:

    * Arguments given as `null` are dropped, as if they were omitted.
    * `before` given with `first` is replaced by a lower `first`. Absinthe Relay would start the page at
      the `before` cursor instead of ending it there. `count` is dropped as well: resolvers ignore it when
      `before` is present.
  """
  alias Absinthe.Relay.Connection
  alias Absinthe.Resolution

  @behaviour Absinthe.Middleware

  @pagination_arguments [:first, :last, :after, :before, :count]

  def call(%{state: :unresolved, arguments: arguments} = resolution, _config)
      when is_map_key(arguments, :first) or is_map_key(arguments, :last) do
    arguments = arguments |> drop_nulls() |> apply_before_to_first()

    check_offset(%{resolution | arguments: arguments})
  end

  def call(resolution, _config), do: resolution

  defp drop_nulls(arguments) do
    Map.reject(arguments, fn {name, value} -> name in @pagination_arguments and is_nil(value) end)
  end

  # Invalid cursors are left to the resolver, which returns an error for them
  defp apply_before_to_first(%{first: first, before: before} = arguments) when first >= 0 do
    with {:ok, end_offset} <- Connection.cursor_to_offset(before),
         {:ok, start_offset} <- arguments |> Map.take([:after]) |> Connection.offset() do
      arguments
      |> Map.drop([:before, :count])
      |> Map.put(:first, min(first, max(end_offset - (start_offset || 0), 0)))
    else
      _ -> arguments
    end
  end

  defp apply_before_to_first(arguments), do: arguments

  defp check_offset(%{arguments: arguments} = resolution) do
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

  # Resolvers ignore `count` when `before` is present
  defp options(%{before: _}), do: []
  defp options(%{count: count}), do: [count: count]
  defp options(_), do: []
end
