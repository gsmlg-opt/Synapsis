defmodule SynapsisWeb.MCPLive.IndexTest do
  use SynapsisWeb.ConnCase

  import SynapsisWeb.ReactFormHelpers

  alias Synapsis.{Config.Store, MCPConfigs, PluginInventory}

  @grid "mcp-servers-grid"

  defmodule NoopRefresh do
    def refresh, do: %{}
    def fail_source(id), do: %{id => {:error, :discovery_failed}}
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

  test "an open source picker refreshes providers added and deleted elsewhere", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings/mcp/new")

    {:ok, provider} =
      Synapsis.Providers.create(%{
        name: "live-source-#{System.unique_integer([:positive])}",
        type: "openai",
        preset: "backplane",
        base_url: "https://backplane.example.test/v1"
      })

    Phoenix.PubSub.broadcast(Synapsis.PubSub, "providers:catalog", {:provider_catalog_changed})

    assert has_element?(
             view,
             "[data-form-id='mcp-create-form'] [data-dm-react-field*='#{provider.id}']"
           )

    assert {:ok, _} = Synapsis.Providers.delete(provider.id)
    Phoenix.PubSub.broadcast(Synapsis.PubSub, "providers:catalog", {:provider_catalog_changed})

    refute has_element?(
             view,
             "[data-form-id='mcp-create-form'] [data-dm-react-field*='#{provider.id}']"
           )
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
    :ok
  end

  # Minimal stub registered in Synapsis.MCP.Registry so Synapsis.MCP.list/0
  # reports the server as running, without standing up a real anubis client.
  defmodule FakeMCPServer do
    use GenServer

    def start_link(opts) do
      name = Keyword.fetch!(opts, :name)

      GenServer.start_link(__MODULE__, :ok, name: {:via, Registry, {Synapsis.MCP.Registry, name}})
    end

    @impl true
    def init(state), do: {:ok, state}
  end

  defp create_mcp_config(attrs) do
    {:ok, config} = MCPConfigs.create(Map.merge(%{transport: "stdio"}, attrs))
    config
  end

  test "requests live MCP discovery on connected open", %{conn: conn} do
    Application.put_env(:synapsis_core, :mcp_refresh, {ObservedRefresh, :refresh, []})
    Application.put_env(:synapsis_web, :mcp_settings_refresh_owner, self())
    {:ok, view, _} = live(conn, ~p"/settings/mcp")
    render_async(view)
    assert_receive :settings_refresh_requested
    refute_receive :settings_refresh_requested, 20
  end

  test "opens on the configured list with creation and import forms hidden", %{conn: conn} do
    create_mcp_config(%{name: "configured-first", command: "test-cmd"})
    {:ok, view, _html} = live(conn, ~p"/settings/mcp")

    assert grid_has_element?(view, @grid, "a[href^='/settings/mcp/']", "configured-first")
    assert has_element?(view, "[phx-click='refresh_catalog']")
    refute has_element?(view, "[data-form-id='mcp-provider-form']")
    refute has_element?(view, "[data-form-id='mcp-create-form']")
    refute has_element?(view, "[data-form-id='mcp-import-form']")

    view |> element("button[phx-click='show_import']") |> render_click()
    assert has_element?(view, "#mcp-import-modal [data-form-id='mcp-import-form']")
    refute has_element?(view, "[data-form-id='mcp-create-form']")
    refute has_element?(view, "[data-form-id='mcp-provider-form']")
    assert grid_has_element?(view, @grid, "a[href^='/settings/mcp/']", "configured-first")
  end

  test "Add modal creates a provider source using its default endpoint", %{conn: conn} do
    provider = create_backplane_provider("default-provider", "https://backplane.example.test/v1")

    {:ok, ordinary} =
      Synapsis.Providers.create(%{name: "ordinary-#{Ecto.UUID.generate()}", type: "openai"})

    on_exit(fn -> Synapsis.Providers.delete(ordinary.id) end)
    {:ok, view, _html} = live(conn, ~p"/settings/mcp")
    view |> element("a[href='/settings/mcp/new']") |> render_click()
    assert_patch(view, ~p"/settings/mcp/new")
    html = render(view)
    assert html =~ "Custom configuration"
    assert html =~ provider.name
    refute html =~ ordinary.name
    assert form_values(view, "mcp-create-form")["provider_id"] == ""

    html = react_form_change(view, "mcp-create-form", %{"provider_id" => provider.id})
    assert html =~ "MCP URL override"
    assert has_element?(view, "#mcp-create-name[required]")
    assert form_values(view, "mcp-create-form")["name"] in [nil, ""]
    refute has_element?(view, "#mcp-create-command")
    refute has_element?(view, "[data-form-id='mcp-provider-form']")

    react_form_submit(view, "mcp-create-form", %{"name" => " "})
    assert has_element?(view, "#mcp-create-modal [role='alert']", "Enter an MCP name")
    refute Enum.any?(Synapsis.Backplane.list(), &(&1.provider_id == provider.id))

    create_mcp_config(%{name: "taken-name", command: "test-cmd"})
    react_form_submit(view, "mcp-create-form", %{"name" => "taken-name"})
    assert has_element?(view, "#mcp-create-modal [role='alert']", "Name already taken")
    refute Enum.any?(Synapsis.Backplane.list(), &(&1.provider_id == provider.id))

    react_form_submit(view, "mcp-create-form", %{"name" => "work-mcp"})

    assert_patch(view, ~p"/settings/mcp")
    refute has_element?(view, "#mcp-create-modal")
    assert config = Enum.find(MCPConfigs.list(), &(&1.provider_id == provider.id))
    assert config.name == "work-mcp"
    assert config.url == "https://backplane.example.test/mcp"
    assert config.transport == "streamable_http"
    assert config.config["provider_url_override"] == false
    assert grid_has_element?(view, @grid, "a[href='/settings/mcp/#{config.id}']", config.name)
  end

  test "Add modal accepts an explicit provider URL override", %{conn: conn} do
    provider = create_backplane_provider("override-provider", "https://backplane.example.test/v1")
    {:ok, view, _html} = live(conn, ~p"/settings/mcp/new")
    react_form_change(view, "mcp-create-form", %{"provider_id" => provider.id})

    react_form_submit(view, "mcp-create-form", %{
      "name" => "override-mcp",
      "provider_id" => provider.id,
      "url" => "https://override.example.test/custom/mcp"
    })

    assert_patch(view, ~p"/settings/mcp")
    assert config = Enum.find(MCPConfigs.list(), &(&1.provider_id == provider.id))
    assert config.url == "https://override.example.test/custom/mcp"
    assert config.config["provider_url_override"] == true
    refute has_element?(view, "#mcp-create-modal")
  end

  test "provider errors retain the modal draft and cancellation resets both creation modes", %{
    conn: conn
  } do
    provider =
      create_backplane_provider("unavailable-provider", "https://backplane.example.test/v1")

    {:ok, view, _html} = live(conn, ~p"/settings/mcp/new")
    react_form_change(view, "mcp-create-form", %{"name" => "manual-draft", "command" => "npx"})
    react_form_change(view, "mcp-create-form", %{"provider_id" => provider.id})
    assert {:ok, _} = Synapsis.Providers.update(provider.id, %{enabled: false})

    react_form_submit(view, "mcp-create-form", %{"url" => "https://override.example.test/mcp"})

    assert has_element?(
             view,
             "#mcp-create-modal [role='alert']",
             "Provider connection is unavailable"
           )

    assert form_values(view, "mcp-create-form")["provider_id"] == provider.id
    assert form_values(view, "mcp-create-form")["url"] == "https://override.example.test/mcp"
    refute Enum.any?(MCPConfigs.list(), &(&1.provider_id == provider.id))

    view |> element("#mcp-create-modal [phx-click='hide_create']", "Cancel") |> render_click()
    assert_patch(view, ~p"/settings/mcp")
    view |> element("a[href='/settings/mcp/new']") |> render_click()
    assert_patch(view, ~p"/settings/mcp/new")
    refute has_element?(view, "#mcp-create-modal [role='alert']")
    assert has_element?(view, "#mcp-create-command")
    values = form_values(view, "mcp-create-form")
    assert values["provider_id"] == ""
    assert values["transport"] == "stdio"
    for key <- ["name", "command", "url"], do: assert(values[key] in [nil, ""])
  end

  test "custom fields survive provider mode and transport changes", %{conn: conn} do
    provider = create_backplane_provider("draft-provider", "https://backplane.example.test/v1")
    {:ok, view, _html} = live(conn, ~p"/settings/mcp/new")

    react_form_change(view, "mcp-create-form", %{
      "name" => "retained-manual",
      "command" => "npx",
      "args" => "-y\nserver",
      "env" => "KEY=value"
    })

    react_form_change(view, "mcp-create-form", %{"transport" => "streamable_http"})
    react_form_change(view, "mcp-create-form", %{"headers" => "X-Workspace: docs"})
    react_form_change(view, "mcp-create-form", %{"provider_id" => provider.id})
    react_form_change(view, "mcp-create-form", %{"provider_id" => ""})
    values = form_values(view, "mcp-create-form")
    assert values["name"] == "retained-manual"
    assert values["transport"] == "streamable_http"
    assert values["headers"] == "X-Workspace: docs"
    assert has_element?(view, "#mcp-create-headers")

    react_form_change(view, "mcp-create-form", %{"transport" => "stdio"})
    values = form_values(view, "mcp-create-form")
    assert values["command"] == "npx"
    assert values["args"] == "-y\nserver"
    assert values["env"] == "KEY=value"
    react_form_submit(view, "mcp-create-form", %{})
    assert_patch(view, ~p"/settings/mcp")
    config = MCPConfigs.get_by_name("retained-manual")
    assert config.provider_id == nil
    assert config.command == "npx"
    assert config.args == ["-y", "server"]
    assert config.env == %{"KEY" => "value"}
  end

  test "switching providers clears prior manual and provider URL overrides", %{conn: conn} do
    first = create_backplane_provider("first-provider", "https://first.example.test/v1")
    second = create_backplane_provider("second-provider", "https://second.example.test/v1")
    {:ok, view, _html} = live(conn, ~p"/settings/mcp/new")

    react_form_change(view, "mcp-create-form", %{
      "transport" => "streamable_http",
      "url" => "https://manual.example.test/mcp"
    })

    react_form_change(view, "mcp-create-form", %{"provider_id" => first.id})
    assert form_values(view, "mcp-create-form")["url"] == ""
    react_form_change(view, "mcp-create-form", %{"url" => "https://override.example.test/mcp"})
    react_form_change(view, "mcp-create-form", %{"provider_id" => second.id})
    assert form_values(view, "mcp-create-form")["url"] == ""
    react_form_submit(view, "mcp-create-form", %{"name" => "second-mcp"})
    assert_patch(view, ~p"/settings/mcp")
    assert config = Enum.find(MCPConfigs.list(), &(&1.provider_id == second.id))
    assert config.url == "https://second.example.test/mcp"
    assert config.config["provider_url_override"] == false
    refute Enum.any?(MCPConfigs.list(), &(&1.provider_id == first.id))
  end

  describe "MCP servers page" do
    test "identifies plugin sources and keeps identically named components in distinct rows", %{
      conn: conn
    } do
      short_name = "issue-tracker"
      first = install_plugin_mcp("team-tools", short_name)
      second = install_plugin_mcp("other-tools", short_name)
      manual = create_mcp_config(%{name: "team-tools-issue-tracker-deadbeef", command: "test"})
      {:ok, view, _html} = live(conn, ~p"/settings/mcp")

      assert has_element?(view, "##{@grid}[phx-hook='SynapsisDataGrid']")

      for {config, plugin_name} <- [{first, "team-tools"}, {second, "other-tools"}] do
        row = "[data-grid-row='#{config.id}']"
        detail = "#{row} a[href='/settings/mcp/#{config.id}']"
        assert grid_has_element?(view, @grid, detail, short_name)
        refute grid_has_element?(view, @grid, detail, plugin_name)
        refute grid_has_element?(view, @grid, detail, String.slice(config.id, 0, 8))
        assert grid_has_element?(view, @grid, "#{row} [data-label='Source'] .badge", "Plugin")
        assert grid_has_element?(view, @grid, "#{row} a[href='/settings/plugins']", plugin_name)
        start = "#{row} [phx-click='start_plugin'][phx-value-id='#{config.id}']"
        assert grid_has_element?(view, @grid, start)
        refute grid_has_element?(view, @grid, "#{row} [phx-click='delete_config']")
        assert grid_has_element?(view, @grid, "#{row} #mcp-disable-#{config.id}")
      end

      row = "[data-grid-row='#{manual.id}']"
      detail = "#{row} a[href='/settings/mcp/#{manual.id}']"
      assert grid_has_element?(view, @grid, detail, manual.name)
      refute grid_has_element?(view, @grid, "#{row} [data-label='Source'] .badge", "Plugin")
      assert grid_has_element?(view, @grid, "#{row} [phx-click='delete_config']")
    end

    test "clears a row's discovery failure after a successful refresh", %{conn: conn} do
      failed = create_mcp_config(%{name: "offline", command: "test"})
      other = create_mcp_config(%{name: "other", command: "test"})
      Application.put_env(:synapsis_core, :mcp_refresh, {NoopRefresh, :fail_source, [failed.id]})

      {:ok, view, _html} = live(conn, ~p"/settings/mcp")
      render_async(view)
      cell = "[data-grid-row='#{failed.id}'] [data-label='Tools']"
      assert grid_has_element?(view, @grid, cell, "Discovery failed")
      refute grid_has_element?(view, @grid, "[data-grid-row='#{other.id}']", "Discovery failed")
      refute has_element?(view, "[role='alert']", failed.id)

      Application.put_env(:synapsis_core, :mcp_refresh, {NoopRefresh, :refresh, []})
      view |> element("[phx-click='refresh_catalog']") |> render_click()
      render_async(view)
      refute grid_has_element?(view, @grid, cell, "Discovery failed")
    end

    test "mounts and renders heading", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/settings/mcp")
      assert html =~ "MCP Servers"
      assert has_element?(view, "h2", "MCP Servers")
    end

    test "shows breadcrumb navigation", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings/mcp")
      assert html =~ "Settings"
    end

    test "toolbar labels its icons and requires a selection before confirming changes", %{
      conn: conn
    } do
      create_mcp_config(%{name: "selectable", command: "test"})
      {:ok, view, _} = live(conn, ~p"/settings/mcp")
      render_async(view)
      toolbar = "#mcp-server-actions[role='toolbar']"

      for {control, icon} <- [
            {"button[phx-click='refresh_catalog']", "ui:refresh"},
            {"button[phx-click='show_import']", "ui:code"},
            {"a[href='/settings/mcp/new']", "ui:add"}
          ] do
        assert has_element?(
                 view,
                 "#{toolbar} #{control}[aria-label][title] svg[data-icon='#{icon}']"
               )
      end

      assert has_element?(view, "##{@grid}[data-grid-selection-event='select_servers']")
      refute grid_has_element?(view, @grid, "[phx-click='toggle_enabled']")
      refute grid_has_element?(view, @grid, "[data-label='Enabled'] input")

      for action <- ~w(enable disable) do
        id = "mcp-#{action}-selected"

        assert has_element?(
                 view,
                 "#{toolbar} ##{id}[disabled][command='show-modal'][aria-label] svg[data-icon='ui:#{action}']"
               )

        refute has_element?(view, "##{id}[phx-click]")
        assert has_element?(view, "#confirm-dialog-#{id} ##{id}-confirm[phx-click]")
      end
    end

    test "imports JSON through React and preserves validation feedback", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/mcp")
      view |> element("button[phx-click='show_import']") |> render_click()

      html = react_form_submit(view, "mcp-import-form", %{"json" => "invalid-json"})
      assert html =~ "Invalid JSON format"
      assert has_element?(view, "#mcp-import-modal [role='alert']", "Invalid JSON format")
      assert has_element?(view, "#mcp-import-modal [data-form-id='mcp-import-form']")

      json =
        Formata.JSON.encode!(%{
          "mcpServers" => %{"react-import" => %{"command" => "npx", "args" => ["--help"]}}
        })

      react_form_submit(view, "mcp-import-form", %{"json" => json})

      imported = MCPConfigs.get_by_name("react-import")
      assert imported.command == "npx"
      assert imported.args == ["--help"]
      refute has_element?(view, "[data-form-id='mcp-import-form']")
    end

    test "shows new server form on /new", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/settings/mcp/new")
      assert html =~ "New MCP Server"
      assert html =~ "Command"
      assert html =~ "Arguments (one per line)"
      assert html =~ "Environment Variables"
      assert has_element?(view, "[data-form-id='mcp-create-form']")
      assert_unique_form_ids(html)
    end

    test "Add MCP Server patches into a modal above the server list", %{conn: conn} do
      create_mcp_config(%{name: "behind-modal", command: "test-cmd"})
      {:ok, view, _html} = live(conn, ~p"/settings/mcp")

      view |> element("a[href='/settings/mcp/new']") |> render_click()
      assert_patch(view, ~p"/settings/mcp/new")

      assert has_element?(
               view,
               "dialog#mcp-create-modal[phx-hook='MCPFormModal'][data-close-event='hide_create'][aria-labelledby='mcp-create-modal-title']"
             )

      assert has_element?(view, "#mcp-create-modal-title", "New MCP Server")
      assert has_element?(view, "#mcp-create-modal #mcp-create-name[autofocus]")
      assert grid_has_element?(view, @grid, "a[href^='/settings/mcp/']", "behind-modal")
      refute has_element?(view, "#mcp-import-modal")

      view
      |> element("#mcp-create-modal button[phx-click='hide_create']", "Cancel")
      |> render_click()

      assert_patch(view, ~p"/settings/mcp")
      refute has_element?(view, "#mcp-create-modal")
      assert grid_has_element?(view, @grid, "a[href^='/settings/mcp/']", "behind-modal")
    end

    test "create modal closes on Escape, backdrop and header close notifications", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/mcp")

      for reason <- ["escape", "backdrop", "close"] do
        view |> element("a[href='/settings/mcp/new']") |> render_click()
        assert_patch(view, ~p"/settings/mcp/new")

        assert has_element?(
                 view,
                 "#mcp-create-modal button[command='close'][commandfor='mcp-create-modal']"
               )

        render_hook(view, "hide_create", %{"reason" => reason})
        assert_patch(view, ~p"/settings/mcp")
        refute has_element?(view, "#mcp-create-modal")
      end
    end

    test "import modal closes on Cancel and native dialog notifications", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/mcp")
      view |> element("button[phx-click='show_import']") |> render_click()

      assert has_element?(
               view,
               "dialog#mcp-import-modal[phx-hook='MCPFormModal'][data-close-event='hide_import'][aria-labelledby='mcp-import-modal-title']"
             )

      assert has_element?(view, "#mcp-import-modal #mcp-import-json[autofocus]")

      view
      |> element("#mcp-import-modal button[phx-click='hide_import']", "Cancel")
      |> render_click()

      refute has_element?(view, "#mcp-import-modal")

      for reason <- ["escape", "backdrop", "close"] do
        view |> element("button[phx-click='show_import']") |> render_click()
        render_hook(view, "hide_import", %{"reason" => reason})
        refute has_element?(view, "#mcp-import-modal")
      end
    end

    test "create and import modals replace each other and cancellation clears failed drafts", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/settings/mcp/new")
      render_hook(view, "show_import", %{})
      assert_patch(view, ~p"/settings/mcp")
      assert has_element?(view, "#mcp-import-modal")
      refute has_element?(view, "#mcp-create-modal")

      react_form_submit(view, "mcp-import-form", %{"json" => "invalid-draft"})
      assert has_element?(view, "#mcp-import-modal [role='alert']")

      view
      |> element("#mcp-import-modal button[phx-click='hide_import']", "Cancel")
      |> render_click()

      view |> element("a[href='/settings/mcp/new']") |> render_click()
      assert_patch(view, ~p"/settings/mcp/new")
      assert has_element?(view, "#mcp-create-modal")
      refute has_element?(view, "#mcp-import-modal")

      render_hook(view, "hide_create", %{})
      assert_patch(view, ~p"/settings/mcp")
      view |> element("button[phx-click='show_import']") |> render_click()
      refute has_element?(view, "#mcp-import-modal [role='alert']")
      assert has_element?(view, "#mcp-import-json", "")
    end

    test "new form switches HTTP transport fields", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/mcp/new")

      html =
        view
        |> react_form_change("mcp-create-form", %{
          "name" => "http-test",
          "transport" => "streamable_http"
        })

      assert html =~ "URL"
      assert html =~ "Headers (Name: Value, one per line)"
      assert html =~ ~s(name="headers")
      refute html =~ "Command"
      refute html =~ "Arguments (one per line)"
      refute html =~ "Environment Variables"
      assert_unique_form_ids(html)
    end

    test "creates MCP config from stdio form", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/mcp/new")

      view
      |> react_form_submit("mcp-create-form", %{
        "name" => "custom-test",
        "command" => "npx -y test-server",
        "transport" => "stdio"
      })

      assert_patch(view, "/settings/mcp")
      assert render(view) =~ "MCP server added"
      refute has_element?(view, "#mcp-create-modal")
    end

    test "creates HTTP MCP config from form", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/mcp/new")

      view
      |> react_form_change("mcp-create-form", %{
        "name" => "http-test",
        "transport" => "streamable_http"
      })

      view
      |> react_form_submit("mcp-create-form", %{
        "name" => "http-test",
        "transport" => "streamable_http",
        "url" => "http://localhost:7331/mcp",
        "headers" => "Authorization: Bearer test-token\nX-Workspace: docs\ninvalid"
      })

      assert_patch(view, "/settings/mcp")
      assert render(view) =~ "MCP server added"
      refute has_element?(view, "#mcp-create-modal")

      config = MCPConfigs.get_by_name("http-test")
      assert config.transport == "streamable_http"
      assert config.url == "http://localhost:7331/mcp"
      assert config.command in [nil, ""]
      assert config.args == []
      assert config.env == %{}

      assert config.headers == %{
               "Authorization" => "Bearer test-token",
               "X-Workspace" => "docs"
             }
    end

    test "rejects JSON pasted into the line-based headers field", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/mcp/new")

      view
      |> react_form_change("mcp-create-form", %{"transport" => "streamable_http"})

      html =
        view
        |> react_form_submit("mcp-create-form", %{
          "name" => "invalid-json-headers",
          "transport" => "streamable_http",
          "url" => "http://localhost/mcp",
          "headers" => ~s({"Authorization":"Bearer test-token"})
        })

      assert html =~ "Invalid headers. Use Name: Value, one per line, without JSON braces."
      assert has_element?(view, "#mcp-create-modal [role='alert']", "Invalid headers")
      assert MCPConfigs.get_by_name("invalid-json-headers") == nil
    end

    test "deletes MCP config", %{conn: conn} do
      config = create_mcp_config(%{name: "deletable", command: "test-cmd"})

      {:ok, view, html} = live(conn, ~p"/settings/mcp")
      assert html =~ "deletable"

      grid_click(view, @grid, ~s([phx-click="delete_config"][phx-value-id="#{config.id}"]))

      html = render(view)
      refute html =~ "deletable"
    end

    test "row confirmation sets an explicit state and disabling stops the running server", %{
      conn: conn
    } do
      config = create_mcp_config(%{name: "running-server", command: "test", enabled: true})

      {:ok, pid} =
        DynamicSupervisor.start_child(
          Synapsis.MCP.DynamicSupervisor,
          {FakeMCPServer, name: config.name}
        )

      on_exit(fn -> DynamicSupervisor.terminate_child(Synapsis.MCP.DynamicSupervisor, pid) end)
      monitor = Process.monitor(pid)
      {:ok, view, _} = live(conn, ~p"/settings/mcp")
      render_async(view)
      row = "[data-grid-row='#{config.id}']"
      assert grid_has_element?(view, @grid, "#{row} [phx-click='stop_plugin']")

      confirm_server_status(view, config.id, false)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 1_000
      refute MCPConfigs.get(config.id).enabled
      refute grid_has_element?(view, @grid, "#{row} [phx-click='start_plugin']:not([disabled])")

      render_hook(view, "set_enabled", %{"id" => config.id, "enabled" => "false"})
      render_async(view)
      refute MCPConfigs.get(config.id).enabled
      confirm_server_status(view, config.id, true)
      assert MCPConfigs.get(config.id).enabled
    end

    test "bulk confirmation updates only selected manual and plugin MCP servers", %{conn: conn} do
      plugin = install_plugin_mcp("team-tools", "tracker")
      manual = create_mcp_config(%{name: "manual", command: "test", enabled: true})
      other = create_mcp_config(%{name: "other", command: "test", enabled: true})
      {:ok, view, _} = live(conn, ~p"/settings/mcp")
      render_async(view)
      ids = [manual.id, plugin.id]
      render_hook(view, "select_servers", %{"ids" => [manual.id, "missing" | ids]})
      assert has_element?(view, "#mcp-selection-count", "2 selected")
      assert has_element?(view, "#mcp-enable-selected[disabled]")
      refute has_element?(view, "#mcp-disable-selected[disabled]")
      view |> element("#mcp-disable-selected-confirm") |> render_click()
      render_async(view)
      refute MCPConfigs.get(manual.id).enabled
      assert {:ok, %{"enabled" => false}} = PluginInventory.component(:mcp, plugin.id)
      assert MCPConfigs.get(other.id).enabled
      assert has_element?(view, "#mcp-enable-selected[disabled]")

      render_hook(view, "select_servers", %{"ids" => ids})
      assert has_element?(view, "#mcp-disable-selected[disabled]")
      refute has_element?(view, "#mcp-enable-selected[disabled]")
      view |> element("#mcp-enable-selected-confirm") |> render_click()
      render_async(view)
      assert MCPConfigs.get(manual.id).enabled
      assert {:ok, %{"enabled" => true}} = PluginInventory.component(:mcp, plugin.id)

      confirm_server_status(view, plugin.id, false)
      assert {:ok, %{"enabled" => false}} = PluginInventory.component(:mcp, plugin.id)

      refute grid_has_element?(
               view,
               @grid,
               "[phx-click='delete_config'][phx-value-id='#{plugin.id}']"
             )
    end

    test "a refresh prunes deleted selections and clearing the page disables bulk changes", %{
      conn: conn
    } do
      first = create_mcp_config(%{name: "first", command: "test", enabled: false})
      second = create_mcp_config(%{name: "second", command: "test", enabled: true})
      {:ok, view, _} = live(conn, ~p"/settings/mcp")
      render_async(view)
      render_hook(view, "select_servers", %{"ids" => [first.id, second.id]})
      assert has_element?(view, "#mcp-selection-count", "2 selected")

      assert has_element?(
               view,
               "#confirm-dialog-mcp-enable-selected",
               "Enable 1 selected MCP server?"
             )

      assert has_element?(
               view,
               "#confirm-dialog-mcp-disable-selected",
               "Disable 1 selected MCP server?"
             )

      assert {:ok, _} = MCPConfigs.delete(first)
      view |> element("[phx-click='refresh_catalog']") |> render_click()
      render_async(view)
      assert has_element?(view, "#mcp-selection-count", "1 selected")
      assert has_element?(view, "#mcp-enable-selected[disabled]")
      render_hook(view, "select_servers", %{"ids" => []})
      assert has_element?(view, "#mcp-disable-selected[disabled]")
      assert MCPConfigs.get(second.id).enabled
    end

    test "bulk updates continue if a server disappears before confirmation", %{conn: conn} do
      gone = create_mcp_config(%{name: "already-deleted", command: "test"})
      other = create_mcp_config(%{name: "remaining", command: "test"})
      {:ok, view, _} = live(conn, ~p"/settings/mcp")
      render_async(view)
      render_hook(view, "select_servers", %{"ids" => [gone.id, other.id]})
      assert {:ok, _} = MCPConfigs.delete(gone)
      view |> element("#mcp-disable-selected-confirm") |> render_click()
      assert render_async(view) =~ "Failed to update already-deleted"
      refute MCPConfigs.get(gone.id)
      refute MCPConfigs.get(other.id).enabled
    end

    test "displays env var count for config with env", %{conn: conn} do
      create_mcp_config(%{
        name: "env-server",
        command: "test",
        env: %{"KEY1" => "val1", "KEY2" => "val2"}
      })

      {:ok, _view, html} = live(conn, ~p"/settings/mcp")
      assert html =~ "2 env var(s)"
    end

    test "displays args for config with args", %{conn: conn} do
      create_mcp_config(%{
        name: "args-server",
        command: "npx",
        args: ["-y", "@test/server"]
      })

      {:ok, _view, html} = live(conn, ~p"/settings/mcp")
      assert html =~ "-y @test/server"
    end

    test "lists multiple MCP configs", %{conn: conn} do
      create_mcp_config(%{name: "server-a", command: "cmd-a"})
      create_mcp_config(%{name: "server-b", command: "cmd-b"})

      {:ok, _view, html} = live(conn, ~p"/settings/mcp")
      assert html =~ "server-a"
      assert html =~ "server-b"
    end

    test "delete_config with nonexistent id does not crash", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/mcp")
      html = render_hook(view, "delete_config", %{"id" => Ecto.UUID.generate()})
      assert is_binary(html)
    end

    test "empty state message shown when no configs", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings/mcp")
      assert html =~ "No MCP servers configured"
    end
  end

  defp confirm_server_status(view, id, enabled) do
    action = if enabled, do: "enable", else: "disable"
    trigger = "#mcp-#{action}-#{id}"
    cell = "[data-grid-row='#{id}'] [data-label='Actions']"

    assert grid_has_element?(
             view,
             @grid,
             "#{cell} #{trigger}[command='show-modal'][aria-label] svg[data-icon='ui:#{action}']"
           )

    refute grid_has_element?(view, @grid, "#{trigger}[phx-click]")

    grid_click(
      view,
      @grid,
      "#{trigger}-confirm[phx-click='set_enabled'][phx-value-id='#{id}'][phx-value-enabled='#{enabled}']"
    )

    render_async(view)
  end

  defp install_plugin_mcp(plugin_name, short_name) do
    installation_id = Ecto.UUID.generate()
    component_id = PluginInventory.component_id([installation_id, "mcp", short_name])
    release_id = Ecto.UUID.generate()

    {:ok, _} =
      Store.put(:plugin, %{
        "id" => installation_id,
        "kind" => "marketplace_installation",
        "name" => plugin_name,
        "release_id" => release_id,
        "mcp" => [
          %{
            "id" => component_id,
            "name" => "#{plugin_name}-#{short_name}-#{String.slice(component_id, 0, 8)}",
            "transport" => "stdio",
            "command" => "test",
            "enabled" => true,
            "config" => %{"plugin_release_id" => release_id}
          }
        ]
      })

    on_exit(fn -> Store.delete(:plugin, installation_id) end)
    MCPConfigs.get(component_id)
  end

  defp form_values(view, id) do
    view
    |> element("[data-form-id='#{id}']")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-initial-values]")
    |> LazyHTML.attribute("data-initial-values")
    |> hd()
    |> Formata.JSON.decode!()
  end

  defp create_backplane_provider(name, base_url) do
    {:ok, provider} =
      Synapsis.Providers.create(%{
        name: name <> "-" <> Ecto.UUID.generate(),
        type: "openai",
        config: %{"preset" => "backplane"},
        base_url: base_url
      })

    on_exit(fn ->
      for source <- Synapsis.Backplane.Connection.list(),
          source.provider_id == provider.id,
          do: Synapsis.Backplane.Connection.delete(source)

      for config <- MCPConfigs.list(),
          config.provider_id == provider.id,
          do: MCPConfigs.delete(config)

      Synapsis.Providers.delete(provider.id)
    end)

    provider
  end
end
