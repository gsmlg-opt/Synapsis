defmodule SynapsisWeb.ToolSettingsLiveTest do
  use SynapsisWeb.ConnCase

  import SynapsisWeb.ReactFormHelpers

  alias Synapsis.{BuiltInTools, Credentials, MCPConfigs, Toolsets}
  alias Synapsis.Agent.Tools.DisplayCatalog
  alias Synapsis.Config.Store

  setup tags do
    if tags[:host_settings] do
      previous = Store.get(:built_in_tools, "default")
      Store.delete(:built_in_tools, "default")

      on_exit(fn ->
        case previous do
          {:ok, record} -> Store.put(:built_in_tools, record)
          {:error, :not_found} -> Store.delete(:built_in_tools, "default")
        end
      end)
    end

    :ok
  end

  test "the three tool sections share navigation on list, create, and edit pages", %{conn: conn} do
    {:ok, toolset} = Toolsets.create(%{name: unique_name("toolset")})
    {:ok, mcp} = MCPConfigs.create(%{name: unique_name("mcp"), command: "false", enabled: false})
    on_exit(fn -> Toolsets.delete(toolset) end)
    on_exit(fn -> MCPConfigs.delete(mcp) end)

    destinations = [
      {~p"/settings/tools", "Toolset"},
      {~p"/settings/tools/built-in", "Built in"},
      {~p"/settings/mcp", "MCP"}
    ]

    for {path, active} <-
          destinations ++
            [
              {~p"/settings/tools/new", "Toolset"},
              {~p"/settings/tools/#{toolset.id}/edit", "Toolset"},
              {~p"/settings/mcp/new", "MCP"},
              {~p"/settings/mcp/#{mcp.id}", "MCP"}
            ] do
      {:ok, view, _html} = live(conn, path)

      for nav <- ["settings-sidebar", "settings-mobile-nav"] do
        assert has_element?(
                 view,
                 "[data-testid='#{nav}'] a[href='/settings/tools'][aria-current='page']",
                 "Tools"
               )

        assert has_element?(view, "[data-testid='#{nav}'] a[href='/settings']", "General")
      end

      assert has_element?(
               view,
               "[data-testid='settings-layout'] main [data-testid='tool-settings-layout'] nav[aria-label='Tool settings']"
             )

      assert has_element?(view, "nav[aria-label='Tool settings'] a[aria-current='page']", active)

      for {destination, label} <- destinations do
        assert has_element?(
                 view,
                 "nav[aria-label='Tool settings'] a[href='#{destination}']",
                 label
               )
      end
    end
  end

  test "Settings creates and edits the same Toolsets as Agent", %{conn: conn} do
    name = unique_name("shared-toolset")
    {:ok, view, _html} = live(conn, ~p"/settings/tools/new")

    react_form_submit(view, "toolset-form", %{
      "toolset" => %{"name" => name},
      "tool_names" => ["synapsis::file_read"]
    })

    assert_redirect(view, ~p"/settings/tools")
    toolset = Enum.find(Toolsets.list(), &(&1.name == name))
    on_exit(fn -> Toolsets.delete(toolset) end)
    assert toolset.tool_names == ["synapsis::file_read"]

    {:ok, settings, _html} = live(conn, ~p"/settings/tools")

    assert grid_has_element?(
             settings,
             "toolsets-table",
             "a[href='/settings/tools/#{toolset.id}/edit']"
           )

    {:ok, editor, _html} = live(conn, ~p"/settings/tools/#{toolset.id}/edit")

    react_form_submit(editor, "toolset-form", %{"toolset" => %{"description" => "Shared group"}})

    assert_redirect(editor, ~p"/settings/tools")
    {:ok, agent_view, _html} = live(conn, ~p"/agent/toolsets")
    assert has_element?(agent_view, "#toolsets-table", "Shared group")
  end

  test "Built in lists each registered tool once and opens its information in a dialog", %{
    conn: conn
  } do
    {:ok, view, html} = live(conn, ~p"/settings/tools/built-in")
    catalog = DisplayCatalog.list()
    assert tool_names(html) == Enum.sort(Enum.map(catalog, & &1.name))
    refute has_element?(view, "#built-in-tool-modal")
    refute has_element?(view, "[name='agent_id']")

    for %{name: name} <- catalog do
      assert has_element?(
               view,
               "button[data-tool-name='#{name}'][aria-haspopup='dialog'][phx-value-name='#{name}']",
               name
             )
    end

    plain = Enum.find(catalog, &(&1.name == "clock::curr_time"))
    path = detail_path(plain.name)
    view |> element("button[data-tool-name='#{plain.name}']") |> render_click()
    assert_patch(view, path)
    assert has_element?(view, "dialog#built-in-tool-modal h2", plain.name)

    assert has_element?(
             view,
             "#built-in-tool-modal #built-in-tool-description",
             plain.description
           )

    assert has_element?(view, "#built-in-tool-modal", "uses the host defaults")
    refute has_element?(view, "#built-in-tool-settings")
    assert tool_names(render(view)) == Enum.sort(Enum.map(catalog, & &1.name))

    assert {:error, {_kind, %{to: "/settings/tools/built-in"}}} =
             live(conn, detail_path("unknown::missing"))
  end

  test "catalog filtering matches exact identifiers, descriptions and categories", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings/tools/built-in")
    catalog = DisplayCatalog.list()
    assert tool_names(filter(view, "clock::curr_time")) == ["clock::curr_time"]
    assert "synapsis::browser" in tool_names(filter(view, "DevTools Protocol"))

    orchestration =
      catalog
      |> Enum.filter(&(&1.category == :orchestration))
      |> Enum.map(& &1.name)
      |> Enum.sort()

    assert tool_names(filter(view, "Orchestration")) == orchestration
    assert tool_names(filter(view, "not-an-installed-tool-name")) == []
    assert length(tool_names(filter(view, ""))) == length(catalog)
  end

  test "opening and dismissing a dialog keep the filtered catalog in place", %{conn: conn} do
    query = "DevTools Protocol"
    index = ~p"/settings/tools/built-in?#{%{q: query}}"
    name = "synapsis::browser"
    detail = ~p"/settings/tools/built-in/#{name}?#{%{q: query}}"
    {:ok, list, _} = live(conn, ~p"/settings/tools/built-in")

    filter(list, query)
    assert_patch(list, index)
    list |> element("button[data-tool-name='#{name}']") |> render_click()
    assert_patch(list, detail)
    assert has_element?(list, "dialog#built-in-tool-modal #built-in-browser-port")
    assert tool_names(render(list)) == [name]

    render_hook(list, "close_tool", %{})
    assert_patch(list, index)
    refute has_element?(list, "dialog#built-in-tool-modal")
    assert tool_names(render(list)) == [name]
    assert has_element?(list, "input[name=q][value='#{query}']")
  end

  test "a pending search change updates the list without closing the modal or resetting its draft",
       %{conn: conn} do
    tool = "synapsis::browser"
    {:ok, view, _} = live(conn, ~p"/settings/tools/built-in")
    view |> element("button[data-tool-name='#{tool}']") |> render_click()
    assert_patch(view, detail_path(tool))
    change_settings(view, %{"browser" => %{"port" => "9235"}})

    filter(view, "browser")
    assert_patch(view, ~p"/settings/tools/built-in/#{tool}?#{%{q: "browser"}}")
    assert tool_names(render(view)) == [tool]
    assert has_element?(view, "#built-in-tool-modal #built-in-browser-port[value='9235']")
    render_hook(view, "close_tool", %{})
    assert_patch(view, ~p"/settings/tools/built-in?#{%{q: "browser"}}")
  end

  test "tools with shared settings link to their host configuration", %{conn: conn} do
    for {tool, destination} <- [
          {"memory::search", ~p"/settings/memory"},
          {"synapsis::memory_source_search", ~p"/settings/memory"},
          {"read_mcp_resource", ~p"/settings/mcp"},
          {"synapsis::skills_search", ~p"/settings/skills"}
        ] do
      {:ok, view, _} = live(conn, detail_path(tool))
      assert has_element?(view, "dialog#built-in-tool-modal a[href='#{destination}']")
      refute has_element?(view, "#built-in-tool-settings")
    end
  end

  @tag :host_settings
  test "fetch and browser settings open independently and save on the host", %{conn: conn} do
    {:ok, fetch, fetch_html} = live(conn, detail_path("web::fetch"))
    {:ok, browser, browser_html} = live(conn, detail_path("synapsis::browser"))

    assert has_element?(fetch, "#built-in-fetch-backend option[value='elixir'][selected]")
    refute fetch_html =~ "allowed hosts"
    refute browser_html =~ "Default profile"
    refute has_element?(fetch, "[name='agent_id']")
    refute has_element?(fetch, "#built-in-browser-port")
    refute has_element?(fetch, "#built-in-lightpanda-executable")
    refute has_element?(browser, "#built-in-fetch-backend")
    refute has_element?(browser, "#built-in-search-provider")

    change_settings(fetch, %{"web_fetch" => %{"backend" => "lightpanda"}})
    assert has_element?(fetch, "#built-in-lightpanda-executable")
    refute has_element?(fetch, "#built-in-firecrawl-url")
    save_settings(fetch, %{"web_fetch" => %{"lightpanda_executable" => "/opt/bin/lightpanda"}})
    assert_patch(fetch, ~p"/settings/tools/built-in")
    refute has_element?(fetch, "#built-in-tool-modal")
    assert render(fetch) =~ "Web Fetch settings saved"

    save_settings(browser, %{
      "browser" => %{
        "port" => "9243",
        "startup_command" => "chromium --remote-debugging-port=9243",
        "idle_timeout_seconds" => "0"
      }
    })

    settings = BuiltInTools.get()
    assert settings["web_fetch"]["backend"] == "lightpanda"
    assert settings["web_fetch"]["lightpanda_executable"] == "/opt/bin/lightpanda"
    assert settings["browser"]["port"] == 9243
    assert settings["browser"]["idle_timeout_seconds"] == 0
    assert settings["browser"]["startup_command"] == "chromium --remote-debugging-port=9243"

    {:ok, reopened_fetch, _} = live(conn, detail_path("web::fetch"))
    {:ok, reopened_browser, _} = live(conn, detail_path("synapsis::browser"))

    assert has_element?(
             reopened_fetch,
             "#built-in-lightpanda-executable[value='/opt/bin/lightpanda']"
           )

    assert has_element?(reopened_browser, "#built-in-browser-port[value='9243']")
  end

  @tag :host_settings
  test "search backend changes keep each credential and endpoint with its service", %{conn: conn} do
    key = create_credential()
    {:ok, fetch, _} = live(conn, detail_path("web::fetch"))
    {:ok, search, _} = live(conn, detail_path("synapsis::web_search"))

    for {value, name} <- [{"ollama", "Ollama Cloud"}, {"exa", "Exa"}, {"tavily", "Tavily"}] do
      assert has_element?(search, "#built-in-search-provider option[value='#{value}']", name)
    end

    change_settings(fetch, %{"web_fetch" => %{"backend" => "firecrawl"}})

    assert has_element?(
             fetch,
             "#built-in-firecrawl-credential option[value='#{key.id}']",
             key.name
           )

    refute render(fetch) =~ "test-service-key"
    save_settings(fetch, %{"web_fetch" => %{"credential_id" => key.id}})

    change_settings(search, %{"web_search" => %{"provider" => "exa"}})

    change_settings(search, %{
      "exa" => %{"credential_id" => key.id, "base_url" => "https://search.example.test"},
      "web_search" => %{"provider" => "tavily"}
    })

    refute has_element?(
             search,
             "#built-in-search-credential-tavily option[value='#{key.id}'][selected]"
           )

    refute has_element?(
             search,
             "#built-in-search-url-tavily[value='https://search.example.test']"
           )

    change_settings(search, %{"web_search" => %{"provider" => "exa"}})

    assert has_element?(
             search,
             "#built-in-search-credential-exa option[value='#{key.id}'][selected]"
           )

    save_settings(search, %{})
    settings = BuiltInTools.get()
    assert settings["web_search"]["provider"] == "exa"
    assert settings["web_search"]["credential_id"] == key.id
    assert settings["web_search"]["base_url"] == "https://search.example.test"
    assert settings["web_fetch"]["backend"] == "firecrawl"
    assert settings["web_fetch"]["credential_id"] == key.id

    {:ok, credentials, _} = live(conn, ~p"/settings/credentials")
    assert has_element?(credentials, "a[href='#{detail_path("web::fetch")}']", "Web Fetch")

    assert has_element?(
             credentials,
             "a[href='#{detail_path("synapsis::web_search")}']",
             "Web Search"
           )

    search |> element("button[data-tool-name='synapsis::web_search']") |> render_click()
    change_settings(search, %{"web_search" => %{"provider" => ""}})
    save_settings(search, %{})
    assert BuiltInTools.get()["web_search"] == %{}
  end

  @tag :host_settings
  test "dedicated Tavily and Firecrawl details persist and clear their independent overrides", %{
    conn: conn
  } do
    key = create_credential()

    {:ok, baseline} =
      BuiltInTools.save(
        %{
          "web_fetch" => %{"backend" => "firecrawl", "credential_id" => key.id},
          "web_search" => %{"provider" => "tavily", "credential_id" => key.id}
        },
        BuiltInTools.get()
      )

    for {section, provider} <- [{"tavily_search", "tavily"}, {"firecrawl_search", "firecrawl"}] do
      path = detail_path("synapsis::" <> section)
      {:ok, view, _} = live(conn, path)
      field = "select[name='settings[#{section}][provider]']"

      assert has_element?(view, "#{field} option[value='']")
      refute has_element?(view, "#built-in-search-provider")
      change_settings(view, %{section => %{"provider" => provider}})

      assert has_element?(
               view,
               "select[name='settings[#{section}][credential_id]'] option[value='#{key.id}']",
               key.name
             )

      base = "https://#{provider}.example.test"
      save_settings(view, %{section => %{"base_url" => base, "credential_id" => key.id}})

      assert BuiltInTools.get()[section] == %{
               "provider" => provider,
               "base_url" => base,
               "credential_id" => key.id
             }

      assert BuiltInTools.get()["web_search"] == baseline["web_search"]
      assert BuiltInTools.get()["web_fetch"] == baseline["web_fetch"]

      {:ok, reopened, _} = live(conn, path)
      assert has_element?(reopened, "#{field} option[value='#{provider}'][selected]")
      change_settings(reopened, %{section => %{"provider" => ""}})
      save_settings(reopened, %{})
      refute Map.has_key?(BuiltInTools.get(), section)
    end
  end

  @tag :host_settings
  test "a detail form cannot update another tool through extra submitted fields", %{conn: conn} do
    search = %{"provider" => "searxng", "base_url" => "https://search.example.test"}
    {:ok, _} = Store.put(:built_in_tools, %{"id" => "default", "web_search" => search})
    original = BuiltInTools.get()
    {:ok, browser, _} = live(conn, detail_path("synapsis::browser"))

    browser
    |> element("#built-in-tool-settings")
    |> render_submit(%{
      "settings" => %{
        "browser" => %{"port" => "9230"},
        "web_search" => %{"provider" => ""},
        "web_fetch" => %{"backend" => "lightpanda"}
      }
    })

    settings = BuiltInTools.get()
    assert settings["browser"]["port"] == 9230
    assert settings["web_fetch"] == original["web_fetch"]
    assert settings["web_search"] == search

    {:ok, search_view, _} = live(conn, detail_path("synapsis::web_search"))

    assert has_element?(
             search_view,
             "#built-in-search-provider option[value='searxng'][selected]"
           )

    save_settings(search_view, %{})
    assert BuiltInTools.get()["web_search"] == search
  end

  @tag :host_settings
  test "stale saves retain the operator's draft and newer settings on the same detail", %{
    conn: conn
  } do
    path = detail_path("synapsis::browser")
    {:ok, first, _} = live(conn, path)
    {:ok, second, _} = live(conn, path)
    save_settings(first, %{"browser" => %{"port" => "9223"}})
    save_settings(second, %{"browser" => %{"port" => "9224"}})

    assert has_element?(second, "dialog [role=alert]", "changed in another editor")
    assert has_element?(second, "#built-in-browser-port[value='9224']")
    assert BuiltInTools.get()["browser"]["port"] == 9223
  end

  @tag :host_settings
  test "invalid settings stay in the modal and dismissal discards the draft before reopening", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, detail_path("web::fetch"))
    original = BuiltInTools.get()
    change_settings(view, %{"web_fetch" => %{"backend" => "firecrawl"}})
    save_settings(view, %{"web_fetch" => %{"base_url" => "https://example.test/?invalid=1"}})

    assert has_element?(view, "#built-in-tool-modal [role=alert]", "base URL")
    assert has_element?(view, "#built-in-firecrawl-url[value='https://example.test/?invalid=1']")
    assert BuiltInTools.get() == original

    render_hook(view, "close_tool", %{})
    assert_patch(view, ~p"/settings/tools/built-in")
    view |> element("button[data-tool-name='web::fetch']") |> render_click()

    assert has_element?(
             view,
             "#built-in-tool-modal #built-in-fetch-backend option[value='elixir'][selected]"
           )

    refute has_element?(view, "#built-in-tool-error")
    refute has_element?(view, "#built-in-firecrawl-url")
    assert BuiltInTools.get() == original
  end

  defp create_credential do
    {:ok, credential} =
      Credentials.create(%{name: unique_name("service"), key: "test-service-key"})

    on_exit(fn ->
      Store.delete(:built_in_tools, "default")
      Credentials.delete(credential)
    end)

    credential
  end

  defp detail_path(name), do: ~p"/settings/tools/built-in/#{name}"

  defp filter(view, query),
    do: view |> form("#built-in-tool-filter", %{"q" => query}) |> render_change()

  defp tool_names(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query("button[data-tool-name]")
    |> LazyHTML.attribute("data-tool-name")
    |> Enum.sort()
  end

  defp change_settings(view, values),
    do: view |> form("#built-in-tool-settings", %{"settings" => values}) |> render_change()

  defp save_settings(view, values),
    do: view |> form("#built-in-tool-settings", %{"settings" => values}) |> render_submit()

  defp unique_name(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"
end
