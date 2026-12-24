# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.MicroserviceInterfaces.MetadataTest do
  use ExUnit.Case, async: false

  alias Explorer.MicroserviceInterfaces.Metadata
  alias Plug.Conn

  setup do
    bypass = Bypass.open()
    old_metadata_env = Application.get_env(:explorer, Metadata)
    old_chain_id = Application.get_env(:block_scout_web, :chain_id)

    Application.put_env(:block_scout_web, :chain_id, 1)

    Application.put_env(
      :explorer,
      Metadata,
      Keyword.merge(old_metadata_env || [], service_url: "http://localhost:#{bypass.port}", enabled: true)
    )

    on_exit(fn ->
      Bypass.down(bypass)
      Application.put_env(:explorer, Metadata, old_metadata_env)
      Application.put_env(:block_scout_web, :chain_id, old_chain_id)
    end)

    {:ok, bypass: bypass}
  end

  describe "get_addresses_tags/1" do
    test "sends the addresses in requests of at most 100 addresses", %{bypass: bypass} do
      addresses = Enum.map(1..201, &address_hash_string/1)
      {:ok, requested} = Agent.start_link(fn -> [] end)

      Bypass.expect(bypass, "GET", "/api/v1/metadata", fn conn ->
        requested_addresses = requested_addresses(conn)
        Agent.update(requested, &[requested_addresses | &1])
        Conn.resp(conn, 200, response_body(requested_addresses))
      end)

      assert {:ok, %{"addresses" => tags}} = Metadata.get_addresses_tags(addresses)

      requests = requested |> Agent.get(& &1) |> Enum.reverse()
      assert Enum.map(requests, &length/1) == [100, 100, 1]
      assert Enum.concat(requests) == addresses
      assert tags |> Map.keys() |> Enum.sort() == addresses
      assert %{"tags" => [%{"name" => "Test", "meta" => %{}}]} = tags[List.last(addresses)]
    end

    @tag :capture_log
    test "returns an error when one of the requests fails", %{bypass: bypass} do
      addresses = Enum.map(1..101, &address_hash_string/1)

      Bypass.expect(bypass, "GET", "/api/v1/metadata", fn conn ->
        case requested_addresses(conn) do
          [_] -> Conn.resp(conn, 500, "")
          requested_addresses -> Conn.resp(conn, 200, response_body(requested_addresses))
        end
      end)

      assert {:error, _} = Metadata.get_addresses_tags(addresses)
    end
  end

  defp address_hash_string(number) do
    "0x" <> (number |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(40, "0"))
  end

  defp requested_addresses(conn) do
    %{"addresses" => addresses} = Conn.fetch_query_params(conn).query_params
    String.split(addresses, ",")
  end

  defp response_body(addresses) do
    tag = %{"name" => "Test", "tagType" => "name", "meta" => Jason.encode!(%{})}
    Jason.encode!(%{"addresses" => Map.new(addresses, &{&1, %{"tags" => [tag]}})})
  end
end
