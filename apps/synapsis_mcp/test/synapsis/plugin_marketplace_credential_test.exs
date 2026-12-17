defmodule Synapsis.PluginMarketplaceCredentialTest do
  use ExUnit.Case, async: false

  import Plug.Conn

  alias Backplane.McpProtocol.Transport.StreamableHTTP.RequestHeaders
  alias Backplane.PluginProtocol.Archive
  alias Synapsis.{Config.Store, Credentials, MCPConfigs, PluginMarketplace}
  alias Synapsis.MCP.Transport

  @registry "/marketplaces/backplane"
  @protocol @registry <> "/plugin-protocol/v1"
  @schema "https://agent-plugins.org/schemas/1.0.0/"

  test "component bindings persist for exactly one installed endpoint and follow its lifecycle" do
    server = Gaoxy.Test.open()
    registry_url = Gaoxy.Test.url(server, @registry)
    url = Gaoxy.Test.url(server, "/mcp?tenant=one")
    other_url = Gaoxy.Test.url(server, "/mcp?tenant=two")
    {:ok, registry_key} = Credentials.create(%{name: "Registry", key: "catalog-token"})
    {:ok, mcp_key} = Credentials.create(%{name: "Runtime", key: "component-token"})
    plugin_id = Ecto.UUID.generate()

    releases = [
      release(plugin_id, "1.0.0", url),
      release(plugin_id, "2.0.0", url),
      release(plugin_id, "3.0.0", other_url)
    ]

    stub_registry_and_mcp(server, releases)

    [one, two, three] = Enum.map(releases, &elem(&1, 0))
    assert {:ok, _} = PluginMarketplace.configure(registry_url, registry_key.id)
    assert {:ok, record} = install(registry_url, one)

    on_exit(fn ->
      PluginMarketplace.uninstall(record["id"])
      Store.delete(:plugin, "backplane-marketplace")
      Credentials.delete(registry_key.id)
      Credentials.delete(mcp_key.id)
    end)

    source = component(record, url)
    other = component(record, url <> "&second=1")
    assert_discovered("tenant=one")
    assert_discovered("tenant=one&second=1")
    assert authorization(source["id"]) == []
    assert {:error, :credential_unavailable} = bind(record, source, Ecto.UUID.generate())
    assert {:ok, _} = bind(record, source, mcp_key.id)
    assert_discovered("tenant=one", ["Bearer component-token"])
    assert :ok = Store.reload(:plugin)
    [installed] = PluginMarketplace.installed() |> Enum.filter(&(&1["id"] == record["id"]))
    assert component(installed, url)["config"]["plugin_credential_id"] == mcp_key.id
    assert authorization(source["id"]) == ["Bearer component-token"]
    assert authorization(other["id"]) == []
    assert {:streamable_http, opts} = Transport.build(MCPConfigs.get(source["id"]))
    assert opts[:http_options][:allowed_origin] == url
    assert opts[:headers] == %{"x-extra" => "kept"}
    refute inspect(opts) =~ "component-token"
    assert {:ok, %{"authorization" => "Bearer component-token"}} = request_headers(opts)

    config = MCPConfigs.get(source["id"])

    {:streamable_http, mixed_case} =
      Transport.build(%{config | headers: %{"aUtHoRiZaTiOn" => "package-value"}})

    assert mixed_case[:headers] == %{}
    assert {:ok, %{"authorization" => "Bearer component-token"}} = request_headers(mixed_case)

    {:ok, _} = PluginMarketplace.set_enabled(record["id"], false)
    refute MCPConfigs.get(source["id"])
    assert {:error, :credential_unavailable} = request_headers(opts)
    assert {:error, {:in_use, [%{kind: :plugin_mcp}]}} = Credentials.delete(mcp_key.id)
    {:ok, _} = PluginMarketplace.set_enabled(record["id"], true)
    assert_discovered("tenant=one", ["Bearer component-token"])
    assert_discovered("tenant=one&second=1")
    {:ok, upgraded} = install(registry_url, two)
    assert_discovered("tenant=one", ["Bearer component-token"])
    assert_discovered("tenant=one&second=1")
    assert component(upgraded, url)["id"] == source["id"]
    assert authorization(source["id"]) == ["Bearer component-token"]

    {:streamable_http, current} = Transport.build(MCPConfigs.get(source["id"]))
    assert {:ok, %{"authorization" => "Bearer component-token"}} = request_headers(current)
    {:ok, _} = Credentials.update(mcp_key.id, %{key: "rotated-component-token"})
    assert_discovered("tenant=one", ["Bearer rotated-component-token"])

    assert {:ok, %{"authorization" => "Bearer rotated-component-token"}} =
             request_headers(current)

    assert {:ok, _} = bind(record, source, "")
    assert_discovered("tenant=one")
    assert {:error, :credential_unavailable} = request_headers(current)
    assert authorization(source["id"]) == []
    assert {:ok, _} = bind(record, source, mcp_key.id)
    assert_discovered("tenant=one", ["Bearer rotated-component-token"])
    {:ok, moved} = install(registry_url, three)
    assert_discovered("tenant=two")
    assert_discovered("tenant=two&second=1")
    new_source = component(moved, other_url)
    assert new_source["id"] == source["id"]
    assert authorization(new_source["id"]) == []
    assert {:error, :component_changed} = bind(record, source, mcp_key.id)
    assert {:ok, _} = bind(record, new_source, mcp_key.id)
    assert_discovered("tenant=two", ["Bearer rotated-component-token"])
    assert {:error, :credential_unavailable} = request_headers(current)
    {:streamable_http, moved_opts} = Transport.build(MCPConfigs.get(new_source["id"]))

    receipt = File.read!(Store.file_path(:plugin))
    refute receipt =~ "catalog-token"
    refute receipt =~ "component-token"
    assert :ok = PluginMarketplace.uninstall(record["id"])
    assert {:error, :credential_unavailable} = request_headers(moved_opts)
    refute MCPConfigs.get(source["id"])
    assert Credentials.references(mcp_key.id) == []
    assert {:ok, "rotated-component-token"} = Credentials.resolve(mcp_key.id)
  end

  test "one MCP can stay disabled through plugin re-enable and upgrade without affecting siblings" do
    server = Gaoxy.Test.open()
    registry_url = Gaoxy.Test.url(server, @registry)
    url = Gaoxy.Test.url(server, "/mcp?tenant=one")
    next_url = Gaoxy.Test.url(server, "/mcp?tenant=two")
    {:ok, registry_key} = Credentials.create(%{name: "Registry", key: "catalog-token"})
    plugin_id = Ecto.UUID.generate()
    releases = [release(plugin_id, "1.0.0", url), release(plugin_id, "2.0.0", next_url)]
    stub_registry_and_mcp(server, releases)
    [one, two] = Enum.map(releases, &elem(&1, 0))
    assert {:ok, _} = PluginMarketplace.configure(registry_url, registry_key.id)
    assert {:ok, record} = install(registry_url, one)

    on_exit(fn ->
      PluginMarketplace.uninstall(record["id"])
      Store.delete(:plugin, "backplane-marketplace")
      Credentials.delete(registry_key.id)
    end)

    source = component(record, url)
    other = component(record, url <> "&second=1")
    id = source["id"]
    assert_discovered("tenant=one")
    assert_discovered("tenant=one&second=1")

    assert {:ok, changed} = PluginMarketplace.set_mcp_enabled(id, false)
    assert changed == Map.put(source, "enabled", false)
    assert {:ok, disabled} = Store.get(:plugin, record["id"])
    assert Map.delete(disabled, "mcp") == Map.delete(record, "mcp")
    assert component(disabled, url) == changed
    assert component(disabled, other["url"]) == other
    assert :ok = Store.reload(:plugin)
    refute MCPConfigs.get(id).enabled
    assert MCPConfigs.get(other["id"]).enabled
    assert :ok = Synapsis.MCP.stop(source["name"])

    assert {:ok, _} = PluginMarketplace.set_enabled(record["id"], false)
    assert {:error, :not_found} = PluginMarketplace.set_mcp_enabled(id, true)
    assert {:ok, _} = PluginMarketplace.set_enabled(record["id"], true)
    assert_discovered("tenant=one&second=1")
    refute MCPConfigs.get(id).enabled

    assert {:ok, upgraded} = install(registry_url, two)
    assert_discovered("tenant=two&second=1")
    assert %{"id" => ^id, "enabled" => false} = component(upgraded, next_url)
    assert {:ok, _} = PluginMarketplace.set_mcp_enabled(id, true)
    assert MCPConfigs.get(id).enabled
    refute_receive {:discovered, _, _}, 200
    refute source["name"] in Synapsis.MCP.list()
  end

  defp stub_registry_and_mcp(server, releases) do
    owner = self()

    Gaoxy.Test.stub(server, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = read_body(conn)
      request = JSON.decode!(body)

      case request["method"] do
        "initialize" ->
          rpc_reply(conn, request, %{
            protocolVersion: request["params"]["protocolVersion"],
            serverInfo: %{name: "receipt", version: "1"},
            capabilities: %{tools: %{}}
          })

        "tools/list" ->
          conn = conn |> rpc_reply(request, %{tools: []}) |> send_resp()
          send(owner, {:discovered, conn.query_string, get_req_header(conn, "authorization")})
          conn

        _notification ->
          resp(conn, 202, "")
      end
    end)

    Gaoxy.Test.stub(server, "GET", @protocol <> "/resolve", fn conn ->
      assert get_req_header(conn, "authorization") == ["Bearer catalog-token"]
      id = fetch_query_params(conn).query_params["release_id"]
      {descriptor, _} = Enum.find(releases, fn {release, _} -> release["release_id"] == id end)
      resp(conn, 200, JSON.encode!(descriptor))
    end)

    for {descriptor, bytes} <- releases do
      Gaoxy.Test.stub(
        server,
        "GET",
        @protocol <> "/artifacts/" <> descriptor["artifact_digest"],
        fn conn ->
          assert get_req_header(conn, "authorization") == ["Bearer catalog-token"]
          resp(conn, 200, bytes)
        end
      )
    end
  end

  defp assert_discovered(query, authorization \\ []) do
    assert_receive {:discovered, ^query, ^authorization}, 5_000
  end

  defp rpc_reply(conn, request, result) do
    conn
    |> put_resp_content_type("application/json")
    |> resp(200, JSON.encode!(%{jsonrpc: "2.0", id: request["id"], result: result}))
  end

  defp bind(record, component, credential) do
    PluginMarketplace.bind_mcp_credential(
      record["id"],
      component["id"],
      component["url"],
      credential
    )
  end

  defp component(record, url), do: Enum.find(record["mcp"], &(&1["url"] == url))

  defp authorization(id) do
    {:streamable_http, opts} = Transport.build(MCPConfigs.get(id))
    {:ok, headers} = request_headers(opts)
    for {"authorization", value} <- headers, do: value
  end

  defp request_headers(opts), do: RequestHeaders.resolve(opts[:headers], opts[:headers_provider])

  defp install(url, release) do
    PluginMarketplace.install(
      url,
      release["plugin_id"],
      release["release_id"],
      release["artifact_digest"]
    )
  end

  defp release(plugin_id, version, url) do
    manifest = %{
      "$schema" => @schema <> "plugin.schema.json",
      "name" => "bound-demo",
      "version" => version
    }

    mcp = %{"type" => "streamable-http", "url" => url, "headers" => %{"x-extra" => "kept"}}

    {:ok, bytes} =
      Archive.pack(%{
        "plugin.json" => JSON.encode!(manifest),
        "mcp.json" =>
          JSON.encode!(%{
            "$schema" => @schema <> "mcp.schema.json",
            "mcpServers" => %{"echo" => mcp, "other" => %{mcp | "url" => url <> "&second=1"}}
          })
      })

    {%{
       "plugin_id" => plugin_id,
       "release_id" => Ecto.UUID.generate(),
       "artifact_digest" => Archive.digest(bytes),
       "name" => manifest["name"],
       "manifest" => manifest,
       "upstream_version" => version
     }, bytes}
  end
end
