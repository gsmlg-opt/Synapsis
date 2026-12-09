defmodule SynapsisWeb.MCPLive.ShowTest do
  use SynapsisWeb.ConnCase

  import SynapsisWeb.ReactFormHelpers

  alias Synapsis.{Config.Store, MCPConfigs, PluginInventory}

  defmodule FakeMCPServer do
    use GenServer

    def start_link(name) do
      GenServer.start_link(__MODULE__, :ok, name: {:via, Registry, {Synapsis.MCP.Registry, name}})
    end

    @impl true
    def init(state), do: {:ok, state}
  end

  defmodule NoopRefresh do
    def refresh, do: %{}
  end

  defmodule ObservedRefresh do
    def refresh do
      send(
        Application.fetch_env!(:synapsis_web, :mcp_settings_refresh_owner),
        :settings_refresh_requested
      )

      %{}
    end
  end

  setup do
    original = Application.get_env(:synapsis_core, :mcp_refresh)
    Application.put_env(:synapsis_core, :mcp_refresh, {NoopRefresh, :refresh, []})

    on_exit(fn ->
      if original,
        do: Application.put_env(:synapsis_core, :mcp_refresh, original),
        else: Application.delete_env(:synapsis_core, :mcp_refresh)

      Application.delete_env(:synapsis_web, :mcp_settings_refresh_owner)
    end)

    Synapsis.DataCase.clear_config_store(:mcp)

    {:ok, config} =
      MCPConfigs.create(%{
        name: "test-server",
        transport: "stdio",
        command: "npx test-server"
      })

    %{config: config}
  end

  test "requests live MCP discovery on connected open", %{conn: conn, config: config} do
    Application.put_env(:synapsis_core, :mcp_refresh, {ObservedRefresh, :refresh, []})
    Application.put_env(:synapsis_web, :mcp_settings_refresh_owner, self())
    {:ok, view, _} = live(conn, ~p"/settings/mcp/#{config.id}")
    render_async(view)
    assert_receive :settings_refresh_requested
    refute_receive :settings_refresh_requested, 20
  end

  test "shows an installed plugin component by its name with read-only configuration", %{
    conn: conn
  } do
    installation = Ecto.UUID.generate()
    id = PluginInventory.component_id([installation, "mcp", "xcodebuildmcp"])
    runtime_name = "build-ios-apps-xcodebuildmcp-" <> String.slice(id, 0, 8)
    release_id = Ecto.UUID.generate()

    component = %{
      "id" => id,
      "name" => runtime_name,
      "enabled" => true,
      "config" => %{"plugin_release_id" => release_id},
      "transport" => "stdio",
      "command" => "npx",
      "args" => ["-y", "xcodebuildmcp"],
      "env" => %{"API_TOKEN" => "fixture-plugin-token"}
    }

    assert {:ok, _} =
             Store.put(:plugin, %{
               "id" => installation,
               "kind" => "marketplace_installation",
               "name" => "build-ios-apps",
               "release_id" => release_id,
               "mcp" => [component]
             })

    on_exit(fn -> Store.delete(:plugin, installation) end)
    {:ok, view, html} = live(conn, ~p"/settings/mcp/#{id}")

    assert has_element?(view, "h2", "xcodebuildmcp")
    assert has_element?(view, ".badge", "Plugin · build-ios-apps")
    assert has_element?(view, "a[href='/settings/plugins']", "Manage in Plugins")
    assert has_element?(view, "[phx-click='refresh_catalog']")
    assert html =~ "npx -y xcodebuildmcp"
    assert html =~ "API_TOKEN"
    refute html =~ "fixture-plugin-token"
    refute html =~ runtime_name
    refute has_element?(view, "[data-form-id='mcp-config-form']")

    render_hook(view, "update_config", %{"command" => "changed"})
    assert MCPConfigs.get(id).command == "npx"
  end

  test "saving headers preserves the provider-derived URL until the URL is edited", %{conn: conn} do
    {:ok, provider} =
      Synapsis.Providers.create(%{
        name: "mcp-default-#{System.unique_integer([:positive])}",
        type: "openai",
        base_url: "https://original.example.test/prefix/v1",
        preset: "backplane"
      })

    {:ok, config} = Synapsis.Backplane.select_mcp_provider(provider.id, "work-mcp")
    legacy_name = "backplane-provider-" <> provider.id
    {:ok, config} = MCPConfigs.update(config, %{name: legacy_name})

    on_exit(fn ->
      for source <- Synapsis.Backplane.Connection.list(),
          source.provider_id == provider.id,
          do: Synapsis.Backplane.Connection.delete(source)

      Synapsis.Providers.delete(provider.id)
    end)

    {:ok, view, _} = live(conn, ~p"/settings/mcp/#{config.id}")
    assert has_element?(view, "#mcp-config-name[name='name']")
    assert has_element?(view, "h2", legacy_name)
    react_form_submit(view, "mcp-config-form", %{"headers" => "X-Custom: retained"})
    unchanged = MCPConfigs.get(config.id)
    refute unchanged.config["provider_url_override"]
    {:ok, source} = Synapsis.Backplane.Connection.get(config.config["backplane_source_id"])
    refute Map.has_key?(source.connection_options, "mcp_url")

    {:ok, _} =
      Synapsis.Providers.update(provider.id, %{
        base_url: "https://changed.example.test/gateway/v1"
      })

    assert {:streamable_http, transport} = Synapsis.MCP.Transport.build(unchanged)
    assert transport[:base_url] == "https://changed.example.test"
    assert transport[:mcp_path] == "/gateway/mcp"

    override = "https://override.example.test/custom/mcp"
    react_form_submit(view, "mcp-config-form", %{"url" => override})
    overridden = MCPConfigs.get(config.id)
    assert overridden.config["provider_url_override"]
    {:ok, source} = Synapsis.Backplane.Connection.get(source.id)
    assert source.connection_options["mcp_url"] == override

    {:ok, _} =
      Synapsis.Providers.update(provider.id, %{base_url: "https://later.example.test/v1"})

    assert {:streamable_http, overridden_transport} = Synapsis.MCP.Transport.build(overridden)
    assert overridden_transport[:base_url] == "https://override.example.test"
    assert overridden_transport[:mcp_path] == "/custom/mcp"

    react_form_submit(view, "mcp-config-form", %{"name" => "  notes  ", "enabled" => "false"})
    assert has_element?(view, "h2", "notes")
    assert renamed = MCPConfigs.get(config.id)
    assert renamed.name == "notes"
    assert renamed.provider_id == config.provider_id
    assert renamed.config["backplane_source_id"] == config.config["backplane_source_id"]
    assert renamed.url == override
  end

  test "shows explicit live discovery status and action", %{conn: conn, config: config} do
    {:ok, view, html} = live(conn, ~p"/settings/mcp/#{config.id}")
    assert html =~ "Live tool discovery"
    assert has_element?(view, "[phx-click='refresh_catalog']")
  end

  test "renders config details", %{conn: conn, config: config} do
    {:ok, view, html} = live(conn, ~p"/settings/mcp/#{config.id}")
    assert html =~ "test-server"
    assert html =~ "npx test-server"
    assert has_element?(view, "[data-form-id='mcp-config-form']")
    assert_unique_form_ids(html)
  end

  test "redirects for missing config", %{conn: conn} do
    {:error, {:live_redirect, %{to: "/settings/mcp"}}} =
      live(conn, ~p"/settings/mcp/#{Ecto.UUID.generate()}")
  end

  test "updates config", %{conn: conn, config: config} do
    {:ok, view, _html} = live(conn, ~p"/settings/mcp/#{config.id}")

    view
    |> react_form_submit("mcp-config-form", %{"command" => "npx updated-server"})

    html = render(view)
    assert html =~ "npx updated-server"
  end

  test "shows breadcrumb with Settings / MCP Servers / name", %{conn: conn, config: config} do
    {:ok, _view, html} = live(conn, ~p"/settings/mcp/#{config.id}")
    assert html =~ "Settings"
    assert html =~ "MCP Servers"
    assert html =~ config.name
  end

  test "shows transport selector with current value", %{conn: conn, config: config} do
    {:ok, _view, html} = live(conn, ~p"/settings/mcp/#{config.id}")
    assert html =~ "Transport"
    assert html =~ "stdio"
    assert html =~ "Streamable HTTP"
  end

  test "shows enabled checkbox", %{conn: conn, config: config} do
    {:ok, _view, html} = live(conn, ~p"/settings/mcp/#{config.id}")
    assert html =~ "Enabled"
    assert html =~ ~s(name="enabled")
  end

  test "heading displays config name", %{conn: conn, config: config} do
    {:ok, view, _html} = live(conn, ~p"/settings/mcp/#{config.id}")
    assert has_element?(view, "h2", config.name)
  end

  test "update_config shows success flash", %{conn: conn, config: config} do
    {:ok, view, _html} = live(conn, ~p"/settings/mcp/#{config.id}")

    view
    |> react_form_submit("mcp-config-form", %{"command" => "updated-cmd"})

    assert render(view) =~ "MCP server updated"
  end

  test "shows save button", %{conn: conn, config: config} do
    {:ok, view, _html} = live(conn, ~p"/settings/mcp/#{config.id}")
    assert has_element?(view, "button[type='submit']", "Save Changes")
  end

  test "shows URL field", %{conn: conn, config: config} do
    {:ok, http_config} =
      MCPConfigs.update(config, %{
        transport: "streamable_http",
        command: "",
        args: [],
        env: %{},
        url: "http://example.com/mcp"
      })

    {:ok, _view, html} = live(conn, ~p"/settings/mcp/#{http_config.id}")

    assert html =~ "URL"
    assert html =~ "&quot;name&quot;:&quot;url&quot;"
    assert html =~ "Headers (Name: Value, one per line)"
    refute html =~ "Command"
    refute html =~ "Arguments (one per line)"
    refute html =~ "Environment Variables"
  end

  test "shows args textarea", %{conn: conn, config: config} do
    {:ok, _view, html} = live(conn, ~p"/settings/mcp/#{config.id}")
    assert html =~ "Arguments (one per line)"
    assert html =~ ~s(name="args")
  end

  test "shows env textarea", %{conn: conn, config: config} do
    {:ok, _view, html} = live(conn, ~p"/settings/mcp/#{config.id}")
    assert html =~ "Environment Variables"
    assert html =~ ~s(name="env")
  end

  test "switching transport to HTTP shows URL and headers fields", %{conn: conn, config: config} do
    {:ok, view, _html} = live(conn, ~p"/settings/mcp/#{config.id}")

    html =
      view
      |> react_form_change("mcp-config-form", %{"transport" => "streamable_http"})

    assert html =~ "URL"
    assert html =~ "Headers (Name: Value, one per line)"
    refute html =~ "Command"
    refute html =~ "Arguments (one per line)"
    refute html =~ "Environment Variables"
  end

  test "preserves transport drafts when switching back to stdio", %{conn: conn, config: config} do
    {:ok, view, _html} = live(conn, ~p"/settings/mcp/#{config.id}")

    react_form_change(view, "mcp-config-form", %{
      "command" => "draft-command",
      "args" => "--draft",
      "transport" => "streamable_http"
    })

    react_form_change(view, "mcp-config-form", %{
      "url" => "http://localhost:7331/mcp",
      "transport" => "stdio"
    })

    react_form_submit(view, "mcp-config-form", %{})
    updated = MCPConfigs.get(config.id)
    assert updated.command == "draft-command"
    assert updated.args == ["--draft"]
    assert updated.transport == "stdio"
    assert updated.url in [nil, ""]
  end

  test "config with env vars displays them formatted", %{conn: conn} do
    {:ok, config_with_env} =
      MCPConfigs.create(%{
        name: "env-show-test",
        transport: "stdio",
        command: "test",
        env: %{"TOKEN" => "abc123", "SECRET" => "xyz789"}
      })

    {:ok, _view, html} = live(conn, ~p"/settings/mcp/#{config_with_env.id}")
    assert html =~ "TOKEN=abc123"
    assert html =~ "SECRET=xyz789"
  end

  test "config with args displays them one per line", %{conn: conn} do
    {:ok, config_with_args} =
      MCPConfigs.create(%{
        name: "args-show-test",
        transport: "stdio",
        command: "test",
        args: ["--verbose", "--port=8080"]
      })

    {:ok, _view, html} = live(conn, ~p"/settings/mcp/#{config_with_args.id}")
    assert html =~ "--verbose"
    assert html =~ "--port=8080"
  end

  test "submitting form with empty args and env clears them", %{conn: conn, config: config} do
    {:ok, view, _html} = live(conn, ~p"/settings/mcp/#{config.id}")

    view
    |> react_form_submit("mcp-config-form", %{"command" => "some-cmd", "args" => "", "env" => ""})

    html = render(view)
    assert html =~ "MCP server updated"
  end

  test "submitting form with args as newline-delimited list", %{conn: conn, config: config} do
    {:ok, view, _html} = live(conn, ~p"/settings/mcp/#{config.id}")

    view
    |> react_form_submit("mcp-config-form", %{
      "command" => "cmd",
      "args" => "--verbose\n--debug\n"
    })

    html = render(view)
    assert html =~ "MCP server updated"
    assert html =~ "--verbose"
    assert html =~ "--debug"
  end

  test "submitting form with env vars as KEY=VALUE lines", %{conn: conn, config: config} do
    {:ok, view, _html} = live(conn, ~p"/settings/mcp/#{config.id}")

    view
    |> react_form_submit("mcp-config-form", %{
      "command" => "cmd",
      "env" => "MYVAR=hello\nOTHER=world\nINVALID_LINE_NO_EQUALS\n"
    })

    html = render(view)
    assert html =~ "MCP server updated"
    assert html =~ "MYVAR=hello"
    assert html =~ "OTHER=world"
  end

  test "submitting form with http transport updates transport and url", %{
    conn: conn,
    config: config
  } do
    {:ok, view, _html} = live(conn, ~p"/settings/mcp/#{config.id}")

    view
    |> react_form_change("mcp-config-form", %{"transport" => "streamable_http"})

    view
    |> react_form_submit("mcp-config-form", %{
      "transport" => "streamable_http",
      "url" => "http://example.com/mcp",
      "headers" => "Authorization: Bearer test-token\nX-Client: synapsis\ninvalid"
    })

    html = render(view)
    assert html =~ "MCP server updated"

    updated = MCPConfigs.get(config.id)
    assert updated.transport == "streamable_http"
    assert updated.url == "http://example.com/mcp"
    assert updated.command in [nil, ""]
    assert updated.args == []
    assert updated.env == %{}

    assert updated.headers == %{
             "Authorization" => "Bearer test-token",
             "X-Client" => "synapsis"
           }
  end

  test "invalid header input shows guidance and preserves saved config", %{
    conn: conn,
    config: config
  } do
    {:ok, view, _html} = live(conn, ~p"/settings/mcp/#{config.id}")

    view
    |> react_form_change("mcp-config-form", %{"transport" => "streamable_http"})

    html =
      view
      |> react_form_submit("mcp-config-form", %{
        "transport" => "streamable_http",
        "url" => "http://localhost/mcp",
        "headers" => ~s({"Authorization":"Bearer test-token"})
      })

    assert html =~ "Invalid headers. Use Name: Value, one per line, without JSON braces."
    assert MCPConfigs.get(config.id).transport == "stdio"
    assert MCPConfigs.get(config.id).headers == %{}
  end

  test "enabled checkbox — submitting with false value", %{conn: conn, config: config} do
    {:ok, view, _html} = live(conn, ~p"/settings/mcp/#{config.id}")

    view
    |> react_form_submit("mcp-config-form", %{"command" => "test", "enabled" => "false"})

    assert render(view) =~ "MCP server updated"
  end
end
