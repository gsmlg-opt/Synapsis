defmodule SynapsisWeb.PluginMarketplaceLiveTest do
  use SynapsisWeb.ConnCase

  alias Backplane.PluginProtocol.Archive

  alias Synapsis.{
    Config.Store,
    Credentials,
    MCP,
    MCPConfigs,
    PluginInventory,
    PluginMarketplace,
    Skills
  }

  @prefix "/marketplaces/backplane/plugin-protocol/v1"
  @schema "https://agent-plugins.org/schemas/1.0.0/"

  setup ctx do
    Synapsis.DataCase.clear_config_store(:plugin)
    assert {:ok, %{"enabled" => false}} = PluginMarketplace.set_marketplace_enabled(false)

    server = Gaoxy.Test.open(http_limits: Map.get(ctx, :http_limits, %{}))
    Gaoxy.Test.stub(server, "POST", "/marketplaces/backplane/mcp", &mcp_request/1)
    Phoenix.PubSub.subscribe(Synapsis.PubSub, "tool_registry")

    on_exit(fn ->
      for record <- PluginMarketplace.installed(), do: PluginMarketplace.uninstall(record["id"])
      Synapsis.DataCase.clear_config_store(:plugin)
    end)

    url = Gaoxy.Test.url(server, "/marketplaces/backplane")
    %{server: server, url: url}
  end

  test "defaults to the built-in Backplane marketplace until an operator disables it" do
    Store.delete(:plugin, "backplane-marketplace")

    assert PluginMarketplace.settings() == %{
             "id" => "backplane-marketplace",
             "kind" => "marketplace",
             "name" => "Backplane",
             "url" => "https://backplane.gsmlg.net/marketplaces/backplane",
             "credential_id" => "",
             "enabled" => true,
             "builtin" => true,
             "transport" => "registry",
             "ref" => "HEAD",
             "git_username" => "x-access-token"
           }

    assert {:ok, %{"enabled" => false, "builtin" => true}} =
             PluginMarketplace.set_marketplace_enabled(false)

    assert PluginMarketplace.catalog() == {:ok, []}

    assert {:error, :marketplace_disabled} =
             PluginMarketplace.install(
               PluginMarketplace.builtin_url(),
               Ecto.UUID.generate(),
               Ecto.UUID.generate(),
               String.duplicate("ab", 32)
             )
  end

  test "shows the disabled built-in marketplace without loading a catalog", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings/marketplaces")

    assert has_element?(
             view,
             "[role='tab'][data-tab-name='marketplace'][aria-selected='true']"
           )

    assert has_element?(view, "a[aria-current='page'][href='/settings/plugins']", "Plugins")

    refute has_element?(view, "#plugin-marketplace-form")

    assert grid_has_element?(
             view,
             "plugin-marketplaces-grid",
             "[data-label='URL']",
             PluginMarketplace.builtin_url()
           )

    assert grid_has_element?(
             view,
             "plugin-marketplaces-grid",
             "[data-label='Status'] .badge",
             "Disabled"
           )

    grid_click(view, "plugin-marketplaces-grid", "[aria-label='Edit Backplane marketplace']")

    refute has_element?(
             view,
             "#plugin-marketplace-form input[name='marketplace[enabled]'][type='checkbox'][checked]"
           )

    view |> element("button", "Cancel") |> render_click()
    refute has_element?(view, "#plugin-marketplace-form")
    view = follow_tab(view, conn, "plugins")
    assert has_element?(view, "#plugin-tabs", "The marketplace is disabled.")
    refute has_element?(view, "[aria-label='Refresh plugins']")
    refute has_element?(view, "#plugin-marketplaces-grid")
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
    {:ok, view, _} = live(ctx.conn, ~p"/settings/marketplaces")

    assert has_element?(
             view,
             "[role='tab'][data-tab-name='marketplace'][aria-selected='true']"
           )

    grid_click(view, "plugin-marketplaces-grid", "[aria-label='Edit Backplane marketplace']")

    view =
      submit_marketplace(view, ctx.conn, "#plugin-marketplace-form", %{
        url: ctx.url,
        credential_id: credential.id,
        enabled: "true"
      })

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
    pid = await_mcp(mcp)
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
    assert await_mcp(mcp) != pid
  end

  @tag :functional
  @tag http_limits: %{request_timeout: 50_000}
  test "first enable persists a plugin when its artifact keeps downloading for over 30 seconds",
       ctx do
    {release, archive} = package(Ecto.UUID.generate(), "1.0.0", ctx.url)
    {:ok, _} = PluginMarketplace.configure(ctx.url, "")

    Gaoxy.Test.stub(ctx.server, "GET", @prefix <> "/catalog", fn conn ->
      json(conn, %{"data" => [release]})
    end)

    Gaoxy.Test.expect_once(ctx.server, "GET", @prefix <> "/resolve", &json(&1, release))

    artifact_path = @prefix <> "/artifacts/" <> release["artifact_digest"]

    Gaoxy.Test.expect_once(ctx.server, "GET", artifact_path, fn conn ->
      <<first, second, third, fourth, rest::binary>> = archive
      {:ok, conn} = conn |> send_chunked(200) |> chunk(<<first>>)

      Enum.reduce_while([<<second>>, <<third>>, <<fourth>>, rest], conn, fn part, conn ->
        Process.sleep(8_000)

        case chunk(conn, part) do
          {:ok, conn} -> {:cont, conn}
          {:error, _} -> {:halt, conn}
        end
      end)
    end)

    {:ok, view, _} = live(ctx.conn, ~p"/settings/plugins")
    render_async(view)
    assert PluginMarketplace.installed() == []

    grid_click(view, "plugins-grid", "[aria-label='Enable demo']")
    render_async(view, 45_000)
    assert grid_has_element?(view, "plugins-grid", "[data-label='Status'] .badge", "Enabled")

    :ok = Store.reload(:plugin)
    assert [record] = PluginMarketplace.installed()
    assert record["release_id"] == release["release_id"]
    assert record["artifact_digest"] == release["artifact_digest"]
    assert PluginInventory.enabled?(record)
    [mcp] = record["mcp"]
    await_mcp(mcp)
  end

  test "binds and clears a component credential independently of marketplace access", ctx do
    {:ok, key} = Credentials.create(%{name: Ecto.UUID.generate(), key: "local-runtime-token"})
    on_exit(fn -> Credentials.delete(key.id) end)
    {release, archive} = package(Ecto.UUID.generate(), "1.0.0", ctx.url)
    {:ok, _} = PluginMarketplace.configure(ctx.url, "")
    publish(ctx.server, [{release, fn -> archive end}])
    {:ok, installation} = install(ctx.url, release)
    [mcp] = installation["mcp"]
    await_mcp(mcp)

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
    await_mcp(mcp)
    refute has_element?(view, "#plugin-mcp-credentials")
    assert MCPConfigs.get(mcp["id"]).config["plugin_credential_id"] == key.id
    assert PluginMarketplace.settings()["credential_id"] == ""

    {:ok, credentials_view, _} = live(ctx.conn, ~p"/settings/credentials")
    assert has_element?(credentials_view, "a[href='/settings/plugins']", mcp["name"])

    grid_click(view, "plugins-grid", action)
    assert has_element?(view, "#{selector} option[value='#{key.id}'][selected]")
    refute render(view) =~ "local-runtime-token"
    view |> form(selector, credential_id: "") |> render_submit()
    await_mcp(mcp)
    refute MCPConfigs.get(mcp["id"]).config["plugin_credential_id"]
  end

  test "bulk actions persist the selected plugins' status and leave other plugins alone", ctx do
    packages =
      for name <- ["active", "first", "second", "untouched"] do
        package(Ecto.UUID.generate(), "1.0.0", ctx.url, name)
      end

    [{active, _}, {first, _}, {second, _}, {untouched, _}] = packages
    publish_catalog(ctx, packages)
    {:ok, _} = install(ctx.url, active)
    {:ok, untouched_record} = install(ctx.url, untouched)
    [untouched_mcp] = untouched_record["mcp"]
    await_mcp(untouched_mcp)

    {:ok, view, _} = live(ctx.conn, ~p"/settings/plugins")
    render_async(view)
    assert has_element?(view, "#plugins-grid[data-grid-selection-event='select_plugins']")
    assert has_element?(view, "button[disabled]", "Enable selected")
    assert has_element?(view, "button[disabled]", "Disable selected")

    selected_ids = Enum.map([active, first, second], &plugin_row_id(ctx.url, &1))
    render_hook(view, "select_plugins", %{"ids" => ["missing" | selected_ids]})
    assert has_element?(view, "[role=status]", "3 selected")
    assert has_element?(view, "button:not([disabled])", "Disable selected")
    view |> element("button:not([disabled])", "Enable selected") |> render_click()
    render_async(view, 5_000)

    assert :ok = Store.reload(:plugin)

    for id <- selected_ids do
      assert {:ok, record} = Store.get(:plugin, id)
      assert PluginInventory.enabled?(record)
      [mcp] = record["mcp"]
      await_mcp(mcp)
    end

    assert has_element?(view, "button[disabled]", "Enable selected")
    view |> element("button:not([disabled])", "Disable selected") |> render_click()
    render_async(view, 5_000)
    assert :ok = Store.reload(:plugin)
    assert {:ok, ^untouched_record} = Store.get(:plugin, untouched_record["id"])
    assert has_element?(view, "button[disabled]", "Disable selected")
    render_hook(view, "select_plugins", %{"ids" => []})
    assert has_element?(view, "button[disabled]", "Enable selected")

    {:ok, reopened, _} = live(ctx.conn, ~p"/settings/plugins")
    render_async(reopened)

    for id <- selected_ids do
      assert {:ok, %{"enabled" => false}} = Store.get(:plugin, id)

      assert grid_has_element?(
               reopened,
               "plugins-grid",
               "[data-grid-row='#{id}'] [data-label='Status']",
               "Disabled"
             )
    end
  end

  test "a failed bulk install identifies the plugin and still enables the next one", ctx do
    {broken, _} = package(Ecto.UUID.generate(), "1.0.0", ctx.url, "broken")
    {healthy, archive} = package(Ecto.UUID.generate(), "1.0.0", ctx.url, "healthy")
    publish_catalog(ctx, [{broken, "incorrect artifact"}, {healthy, archive}])

    {:ok, view, _} = live(ctx.conn, ~p"/settings/plugins")
    render_async(view)
    ids = Enum.map([broken, healthy], &plugin_row_id(ctx.url, &1))
    render_hook(view, "select_plugins", %{"ids" => ids})
    view |> element("button:not([disabled])", "Enable selected") |> render_click()
    render_async(view, 5_000)

    assert has_element?(view, "[role=alert]", "broken")
    assert grid_has_element?(view, "plugins-grid", "[aria-label='Enable broken']")
    assert grid_has_element?(view, "plugins-grid", "[aria-label='Disable healthy']")
    assert :ok = Store.reload(:plugin)
    assert [%{"name" => "healthy"} = record] = PluginMarketplace.installed()
    assert PluginInventory.enabled?(record)
    [mcp] = record["mcp"]
    await_mcp(mcp)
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
    pid = await_mcp(source)

    assert {:error, :digest_mismatch} = install(ctx.url, two)
    assert [^installed] = PluginMarketplace.installed()
    assert Process.alive?(pid)

    Agent.update(response, fn _ -> next end)
    {:ok, upgraded} = install(ctx.url, two)
    refute Process.alive?(pid)
    assert [updated] = upgraded["mcp"]
    assert updated["id"] == source["id"]
    assert MCPConfigs.get(updated["id"]).config["plugin_release_id"] == two["release_id"]

    pid = await_mcp(updated)
    assert :ok = PluginMarketplace.uninstall(upgraded["id"])
    refute Process.alive?(pid)
  end

  test "disable releases the configuration lock before awaiting the old MCP's shutdown", ctx do
    {release, archive} = package(Ecto.UUID.generate(), "1.0.0", ctx.url)
    {:ok, _} = PluginMarketplace.configure(ctx.url, "")
    publish(ctx.server, [{release, fn -> archive end}])
    {:ok, record} = install(ctx.url, release)
    [component] = record["mcp"]
    :ok = MCP.stop_pid(await_mcp(component))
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
    await_mcp(component)
  end

  @tag :tmp_dir
  test "adds a Git marketplace and installs its plugin", %{conn: conn, tmp_dir: tmp_dir, url: url} do
    repo = Path.join(tmp_dir, "team-plugins")
    init_git_marketplace(repo, url)

    {:ok, view, _} = live(conn, ~p"/settings/marketplaces")
    view |> element("[aria-label='Add marketplace']") |> render_click()

    view =
      submit_marketplace(view, conn, "#plugin-marketplace-form", %{
        name: "Team",
        url: repo,
        ref: "HEAD",
        git_username: "x-access-token"
      })

    render_async(view)
    assert has_element?(view, "[role='tab'][data-tab-name='plugins'][aria-selected='true']")
    assert grid_has_element?(view, "plugins-grid", "[data-label='Plugin']", "demo")

    view = follow_tab(view, conn, "marketplace")
    assert grid_has_element?(view, "plugin-marketplaces-grid", "[data-label='Name']", "Team")
    assert grid_has_element?(view, "plugin-marketplaces-grid", "[data-label='Type']", "Git")

    view = follow_tab(view, conn, "plugins")
    render_async(view)
    grid_click(view, "plugins-grid", "[aria-label='Enable demo']")
    render_async(view)
    assert grid_has_element?(view, "plugins-grid", "[data-label='Version']", "1.0.0")
    assert [%{"skill" => [skill], "mcp" => [mcp]}] = PluginMarketplace.installed()
    assert Skills.get(skill["id"]).name == "hello"
    assert MCPConfigs.get(mcp["id"]).url == url <> "/mcp"
    await_mcp(mcp)

    view = follow_tab(view, conn, "marketplace")
    grid_click(view, "plugin-marketplaces-grid", "[aria-label='Edit Team marketplace']")

    view = submit_marketplace(view, conn, "#plugin-marketplace-form", %{name: "Team plugins"})
    render_async(view)
    view = follow_tab(view, conn, "marketplace")

    assert grid_has_element?(
             view,
             "plugin-marketplaces-grid",
             "[data-label='Name']",
             "Team plugins"
           )

    grid_click(
      view,
      "plugin-marketplaces-grid",
      "[aria-label='Delete Team plugins marketplace']"
    )

    assert [%{"name" => "demo"}] = PluginMarketplace.installed()

    refute grid_has_element?(
             view,
             "plugin-marketplaces-grid",
             "[data-label='Name']",
             "Team plugins"
           )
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

    {:ok, view, _} = live(ctx.conn, ~p"/settings/marketplaces")
    grid_click(view, "plugin-marketplaces-grid", "[aria-label='Edit Backplane marketplace']")

    view =
      submit_marketplace(view, ctx.conn, "#plugin-marketplace-form", %{
        url: ctx.url,
        enabled: "true"
      })

    render_async(view)
    assert has_element?(view, "[role=alert]", "Marketplace access denied")
  end

  defp follow_tab(view, conn, tab) do
    path = if tab == "marketplace", do: ~p"/settings/marketplaces", else: ~p"/settings/plugins"

    {:ok, view, _html} =
      view
      |> element("[role='tab'][data-tab-name='#{tab}']")
      |> render_click()
      |> follow_redirect(conn, path)

    view
  end

  defp submit_marketplace(view, conn, form_id, params) do
    {:ok, view, _html} =
      view
      |> form(form_id, marketplace: params)
      |> render_submit()
      |> follow_redirect(conn, ~p"/settings/plugins")

    view
  end

  defp init_git_marketplace(repo, url) do
    manifest = %{
      "$schema" => @schema <> "plugin.schema.json",
      "name" => "demo",
      "version" => "1.0.0",
      "description" => "Demo"
    }

    files = %{
      ".synapsis-plugin/marketplace.json" =>
        JSON.encode!(%{
          "name" => "Team",
          "plugins" => [%{"name" => "demo", "source" => "./plugins/demo"}]
        }),
      "plugins/demo/.synapsis-plugin/plugin.json" => JSON.encode!(manifest),
      "plugins/demo/skills/hello/SKILL.md" =>
        "---\nname: hello\ndescription: Read the example.\n---\nUse the example.\n",
      "plugins/demo/mcp.json" =>
        JSON.encode!(%{
          "$schema" => @schema <> "mcp.schema.json",
          "mcpServers" => %{
            "echo" => %{"type" => "streamable-http", "url" => url <> "/mcp"}
          }
        })
    }

    File.mkdir_p!(repo)

    Enum.each(files, fn {relative, contents} ->
      path = Path.join(repo, relative)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, contents)
    end)

    git!(repo, ["init"])
    git!(repo, ["add", "."])

    git!(repo, [
      "-c",
      "user.email=marketplace@example.com",
      "-c",
      "user.name=Marketplace",
      "commit",
      "-m",
      "init"
    ])
  end

  defp git!(repo, args) do
    {output, 0} = System.cmd("git", args, cd: repo, stderr_to_stdout: true)
    output
  end

  defp await_mcp(%{"id" => id}) do
    assert_receive {:mcp_source_catalog_changed, %{source_id: ^id, status: :ready}}, 5_000
    assert {:ok, %{server_pid: pid, tools: [%{raw_name: "echo"}]}} = MCP.runtime_snapshot(id)
    pid
  end

  defp mcp_request(conn) do
    {:ok, body, conn} = read_body(conn)

    case JSON.decode!(body) do
      %{"method" => "initialize", "params" => params, "id" => id} ->
        json(conn, %{
          jsonrpc: "2.0",
          id: id,
          result: %{
            protocolVersion: params["protocolVersion"],
            serverInfo: %{name: "echo", version: "1"},
            capabilities: %{tools: %{}}
          }
        })

      %{"method" => "notifications/initialized"} ->
        resp(conn, 202, "")

      %{"method" => "tools/list", "id" => id} ->
        tool = %{name: "echo", inputSchema: %{type: "object", properties: %{}}}
        json(conn, %{jsonrpc: "2.0", id: id, result: %{tools: [tool]}})
    end
  end

  defp package(id, version, url, name \\ "demo") do
    manifest = %{
      "$schema" => @schema <> "plugin.schema.json",
      "name" => name,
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
       "name" => name,
       "manifest" => manifest,
       "upstream_version" => version
     }, bytes}
  end

  defp install(url, r),
    do: PluginMarketplace.install(url, r["plugin_id"], r["release_id"], r["artifact_digest"])

  defp plugin_row_id(url, release),
    do: PluginInventory.component_id([url, release["plugin_id"]])

  defp publish_catalog(ctx, packages) do
    {:ok, _} = PluginMarketplace.configure(ctx.url, "")

    Gaoxy.Test.stub(ctx.server, "GET", @prefix <> "/catalog", fn conn ->
      json(conn, %{"data" => Enum.map(packages, &elem(&1, 0))})
    end)

    publish(ctx.server, Enum.map(packages, fn {release, bytes} -> {release, fn -> bytes end} end))
  end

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
