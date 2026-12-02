defmodule SynapsisWeb.PluginMarketplaceLiveTest do
  use SynapsisWeb.ConnCase

  alias Backplane.PluginProtocol.Archive
  alias Synapsis.{Config.Store, Credentials, MCP, MCPConfigs, PluginMarketplace, Skills}

  @prefix "/marketplaces/backplane/synapsis/plugin-protocol/v1"
  @schema "https://agent-plugins.org/schemas/1.0.0/"

  setup do
    Synapsis.DataCase.clear_config_store(:plugin)

    on_exit(fn ->
      for record <- PluginMarketplace.installed(), do: PluginMarketplace.uninstall(record["id"])
      Synapsis.DataCase.clear_config_store(:plugin)
    end)

    server = Gaoxy.Test.open()
    url = Gaoxy.Test.url(server, "/marketplaces/backplane/synapsis")
    %{server: server, url: url}
  end

  test "discovers a package in Plugins and persists enable, disable and re-enable", ctx do
    {:ok, credential} = Credentials.create(%{name: Ecto.UUID.generate(), key: "fixture-token"})
    on_exit(fn -> Credentials.delete(credential.id) end)
    {release, archive} = package(Ecto.UUID.generate(), "1.0.0", ctx.url)

    Gaoxy.Test.expect_once(ctx.server, "GET", @prefix <> "/catalog", fn conn ->
      assert get_req_header(conn, "authorization") == ["Bearer fixture-token"]
      json(conn, %{"data" => [release]})
    end)

    publish(ctx.server, [{release, fn -> archive end}])
    {:ok, view, _} = live(ctx.conn, ~p"/settings/plugins")
    assert has_element?(view, "[role='tab'][data-tab-name='marketplace'][aria-selected='true']")

    view
    |> form("#plugin-marketplace-settings",
      marketplace: %{url: ctx.url, credential_id: credential.id}
    )
    |> render_submit()

    render_async(view)
    assert has_element?(view, "[role='tab'][data-tab-name='plugins'][aria-selected='true']")
    assert grid_has_element?(view, "plugins-grid", "[data-label='Plugin']", "demo")
    assert grid_has_element?(view, "plugins-grid", "[data-label='Status'] .badge", "Disabled")
    assert PluginMarketplace.installed() == []

    grid_click(view, "plugins-grid", "[aria-label='Enable demo']")
    render_async(view)
    assert grid_has_element?(view, "plugins-grid", "[data-label='Version']", "1.0.0")

    assert grid_has_element?(
             view,
             "plugins-grid",
             "[data-label='Version']",
             release["artifact_digest"]
           )

    assert grid_has_element?(view, "plugins-grid", "[data-label='Status'] .badge", "Enabled")

    :ok = Store.reload(:plugin)
    [record] = PluginMarketplace.installed()
    [skill] = record["skill"]
    [mcp] = record["mcp"]
    assert Skills.get(skill["id"]).name == "hello"
    assert MCPConfigs.get(mcp["id"]).url == ctx.url <> "/mcp"
    refute File.read!(Store.file_path(:plugin)) =~ "fixture-token"
    assert Enum.empty?(MCPConfigs.get(mcp["id"]).headers || %{})
    {:ok, pid} = register_server(mcp["name"])
    grid_click(view, "plugins-grid", "[aria-label='Disable demo']")
    render_async(view)
    assert grid_has_element?(view, "plugins-grid", "[data-label='Status'] .badge", "Disabled")
    :ok = Store.reload(:plugin)
    assert [%{"id" => id, "enabled" => false}] = PluginMarketplace.installed()
    assert id == record["id"]
    refute Process.alive?(pid)
    refute Skills.get(skill["id"])
    refute MCPConfigs.get(mcp["id"])
    assert {:error, :managed_by_plugin} = Store.put(:skill, skill)

    grid_click(view, "plugins-grid", "[aria-label='Enable demo']")
    render_async(view)
    assert grid_has_element?(view, "plugins-grid", "[data-label='Status'] .badge", "Enabled")
    assert Skills.get(skill["id"]).name == "hello"
    assert MCPConfigs.get(mcp["id"]).url == ctx.url <> "/mcp"
  end

  test "binds and clears a component credential independently of marketplace access", ctx do
    {:ok, key} = Credentials.create(%{name: Ecto.UUID.generate(), key: "local-runtime-token"})
    on_exit(fn -> Credentials.delete(key.id) end)
    {release, archive} = package(Ecto.UUID.generate(), "1.0.0", ctx.url)
    {:ok, _} = PluginMarketplace.configure(ctx.url, "")
    publish(ctx.server, [{release, fn -> archive end}])
    {:ok, installation} = install(ctx.url, release)
    [mcp] = installation["mcp"]

    Gaoxy.Test.expect_once(ctx.server, "GET", @prefix <> "/catalog", fn conn ->
      json(conn, %{"data" => [release]})
    end)

    {:ok, view, _} = live(ctx.conn, ~p"/settings/plugins")
    render_async(view)
    action = "[aria-label='Configure MCP credentials for demo']"
    selector = "#plugin-mcp-binding-#{mcp["id"]}"
    grid_click(view, "plugins-grid", action)
    assert has_element?(view, selector, mcp["url"])
    assert has_element?(view, "#{selector} option[value=''][selected]")
    view |> form(selector, credential_id: key.id) |> render_submit()
    refute has_element?(view, "#plugin-mcp-credentials")
    assert MCPConfigs.get(mcp["id"]).config["plugin_credential_id"] == key.id
    assert PluginMarketplace.settings()["credential_id"] == ""

    {:ok, credentials_view, _} = live(ctx.conn, ~p"/settings/credentials")
    assert has_element?(credentials_view, "a[href='/settings/plugins']", mcp["name"])

    grid_click(view, "plugins-grid", action)
    assert has_element?(view, "#{selector} option[value='#{key.id}'][selected]")
    refute render(view) =~ "local-runtime-token"
    view |> form(selector, credential_id: "") |> render_submit()
    refute MCPConfigs.get(mcp["id"]).config["plugin_credential_id"]
  end

  test "failed verification preserves active release and upgrades retire its running MCP", ctx do
    plugin = Ecto.UUID.generate()
    {one, archive} = package(plugin, "1.0.0", ctx.url)
    {two, next} = package(plugin, "2.0.0", ctx.url)
    {:ok, _} = PluginMarketplace.configure(ctx.url, "")
    {:ok, response} = Agent.start_link(fn -> "incorrect artifact" end)

    publish(ctx.server, [{one, fn -> archive end}, {two, fn -> Agent.get(response, & &1) end}])
    {:ok, installed} = install(ctx.url, one)
    [source] = installed["mcp"]
    {:ok, pid} = register_server(source["name"])

    assert {:error, :digest_mismatch} = install(ctx.url, two)
    assert [^installed] = PluginMarketplace.installed()
    assert Process.alive?(pid)

    Agent.update(response, fn _ -> next end)
    {:ok, upgraded} = install(ctx.url, two)
    refute Process.alive?(pid)
    assert [updated] = upgraded["mcp"]
    assert updated["id"] == source["id"]
    assert MCPConfigs.get(updated["id"]).config["plugin_release_id"] == two["release_id"]

    {:ok, pid} = register_server(updated["name"])
    assert :ok = PluginMarketplace.uninstall(upgraded["id"])
    refute Process.alive?(pid)
  end

  test "disable releases the configuration lock before awaiting the old MCP's shutdown", ctx do
    {release, archive} = package(Ecto.UUID.generate(), "1.0.0", ctx.url)
    {:ok, _} = PluginMarketplace.configure(ctx.url, "")
    publish(ctx.server, [{release, fn -> archive end}])
    {:ok, record} = install(ctx.url, release)
    [component] = record["mcp"]
    parent = self()

    {:ok, old_pid} =
      DynamicSupervisor.start_child(
        MCP.DynamicSupervisor,
        {Task,
         fn ->
           Process.flag(:trap_exit, true)
           {:ok, _} = Registry.register(MCP.Registry, component["name"], nil)
           send(parent, {:registered, self()})

           receive do
             {:EXIT, _, :shutdown} ->
               send(parent, {:stopping, self()})

               receive do
                 :finish_shutdown -> :ok
               end
           end
         end}
      )

    assert_receive {:registered, ^old_pid}, 2_000
    disable = Task.async(fn -> PluginMarketplace.set_enabled(record["id"], false) end)

    try do
      assert_receive {:stopping, ^old_pid}, 2_000
      assert {:ok, %{"enabled" => false}} = Store.get(:plugin, record["id"])
      deadline = System.monotonic_time(:millisecond) + 1_000
      assert :ok = Store.with_write_lock(fn -> :ok end, deadline: deadline)
      assert {:ok, %{"enabled" => true}} = PluginMarketplace.set_enabled(record["id"], true)
    after
      send(old_pid, :finish_shutdown)
    end

    assert {:ok, %{"enabled" => false}} = Task.await(disable)
    refute Process.alive?(old_pid)
    assert MCPConfigs.get(component["id"])
  end

  test "invalid settings and failed catalog authentication are visible", ctx do
    assert {:error, :invalid_marketplace_url} = PluginMarketplace.configure(nil, "")

    assert {:error, :invalid_marketplace_url} =
             PluginMarketplace.configure("https://user:password@example.org", "")

    assert {:error, :credential_unavailable} =
             PluginMarketplace.configure(ctx.url, Ecto.UUID.generate())

    Gaoxy.Test.expect_once(ctx.server, "GET", @prefix <> "/catalog", fn conn ->
      assert get_req_header(conn, "authorization") == []
      resp(conn, 401, "")
    end)

    {:ok, view, _} = live(ctx.conn, ~p"/settings/plugins")
    view |> form("#plugin-marketplace-settings", marketplace: %{url: ctx.url}) |> render_submit()
    render_async(view)
    assert has_element?(view, "[role=alert]", "Marketplace access denied")
  end

  defp register_server(name) do
    spec = %{
      id: name,
      start:
        {Agent, :start_link, [fn -> :ready end, [name: {:via, Registry, {MCP.Registry, name}}]]}
    }

    DynamicSupervisor.start_child(MCP.DynamicSupervisor, spec)
  end

  defp package(id, version, url) do
    manifest = %{
      "$schema" => @schema <> "plugin.schema.json",
      "name" => "demo",
      "version" => version,
      "description" => "Demo"
    }

    server = %{"type" => "streamable-http", "url" => url <> "/mcp"}
    document = "---\nname: hello\ndescription: Read the example.\n---\nUse release #{version}.\n"

    {:ok, bytes} =
      Archive.pack(%{
        "plugin.json" => JSON.encode!(manifest),
        "skills/hello/SKILL.md" => document,
        "mcp.json" =>
          JSON.encode!(%{
            "$schema" => @schema <> "mcp.schema.json",
            "mcpServers" => %{"echo" => server}
          })
      })

    {%{
       "plugin_id" => id,
       "release_id" => Ecto.UUID.generate(),
       "artifact_digest" => Archive.digest(bytes),
       "name" => "demo",
       "manifest" => manifest,
       "upstream_version" => version
     }, bytes}
  end

  defp install(url, r),
    do: PluginMarketplace.install(url, r["plugin_id"], r["release_id"], r["artifact_digest"])

  defp publish(server, versions) do
    Gaoxy.Test.stub(server, "GET", @prefix <> "/resolve", fn conn ->
      conn = fetch_query_params(conn)

      {release, _} =
        Enum.find(versions, fn {release, _} ->
          conn.query_params == Map.take(release, ["plugin_id", "release_id"])
        end)

      json(conn, release)
    end)

    for {release, get_bytes} <- versions do
      Gaoxy.Test.stub(
        server,
        "GET",
        @prefix <> "/artifacts/" <> release["artifact_digest"],
        &resp(&1, 200, get_bytes.())
      )
    end
  end

  defp json(conn, value),
    do: conn |> put_resp_content_type("application/json") |> resp(200, JSON.encode!(value))
end
