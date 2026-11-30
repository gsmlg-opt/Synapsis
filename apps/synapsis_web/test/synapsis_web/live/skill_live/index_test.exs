defmodule SynapsisWeb.SkillLive.IndexTest do
  use SynapsisWeb.ConnCase

  alias Synapsis.{AgentConfigs, Skills}

  test "an open source picker refreshes providers added and deleted elsewhere", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings/skills")
    render_async(view)

    {:ok, provider} =
      Synapsis.Providers.create(%{
        name: "live-source-#{System.unique_integer([:positive])}",
        type: "openai",
        preset: "backplane",
        base_url: "https://backplane.example.test/v1"
      })

    Phoenix.PubSub.broadcast(Synapsis.PubSub, "providers:catalog", {:provider_catalog_changed})
    render_async(view)

    assert has_element?(
             view,
             "#skill-source-provider option[value='#{provider.id}']"
           )

    assert {:ok, _} = Synapsis.Providers.delete(provider.id)
    Phoenix.PubSub.broadcast(Synapsis.PubSub, "providers:catalog", {:provider_catalog_changed})
    render_async(view)

    refute has_element?(
             view,
             "#skill-source-provider option[value='#{provider.id}']"
           )
  end

  setup do
    Synapsis.DataCase.clear_config_store(:skill)
    :ok
  end

  test "offers explicit provider sources without creating one on provider creation", %{conn: conn} do
    {:ok, provider} =
      Synapsis.Providers.create(%{
        name: "skill-provider-#{System.unique_integer([:positive])}",
        type: "openai",
        config: %{"preset" => "backplane"},
        base_url: "https://backplane.example.test/v1"
      })

    on_exit(fn -> Synapsis.Providers.delete(provider.id) end)
    refute Enum.any?(Synapsis.Backplane.Connection.list(), &(&1.provider_id == provider.id))
    {:ok, view, _} = live(conn, ~p"/settings/skills")
    render_async(view)

    assert has_element?(
             view,
             "#skill-actions button[command='show-modal'][commandfor='skill-sources-modal'][aria-label='Remote skill sources'] svg"
           )

    refute has_element?(view, "dialog#skill-sources-modal[open]")

    view
    |> form("dialog#skill-sources-modal #skill-source-form", %{"provider_id" => provider.id})
    |> render_submit()

    render_async(view)

    assert has_element?(
             view,
             "dialog#skill-sources-modal [role='status']",
             "Remote skill source added"
           )

    assert source =
             Enum.find(Synapsis.Backplane.Connection.list(), &(&1.provider_id == provider.id))

    assert source.connection_options["enabled_surfaces"] == ["skills"]
    assert has_element?(view, "[data-source-id='#{source.id}']", provider.name)
    refute has_element?(view, "[data-source-id='#{source.id}']", source.name)
    Synapsis.Backplane.Connection.delete(source)
  end

  test "identifies a missing provider and explains the failed refresh", %{conn: conn} do
    {provider, source} = create_source()
    # Simulate an external config deletion without provider cleanup removing the source.
    :ok = Synapsis.Config.Store.Server.delete(:provider, provider.id)

    {:ok, view, _} = live(conn, ~p"/settings/skills")
    render_async(view)

    reason =
      "Provider #{provider.id} no longer exists. Choose a provider and click Add remote source."

    assert has_element?(view, "[data-source-id='#{source.id}']", reason)

    assert has_element?(
             view,
             "[data-source-id='#{source.id}'] a[href='/settings/providers']",
             "Manage providers"
           )

    view
    |> element("[phx-click='refresh_source'][phx-value-id='#{source.id}']")
    |> render_click()

    assert render_async(view) =~ "Remote skill discovery failed. #{reason}"
    assert {:ok, orphan} = Synapsis.Backplane.Connection.get(source.id)
    assert orphan.provider_id == provider.id
  end

  test "explains disabled providers", %{conn: conn} do
    {provider, source} = create_source()
    {:ok, _} = Synapsis.Providers.update(provider.id, %{enabled: false})

    {:ok, view, _} = live(conn, ~p"/settings/skills")
    render_async(view)

    assert has_element?(
             view,
             "[data-source-id='#{source.id}']",
             "Provider #{provider.name} is disabled. Enable it in Providers."
           )
  end

  test "omits a tools-only source whose provider no longer exists", %{conn: conn} do
    {provider, source} = create_source(%{}, "tools")
    :ok = Synapsis.Config.Store.Server.delete(:provider, provider.id)

    {:ok, view, _} = live(conn, ~p"/settings/skills")
    render_async(view)
    refute has_element?(view, "[data-source-id='#{source.id}']")
    assert {:ok, _} = Synapsis.Backplane.Connection.get(source.id)
  end

  test "explains catalog authentication failures and refreshes after a credential is linked", %{
    conn: conn
  } do
    server = Gaoxy.Test.open()
    {provider, source} = create_source(%{base_url: Gaoxy.Test.url(server)})
    route = "/skill-protocol/v1/catalog"

    Gaoxy.Test.stub(server, "GET", route, fn conn ->
      case Plug.Conn.get_req_header(conn, "authorization") do
        [] ->
          Plug.Conn.send_resp(conn, 401, "")

        ["Bearer test-read-token"] ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"protocol_version":"1","data":[],"next_cursor":null}))
      end
    end)

    {:ok, view, _} = live(conn, ~p"/settings/skills")
    render_async(view)
    button = "[phx-click='refresh_source'][phx-value-id='#{source.id}']"
    row = "[data-source-id='#{source.id}']"
    view |> element(button) |> render_click()

    assert render_async(view) =~
             "Remote skill discovery failed. Backplane requires a valid credential"

    render_async(view)
    assert has_element?(view, "#{row} [role='alert']", "HTTP 401")
    assert has_element?(view, "#{row} a[href='/settings/providers/#{provider.id}']")

    {:ok, credential} =
      Synapsis.Credentials.create(%{name: "catalog read", key: "test-read-token"})

    {:ok, _} = Synapsis.Providers.update(provider.id, %{credential_id: credential.id})

    on_exit(fn ->
      Synapsis.Providers.delete(provider.id)
      Synapsis.Credentials.delete(credential.id)
    end)

    view |> element(button) |> render_click()
    assert render_async(view) =~ "Remote skills refreshed"
    render_async(view)
    refute has_element?(view, "#{row} [role='alert']")
  end

  test "explains an unavailable credential reference", %{conn: conn} do
    {:ok, credential} = Synapsis.Credentials.create(%{name: "skill-source-key", key: "test-key"})
    {provider, source} = create_source(%{credential_id: credential.id})
    on_exit(fn -> Synapsis.Credentials.delete(credential.id) end)
    :ok = Synapsis.Config.Store.Server.delete(:credential, credential.id)

    {:ok, view, _} = live(conn, ~p"/settings/skills")
    render_async(view)

    assert has_element?(
             view,
             "[data-source-id='#{source.id}']",
             "Provider #{provider.name} credential is unavailable. Update it in Providers."
           )
  end

  test "reports a successful skill refresh when the same source fails MCP discovery", %{
    conn: conn
  } do
    server = Gaoxy.Test.open()
    {provider, source} = create_source(%{base_url: Gaoxy.Test.url(server)})
    {:ok, _} = Synapsis.Backplane.select_provider(provider.id, "tools")

    Gaoxy.Test.stub(server, "POST", "/mcp", fn conn -> Plug.Conn.send_resp(conn, 403, "") end)

    Gaoxy.Test.stub(server, "GET", "/skill-protocol/v1/catalog", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"protocol_version":"1","data":[],"next_cursor":null}))
    end)

    {:ok, view, _} = live(conn, ~p"/settings/skills")
    render_async(view)
    view |> element("[phx-click='refresh_source'][phx-value-id='#{source.id}']") |> render_click()
    assert render_async(view) =~ "Remote skills refreshed. Check source status for tools."
    render_async(view)
    assert has_element?(view, "[data-source-id='#{source.id}'] [role='alert']", "tools:")
  end

  test "explains a missing provider endpoint", %{conn: conn} do
    {provider, source} = create_source()
    {:ok, _} = Synapsis.Providers.update(provider.id, %{base_url: nil})

    {:ok, view, _} = live(conn, ~p"/settings/skills")
    render_async(view)

    assert has_element?(
             view,
             "[data-source-id='#{source.id}']",
             "Provider #{provider.name} has no endpoint. Set its base URL in Providers."
           )
  end

  test "explains that a tools source requires explicit skill selection", %{conn: conn} do
    {_provider, source} = create_source(%{}, "tools")

    {:ok, view, _} = live(conn, ~p"/settings/skills")
    render_async(view)

    assert has_element?(
             view,
             "[data-source-id='#{source.id}']",
             "Skills not enabled. Choose this provider and click Add remote source to enable skill discovery."
           )

    assert has_element?(
             view,
             "[phx-click='refresh_source'][phx-value-id='#{source.id}'][disabled]"
           )

    assert render_click(view, "refresh_source", %{"id" => source.id}) =~
             "Skills not enabled. Choose this provider and click Add remote source to enable skill discovery."

    assert {:ok, unchanged} = Synapsis.Backplane.Connection.get(source.id)
    assert unchanged.connection_options["enabled_surfaces"] == ["tools"]
  end

  describe "skills page" do
    test "renders the page shell before loading the skills table", %{conn: conn} do
      {:ok, skill} = Skills.create(%{name: "asynchronously-loaded-skill"})

      conn = get(conn, ~p"/settings/skills")
      html = html_response(conn, 200)
      assert html =~ "Loading skills"
      refute html =~ ~s(id="skills-table")
      refute html =~ skill.name

      {:ok, view, _} = live(conn)
      render_async(view)
      assert has_element?(view, "h1", "Skills")

      assert grid_has_element?(
               view,
               "skills-table",
               "a[href='/settings/skills/#{skill.id}']",
               skill.name
             )

      refute render(view) =~ "Loading skills"
    end

    test "shows breadcrumb navigation", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings/skills")
      assert html =~ "Settings"
    end

    test "lists local and remote skills in one table without creating or deleting them", %{
      conn: conn
    } do
      {provider, source} = create_source()
      {:ok, local} = Skills.create(%{name: "local-skill", is_builtin: true})

      {:ok, remote} =
        Skills.create(%{
          name: "remote-skill",
          config_overrides: %{"backplane_source_id" => source.id}
        })

      {:ok, view, _} = live(conn, ~p"/settings/skills")
      render_async(view)

      assert grid_has_element?(view, "skills-table", "[data-grid-row]", local.name)
      assert grid_has_element?(view, "skills-table", "[data-grid-row]", remote.name)

      assert grid_has_element?(
               view,
               "skills-table",
               "[data-grid-row] [data-label='Source']",
               provider.name
             )

      refute grid_has_element?(view, "skills-table", "[data-label='Source']", source.name)
      assert grid_has_element?(view, "skills-table", "[data-label='Scope'] .badge", "global")
      refute has_element?(view, "form[phx-submit='create_skill']")
      refute has_element?(view, "button[phx-click='delete_skill']")
    end

    test "shows skill descriptions in a fixed-width column with the full text in a popover", %{
      conn: conn
    } do
      description = String.duplicate("A long skill description. ", 12) <> "Last sentence."
      {:ok, skill} = Skills.create(%{name: "description-skill", description: description})
      {:ok, view, _} = live(conn, ~p"/settings/skills")
      render_async(view)
      popover_id = "skill-description-#{skill.id}"

      refute grid_has_element?(view, "skills-table", "[data-label='Name']", description)

      assert grid_has_element?(
               view,
               "skills-table",
               "[data-label='Description'] button.w-64.truncate[commandfor='#{popover_id}']",
               description
             )

      assert grid_has_element?(
               view,
               "skills-table",
               "##{popover_id}[popover='auto']",
               description
             )
    end

    @tag :tmp_dir
    test "reads manual invocation flags from configured local files", %{conn: conn, tmp_dir: root} do
      manual = "---\nname: manual\ndisable-model-invocation: true\n---\nBody"
      File.mkdir_p!(Path.join(root, "manual"))
      File.write!(Path.join([root, "manual", "SKILL.md"]), manual)

      [manual, missing] =
        for name <- ["manual", "missing"] do
          {:ok, skill} =
            Skills.create(%{name: name, config_overrides: %{"source" => "local", "root" => root}})

          skill
        end

      {:ok, view, _} = live(conn, ~p"/settings/skills")
      render_async(view)

      badge = "[data-label='disable-model-invocation'] [title='disable-model-invocation: true']"

      assert grid_has_element?(
               view,
               "skills-table",
               "[data-grid-row='#{manual.id}'] #{badge}"
             )

      assert grid_has_element?(view, "skills-table", "[data-grid-row]", "missing")

      refute grid_has_element?(
               view,
               "skills-table",
               "[data-grid-row='#{missing.id}'] #{badge}"
             )
    end

    test "labels manual-only skills from front matter or synchronized metadata", %{conn: conn} do
      {:ok, _local} =
        Skills.create(%{
          name: "local-manual",
          system_prompt_fragment:
            "---\nname: local-manual\ndescription: Manual\ndisable-model-invocation: true\n---\nBody"
        })

      for {name, flag} <- [{"remote-manual", true}, {"automatic", false}] do
        {:ok, _skill} =
          Skills.create(%{
            name: name,
            config_overrides: %{"source_metadata" => %{"disable_model_invocation" => flag}}
          })
      end

      {:ok, _hidden} =
        Skills.create(%{name: "hidden", config_overrides: %{"prompt_visible" => false}})

      {:ok, view, _} = live(conn, ~p"/settings/skills")
      render_async(view)
      badge = "[data-label='disable-model-invocation'] [title='disable-model-invocation: true']"

      ids = Map.new(Skills.list(), &{&1.name, &1.id})

      for name <- ["local-manual", "remote-manual"] do
        assert grid_has_element?(
                 view,
                 "skills-table",
                 "[data-grid-row='#{ids[name]}'] #{badge}"
               )
      end

      for name <- ["automatic", "hidden"] do
        refute grid_has_element?(
                 view,
                 "skills-table",
                 "[data-grid-row='#{ids[name]}'] #{badge}"
               )
      end
    end

    test "disables and re-enables a remote skill globally", %{conn: conn} do
      {_provider, source} = create_source()
      {:ok, agent} = AgentConfigs.create(%{name: "skill-status-agent"})

      {:ok, skill} =
        Skills.create(%{
          name: "remote-status",
          config_overrides: %{"backplane_source_id" => source.id, "external_revision" => "r1"}
        })

      {:ok, view, _} = live(conn, ~p"/settings/skills")
      render_async(view)
      button = "button[phx-click='set_skill_enabled'][phx-value-id='#{skill.id}']"

      assert grid_has_element?(
               view,
               "skills-table",
               "#{button}[aria-label='Disable remote-status'] svg"
             )

      assert grid_has_element?(
               view,
               "skills-table",
               "#skill-status-#{skill.id}-tooltip[role='tooltip']",
               "Disable"
             )

      grid_click(view, "skills-table", "#{button}[aria-label='Disable remote-status']")
      render_async(view)
      assert grid_has_element?(view, "skills-table", "[data-label='Status'] .badge", "Disabled")
      assert %{enabled: false, config_overrides: config} = Skills.get(skill.id)
      assert config == skill.config_overrides
      assert [] = Skills.list_skills_for_agent_name(agent.name)

      grid_click(view, "skills-table", "#{button}[aria-label='Enable remote-status']")
      render_async(view)
      assert grid_has_element?(view, "skills-table", "[data-label='Status'] .badge", "Enabled")
      assert [%{id: id, enabled: true}] = Skills.list_skills_for_agent_name(agent.name)
      assert id == skill.id
    end

    test "bulk status changes affect only selected skill IDs", %{conn: conn} do
      {:ok, first} = Skills.create(%{name: "first-selected"})
      {:ok, second} = Skills.create(%{name: "second-selected"})
      {:ok, other} = Skills.create(%{name: "not-selected"})

      {:ok, view, _} = live(conn, ~p"/settings/skills")
      render_async(view)

      render_hook(view, "select_skills", %{"ids" => [first.id, second.id, "missing"]})

      view
      |> element("#skill-actions button[aria-label='Disable selected skills']")
      |> render_click()

      render_async(view)

      refute Skills.get(first.id).enabled
      refute Skills.get(second.id).enabled
      assert Skills.get(other.id).enabled

      render_hook(view, "select_skills", %{"ids" => [first.id, second.id, other.id]})

      view
      |> element("#skill-actions button[aria-label='Enable selected skills']")
      |> render_click()

      render_async(view)

      assert Enum.all?([first, second, other], &Skills.get(&1.id).enabled)

      render_hook(view, "select_skills", %{"ids" => []})

      refute has_element?(
               view,
               "#skill-actions button[phx-click='bulk_skill_status']:not([disabled])"
             )
    end

    test "renders all skills for client paging and applies bulk changes only to submitted IDs", %{
      conn: conn
    } do
      skills =
        for index <- 1..31 do
          {:ok, skill} = Skills.create(%{name: "batch-skill-#{index}"})
          skill
        end

      {:ok, view, _} = live(conn, ~p"/settings/skills")
      render_async(view)

      assert has_element?(
               view,
               "#skills-table[data-grid-page-size='30'][data-grid-selection-event='select_skills']"
             )

      assert grid_has_element?(view, "skills-table", "[data-grid-row]:nth-of-type(32)")

      {selected, [remaining]} = Enum.split(skills, 30)
      render_hook(view, "select_skills", %{"ids" => Enum.map(selected, & &1.id)})
      render_click(view, "bulk_skill_status", %{"enabled" => "false"})
      render_async(view)

      assert Enum.all?(selected, &(Skills.get(&1.id).enabled == false))
      assert Skills.get(remaining.id).enabled
    end

    test "heading displays Skills", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/skills")
      assert has_element?(view, "h1", "Skills")
    end

    test "skills are listed in order", %{conn: conn} do
      for name <- ["alpha-skill", "beta-skill", "gamma-skill"] do
        Synapsis.Skills.create(%{name: name, scope: "global"})
      end

      {:ok, view, _} = live(conn, ~p"/settings/skills")
      html = render_async(view)
      assert html =~ "alpha-skill"
      assert html =~ "beta-skill"
      assert html =~ "gamma-skill"
    end

    test "skill links to its show page", %{conn: conn} do
      {:ok, skill} = Synapsis.Skills.create(%{name: "link-test-skill", scope: "global"})

      {:ok, view, _} = live(conn, ~p"/settings/skills")
      html = render_async(view)
      assert html =~ "/settings/skills/#{skill.id}"
    end

    test "skill with global scope shows 'global' label", %{conn: conn} do
      Synapsis.Skills.create(%{name: "global-scoped", scope: "global"})

      {:ok, view, _} = live(conn, ~p"/settings/skills")
      html = render_async(view)
      assert html =~ "global-scoped"
      assert html =~ "global"
    end
  end

  defp create_source(attrs \\ %{}, surface \\ "skills") do
    {:ok, provider} =
      Synapsis.Providers.create(
        Map.merge(
          %{
            name: "skill-status-#{System.unique_integer([:positive])}",
            type: "openai",
            preset: "backplane",
            base_url: "https://backplane.example.test/v1"
          },
          attrs
        )
      )

    {:ok, source} = Synapsis.Backplane.select_provider(provider.id, surface)

    on_exit(fn ->
      Synapsis.Backplane.Connection.delete(source)
      Synapsis.Providers.delete(provider.id)
    end)

    {provider, source}
  end
end
