# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Plug.RateLimit do
  @moduledoc """
    Rate limiting

    By default the rate limit config is found by the request path. With the `:config_key`
    option the config stored under this key is applied on top of that, e.g. in a controller
    whose actions are not distinguishable by the path. Nothing is limited then if there is no
    such key in the config.
  """
  alias BlockScoutWeb.{AccessHelper, Endpoint, RateLimit}
  alias Plug.Conn

  def init(opts), do: opts

  def call(conn, config_key: config_key) do
    case :persistent_term.get(:rate_limit_config)[:static_match][config_key] do
      nil -> conn
      config -> apply_rate_limit(conn, config)
    end
  end

  def call(conn, _opts), do: apply_rate_limit(conn, fetch_rate_limit_config(conn))

  defp apply_rate_limit(conn, config) do
    conn
    |> handle_call(config)
    |> case do
      {:deny, _time_to_reset, _limit, _period} = result ->
        conn
        |> set_rate_limit_headers(result)
        |> set_rate_limit_headers_for_frontend(config)
        |> AccessHelper.handle_rate_limit_deny(!api_v2?(conn))

      result ->
        conn
        |> set_rate_limit_headers(result)
        |> set_rate_limit_headers_for_frontend(config)
    end
  end

  defp set_rate_limit_headers(conn, result) do
    case result do
      {:allow, -1} ->
        conn
        |> Conn.put_resp_header("x-ratelimit-limit", "-1")
        |> Conn.put_resp_header("x-ratelimit-remaining", "-1")
        |> Conn.put_resp_header("x-ratelimit-reset", "-1")

      {:allow, count, limit, period} ->
        now = System.system_time(:millisecond)
        window = div(now, period)
        expires_at = (window + 1) * period

        conn
        |> Conn.put_resp_header("x-ratelimit-limit", "#{limit}")
        |> Conn.put_resp_header("x-ratelimit-remaining", "#{limit - count}")
        |> Conn.put_resp_header("x-ratelimit-reset", "#{expires_at - now}")

      {:deny, time_to_reset, limit, _time_interval} ->
        conn
        |> Conn.put_resp_header("x-ratelimit-limit", "#{limit}")
        |> Conn.put_resp_header("x-ratelimit-remaining", "0")
        |> Conn.put_resp_header("x-ratelimit-reset", "#{time_to_reset}")
    end
  end

  defp set_rate_limit_headers_for_frontend(conn, config) do
    user_agent = RateLimit.get_user_agent(conn)
    recaptcha_disabled = Application.get_env(:block_scout_web, :recaptcha)[:is_disabled] || false

    option =
      cond do
        config[:recaptcha_to_bypass_429] && user_agent && !recaptcha_disabled -> "recaptcha"
        config[:temporary_token] && user_agent -> "temporary_token"
        !is_nil(config) -> "no_bypass"
        true -> "no_bypass"
      end

    conn
    |> Conn.put_resp_header("bypass-429-option", option)
  end

  defp handle_call(conn, config) do
    if graphql?(conn) do
      RateLimit.check_rate_limit_graphql(conn, 1)
    else
      RateLimit.rate_limit_with_config(conn, config)
    end
  end

  defp fetch_rate_limit_config(conn) do
    request_path = request_path(conn)
    config = :persistent_term.get(:rate_limit_config)

    if res = config[:static_match][request_path] do
      res
    else
      find_endpoint_config(config, conn.path_info) || config[:static_match]["default"]
    end
  end

  defp find_endpoint_config(config, request_path_parts) do
    config[:parametrized_match]
    |> Enum.find({nil, nil}, fn {key, _config} ->
      length(key) == length(request_path_parts) &&
        key |> Enum.zip(request_path_parts) |> Enum.all?(fn {k, r} -> k == r || k == ":param" end)
    end)
    |> elem(1) ||
      config[:wildcard_match]
      |> Enum.find({nil, nil}, fn {{key, length}, _config} when is_integer(length) ->
        Enum.take(request_path_parts, length) == key
      end)
      |> elem(1)
  end

  defp graphql?(conn) do
    request_path = request_path(conn)
    request_path == "api/v1/graphql" or request_path == "graphiql"
  end

  defp request_path(conn) do
    Enum.join(conn.path_info, "/")
  end

  defp api_v2?(conn) do
    # `forward` moves the matched part of the path to `script_name`, which initially contains
    # the path the endpoint is mounted on
    forwarded_path = Enum.drop(conn.script_name, length(Endpoint.script_name()))
    path_part = Enum.take(forwarded_path ++ conn.path_info, 2)
    path_part == ["api", "v2"] or path_part == ["api", "account"]
  end
end
