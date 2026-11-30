defmodule SynapsisWeb.AgentLive.AgentsTest do
  use SynapsisWeb.ConnCase

  import SynapsisWeb.ReactFormHelpers

  alias Synapsis.{AgentConfigs, Providers, Toolsets}

  def refresh_mcp, do: %{}

  def notify_legacy_refresh do
    send(
      Application.fetch_env!(:synapsis_web, :native_refresh_owner),
      :legacy_discovery_requested
    )

    %{}
  end

  defmodule SnapshotSource do
    use GenServer

    def start_link({id, owner, tools}) do
      GenServer.start_link(__MODULE__, {id, owner, tools},
        name: {:via, Registry, {Synapsis.MCP.Registry, {:config_id, id}}}
      )
    end

    def init(state), do: {:ok, state}

    def handle_call(:runtime_snapshot, _from, {id, owner, tools} = state) do
      send(owner, {:agent_display_snapshot, id})
      {:reply, {:ok, %{source_id: id, tools: tools}}, state}
    end

    def handle_call(request, _from, {_id, owner, _tools} = state) do
      send(owner, {:unexpected_agent_mcp_request, request})
      {:reply, {:error, :unexpected_request}, state}
    end
  end

  defp native_snapshot_source(name, raw_name) do
    {:ok, source} = Synapsis.MCPConfigs.create(%{name: name, command: "false"})
    on_exit(fn -> Synapsis.MCPConfigs.delete(source) end)
    tools = [%{raw_name: raw_name, description: "Native snapshot tool", permission_level: :read}]

    start_supervised!(
      Supervisor.child_spec({SnapshotSource, {source.id, self(), tools}}, id: source.id)
    )

    source
  end

  describe "effective selection source" do
    for version <- [0, 1] do
      @tag :native_catalog_provenance
      test "Agent v#{version} shows native Toolset links without loading their MCP tools",
           %{conn: conn} do
        Application.put_env(:synapsis_web, :native_refresh_owner, self())

        Application.put_env(
          :synapsis_core,
          :mcp_refresh,
          {__MODULE__, :notify_legacy_refresh, []}
        )

        on_exit(fn ->
          Application.delete_env(:synapsis_web, :native_refresh_owner)
          Application.delete_env(:synapsis_core, :mcp_refresh)
        end)

        raw_name = "linked::namespace::read"
        source = native_snapshot_source("effective-native-source", raw_name)
        ignored_source = Ecto.UUID.generate()

        direct = [
          "mcp::#{ignored_source}::ignored::raw",
          "send_message",
          "mcp::#{ignored_source}::ignored::raw"
        ]

        {:ok, linked} =
          Toolsets.create(%{
            name: "effective-native-v#{unquote(version)}",
            tool_contract_version: 1,
            tool_names: ["synapsis::file_read", "mcp::#{source.id}::#{raw_name}"]
          })

        {:ok, agent} =
          AgentConfigs.create(%{
            name: "effective-linked-v#{unquote(version)}",
            tool_contract_version: unquote(version),
            tools: direct,
            toolset_ids: [linked.id, linked.id],
            toolset_id: linked.id,
            config: %{
              "workspace_path" => "~/.synapsis/agents/effective-linked-v#{unquote(version)}",
              "skill_ids" => []
            }
          })

        {:ok, view, html} = live(conn, ~p"/agent/agents/#{agent.id}/config/tools")
        render_async(view)
        refute html =~ "Legacy selection"
        assert html =~ "Native contract v1"
        refute has_element?(view, "[data-toolset-id='#{linked.id}']", "incompatible")

        assert has_element?(view, "[data-toolset-id='#{linked.id}'] input[checked]")
        refute html =~ raw_name
        refute html =~ "ignored::raw"
        refute has_element?(view, "[data-testid='agent-mcp-selection']")
        refute_receive :legacy_discovery_requested
        refute_receive {:agent_display_snapshot, _}

        native_agent_event(
          view,
          "save_agent",
          &put_native_value(&1, "agent[assistant_name]", "Effective source retained")
        )

        saved = AgentConfigs.get(agent.id)
        assert saved.tools === direct
        assert saved.toolset_ids === agent.toolset_ids
        assert saved.toolset_id === agent.toolset_id
        assert saved.tool_contract_version === unquote(version)

        assert saved.config === agent.config
      end
    end

    @tag :native_catalog_provenance
    test "Agent v0 with a legacy Toolset labels the effective selection as requiring migration",
         %{conn: conn} do
      {:ok, linked} = Toolsets.create(%{name: "effective-legacy", tool_names: ["send_message"]})

      {:ok, agent} =
        AgentConfigs.create(%{
          name: "effective-legacy-agent",
          tool_contract_version: 0,
          toolset_ids: [linked.id]
        })

      {:ok, view, html} = live(conn, ~p"/agent/agents/#{agent.id}/config/tools")
      assert html =~ "Legacy selection"
      assert has_element?(view, "[data-toolset-id='#{linked.id}']", "migration required")

      assert has_element?(
               view,
               "[data-toolset-id='#{linked.id}'] input[value='#{linked.id}'][checked]"
             )
    end
  end

  describe "native contract editor" do
    test "individual built-in tools are hidden in Agent settings", %{conn: conn} do
      {:ok, agent} =
        AgentConfigs.create(%{
          name: "web-setup",
          tools: ["web::fetch", "synapsis::web_search"],
          tool_contract_version: 1
        })

      {:ok, view, _html} = live(conn, ~p"/agent/agents/#{agent.id}/config")
      open_config_tab(view, "tools")

      assert has_element?(view, "a[href='/settings/tools']", "Manage Toolsets")
      refute has_element?(view, "a[href='/settings/tools/built-in']")
      refute render(view) =~ "synapsis::web_search"
      refute has_element?(view, "#agent-web-allowed-hosts")
      assert AgentConfigs.get(agent.id).tools == ["web::fetch", "synapsis::web_search"]
    end

    test "new agents author v1 with explicit empty direct tools and retain user-facing defaults",
         %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/agent/agents/new/type/standard")
      assert html =~ "Native contract v1"

      native_agent_event(view, "change_agent_form", fn pairs ->
        pairs
        |> put_native_value("agent[name]", "native-empty")
        |> put_native_value("agent[tool_contract_version]", "0")
      end)

      render_hook(view, "switch_config_tab", %{"tab" => "tools"})
      render_async(view)

      native_agent_event(
        view,
        "save_agent",
        &put_native_value(&1, "agent[tool_contract_version]", "0")
      )

      saved = AgentConfigs.get_by_name("native-empty")
      assert saved.tool_contract_version === 1
      assert saved.tools === []
      assert saved.toolset_ids === []
      assert saved.toolset_id === nil
      assert saved.enabled === true
      refute Map.has_key?(saved, :read_only)
      assert saved.permission_mode == "yolo"
      assert saved.reasoning_effort == "medium"
      assert saved.max_tokens == 8192
      assert saved.config["mcp_selection"] == %{"default" => "all", "sources" => %{}}
    end

    for version <- [0, 1] do
      test "saved v#{version} keeps version and same-spelled send_message on forged ordinary save",
           %{conn: conn} do
        {:ok, agent} =
          AgentConfigs.create(%{
            name: "contract-save-v#{unquote(version)}",
            tool_contract_version: unquote(version),
            tools: ["send_message", "synapsis::swarm_message", "send_message", "file_read"],
            config: %{
              "mcp_selection" => %{"default" => "selected", "sources" => %{}},
              "workspace_path" => "~/.synapsis/agents/contract-save-v#{unquote(version)}",
              "skill_ids" => []
            }
          })

        {:ok, view, html} = live(conn, ~p"/agent/agents/#{agent.id}/config")

        if unquote(version) == 0 do
          assert html =~ "Legacy selection"
          assert html =~ "migration"
        else
          assert html =~ "Native contract v1"
        end

        native_agent_event(view, "change_agent_form", fn pairs ->
          pairs
          |> put_native_value("agent[assistant_name]", "Version preserved")
          |> put_native_value("agent[tool_contract_version]", to_string(1 - unquote(version)))
        end)

        open_config_tab(view, "tools")
        render_async(view)
        render_async(view)
        open_config_tab(view, "overview")

        native_agent_event(
          view,
          "save_agent",
          &put_native_value(&1, "agent[tool_contract_version]", to_string(1 - unquote(version)))
        )

        saved = AgentConfigs.get(agent.id)
        assert saved.tool_contract_version === unquote(version)
        assert saved.tools === agent.tools
        assert saved.toolset_ids === agent.toolset_ids
        assert saved.toolset_id === agent.toolset_id
        assert saved.config === agent.config
        assert saved.assistant_name == "Version preserved"
      end
    end

    @tag :native_catalog_provenance
    test "native agents keep saved incompatible legacy toolsets visible and label their versions",
         %{conn: conn} do
      {:ok, legacy} = Toolsets.create(%{name: "legacy-saved-link", tool_names: ["send_message"]})

      {:ok, native} =
        Toolsets.create(%{
          name: "native-saved-link",
          tool_contract_version: 1,
          tool_names: ["send_message"]
        })

      {:ok, agent} =
        AgentConfigs.create(%{
          name: "native-legacy-link",
          tool_contract_version: 1,
          tools: [],
          toolset_ids: [legacy.id, native.id, legacy.id],
          toolset_id: legacy.id,
          config: %{"mcp_selection" => %{"default" => "selected", "sources" => %{}}}
        })

      {:ok, view, _} = live(conn, ~p"/agent/agents/#{agent.id}/config/tools")
      assert has_element?(view, "[data-toolset-id='#{legacy.id}']", "Legacy contract v0")
      assert has_element?(view, "[data-toolset-id='#{legacy.id}']", "migration required")

      assert has_element?(
               view,
               "[data-toolset-id='#{legacy.id}'] input[value='#{legacy.id}'][checked]"
             )

      assert has_element?(view, "[data-toolset-id='#{native.id}']", "Native contract v1")

      native_agent_event(
        view,
        "save_agent",
        &put_native_value(&1, "agent[assistant_name]", "Link retained")
      )

      saved = AgentConfigs.get(agent.id)
      assert saved.tools === []
      assert saved.tool_contract_version === 1
      assert saved.toolset_ids === agent.toolset_ids
      assert saved.toolset_id === agent.toolset_id
    end

    test "tools saves preserve direct MCP names without creating source rules",
         %{conn: conn} do
      {:ok, source} =
        Synapsis.MCPConfigs.create(%{
          name: "native-direct-label",
          command: "false",
          enabled: false
        })

      on_exit(fn -> Synapsis.MCPConfigs.delete(source) end)
      orphan = Ecto.UUID.generate()

      names = [
        "mcp::#{source.id}::namespace::raw",
        "mcp::#{orphan}::gone::raw",
        "mcp::#{source.id}::namespace::raw"
      ]

      {:ok, agent} =
        AgentConfigs.create(%{
          name: "native-direct-source",
          tool_contract_version: 1,
          tools: names
        })

      {:ok, view, _} = live(conn, ~p"/agent/agents/#{agent.id}/config/tools")

      refute has_element?(view, "[data-mcp-source]")
      refute render(view) =~ "namespace::raw"

      native_agent_event(
        view,
        "save_agent",
        &put_native_value(&1, "agent[assistant_name]", "Direct retained")
      )

      saved = AgentConfigs.get(agent.id)
      assert saved.tools === names
      assert saved.tool_contract_version === 1

      assert saved.config == agent.config
    end

    test "new native agent labels legacy toolset choices before any link is saved", %{conn: conn} do
      {:ok, legacy} = Toolsets.create(%{name: "legacy-new-choice", tool_names: ["send_message"]})
      {:ok, view, _} = live(conn, ~p"/agent/agents/new/type/standard")
      assert has_element?(view, "[data-toolset-id='#{legacy.id}']", "Legacy contract v0")
      assert has_element?(view, "[data-toolset-id='#{legacy.id}']", "migration required")
      refute has_element?(view, "input[value='#{legacy.id}'][checked]")
    end
  end

  for version <- [0, 1] do
    @saved_version version
    test "native metadata saves preserve unavailable selections and raw v#{version} configuration",
         %{
           conn: conn
         } do
      {:ok, present} = Toolsets.create(%{name: "present-saved", tool_names: ["file_read"]})
      missing = Ecto.UUID.generate()
      selected_source = Ecto.UUID.generate()
      denied_source = Ecto.UUID.generate()
      all_source = Ecto.UUID.generate()

      policy = %{
        "default" => "all",
        "sources" => %{
          selected_source => %{"mode" => "selected", "tools" => ["z:raw", "a/raw", "z:raw"]},
          denied_source => %{"mode" => "none", "tools" => ["denied/raw"]},
          all_source => %{"mode" => "all", "tools" => ["remembered/raw"]}
        }
      }

      {:ok, agent} =
        AgentConfigs.create(%{
          name: "raw-saved-v#{@saved_version}",
          tool_contract_version: @saved_version,
          tools: ["unknown/native", "file_read", "unknown/native"],
          toolset_ids: [missing, present.id, missing],
          toolset_id: present.id,
          config: %{
            "unknown" => %{"keep" => ["raw", "raw"]},
            "mcp_selection" => policy,
            "workspace_path" => "~/.synapsis/agents/raw-saved-v#{@saved_version}",
            "skill_ids" => []
          }
        })

      {:ok, view, _} = live(conn, ~p"/agent/agents/#{agent.id}/config/tools")
      render_async(view)

      assert has_element?(
               view,
               "input[type='checkbox'][name='agent[toolset_ids][]'][value='#{missing}'][checked]"
             )

      assert has_element?(view, "[data-unavailable-toolset='#{missing}']", "unavailable")
      assert has_element?(view, "[data-unavailable-toolset='#{missing}']", missing)

      refute has_element?(view, "[data-mcp-source]")

      open_config_tab(view, "overview")
      overview_mount = agent_form_mount(view)

      native_agent_event(
        view,
        "change_agent_form",
        &put_native_value(&1, "agent[assistant_name]", "Draft label")
      )

      assert agent_form_mount(view) == overview_mount
      open_config_tab(view, "tools")
      assert agent_form_mount(view) != overview_mount
      render_async(view)
      render_async(view)
      native_agent_event(view, "save_agent")
      open_config_tab(view, "overview")
      assert has_element?(view, ~s(input[name="agent[assistant_name]"][value="Draft label"]))
      native_agent_event(view, "save_agent")

      saved = AgentConfigs.get(agent.id)
      assert saved.assistant_name == "Draft label"
      assert saved.tool_contract_version == @saved_version
      assert saved.tools == agent.tools
      assert saved.toolset_ids == agent.toolset_ids
      assert saved.toolset_id == agent.toolset_id

      assert saved.config == agent.config
    end
  end

  test "native metadata save preserves a singular-only unavailable toolset", %{conn: conn} do
    missing = Ecto.UUID.generate()
    {:ok, agent} = AgentConfigs.create(%{name: "singular-missing", toolset_id: missing})
    {:ok, view, _} = live(conn, ~p"/agent/agents/#{agent.id}/config")
    render_async(view)

    native_agent_event(
      view,
      "save_agent",
      &put_native_value(&1, "agent[assistant_name]", "Singular saved")
    )

    saved = AgentConfigs.get(agent.id)
    assert saved.assistant_name == "Singular saved"
    assert saved.toolset_ids == []
    assert saved.toolset_id == missing

    open_config_tab(view, "tools")

    native_agent_event(
      view,
      "save_agent",
      &Enum.reject(&1, fn pair -> pair == {"agent[toolset_ids][]", missing} end)
    )

    saved = AgentConfigs.get(agent.id)
    assert saved.toolset_ids == []
    assert saved.toolset_id == nil
  end

  test "an open agent editor refreshes model options while retaining its selected model", %{
    conn: conn
  } do
    {:ok, provider} =
      Providers.create(%{
        name: "live-agent-provider",
        type: "openai",
        config: %{"model_catalog_migrated" => true}
      })

    {:ok, first} = Synapsis.Models.create(%{provider_id: provider.id, model: "saved-model"})

    {:ok, agent} =
      AgentConfigs.create(%{name: "live-agent", provider: provider.name, model: first.model})

    {:ok, view, _} = live(conn, ~p"/agent/agents/#{agent.id}/config/model")
    {:ok, second} = Synapsis.Models.create(%{provider_id: provider.id, model: "new-model"})
    Phoenix.PubSub.broadcast(Synapsis.PubSub, "providers:catalog", {:provider_catalog_changed})
    assert_push_event(view, "agent:model-options", %{options: options})

    assert Enum.any?(options, fn provider ->
             Enum.any?(provider.children, &(&1.value == second.model))
           end)

    assert has_element?(view, "#agent-provider-model-picker[data-model='#{first.model}']")
    assert {:ok, _} = Providers.delete(provider.id)
    Phoenix.PubSub.broadcast(Synapsis.PubSub, "providers:catalog", {:provider_catalog_changed})
    assert_push_event(view, "agent:model-options", %{options: []})
  end

  setup do
    previous = Application.get_env(:synapsis_core, :mcp_refresh)
    Application.put_env(:synapsis_core, :mcp_refresh, {__MODULE__, :refresh_mcp, []})

    on_exit(fn ->
      if previous,
        do: Application.put_env(:synapsis_core, :mcp_refresh, previous),
        else: Application.delete_env(:synapsis_core, :mcp_refresh)
    end)

    Synapsis.DataCase.clear_config_store(:provider)
    Synapsis.DataCase.clear_config_store(:model)
    Synapsis.DataCase.clear_config_store(:agent)
    :ok
  end

  defp skill_source(name) do
    {:ok, source} =
      Synapsis.Backplane.Connection.create(%{
        name: name,
        endpoint: "http://127.0.0.1:1",
        sync_on_start: false,
        connection_options: %{"enabled_surfaces" => ["skills"]}
      })

    on_exit(fn -> Synapsis.Backplane.Connection.delete(source) end)
    source
  end

  test "new agents configure discovery sources and use shared skills", %{conn: conn} do
    source = skill_source("shared-source")
    {:ok, view, _} = live(conn, ~p"/agent/agents/new/type/standard")
    refute has_element?(view, "input[name='skill_ids[]']")
    assert has_element?(view, "a[href='/settings/skills']", "Manage Skills")

    react_form_submit(view, "agent-config-form", %{
      "agent" => %{"name" => "shared-skills-agent"},
      "backplane_skill_source_ids" => [source.id],
      "skill_ids" => ["obsolete"]
    })

    config = AgentConfigs.get_by_name("shared-skills-agent").config
    assert config["backplane_skill_source_ids"] == [source.id]
    refute Map.has_key?(config, "skill_ids")
  end

  test "new agents save a dynamic default-all MCP policy", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/agent/agents/new/type/standard")

    refute has_element?(view, "[name^='mcp_selection']")

    react_form_submit(view, "agent-config-form", %{"agent" => %{"name" => "default-all"}})

    assert AgentConfigs.get_by_name("default-all").config["mcp_selection"] == %{
             "default" => "all",
             "sources" => %{}
           }
  end

  describe "agent routes" do
    test "/agent redirects to /agent/agents", %{conn: conn} do
      conn = get(conn, ~p"/agent")
      assert redirected_to(conn, 302) == ~p"/agent/agents"
    end

    test "lists agents without a section menu", %{conn: conn} do
      {:ok, agent} = AgentConfigs.create(%{name: "planner", label: "Planner"})
      {:ok, second_agent} = AgentConfigs.create(%{name: "reviewer", label: "Reviewer"})

      {:ok, view, html} = live(conn, ~p"/agent/agents")

      assert html =~ "Agents"
      assert html =~ "Planner"
      assert html =~ "Reviewer"

      assert has_element?(view, "[data-testid='agent-layout'] h1", "Agents")
      refute has_element?(view, "[data-testid='agent-layout'] aside")
      refute has_element?(view, "#agent-mobile-nav")

      assert has_element?(view, "a[href='/agent/agents/new']", "New Agent")
      assert has_element?(view, ".card[data-agent-card='planner']", "Planner")
      assert has_element?(view, ".card[data-agent-card='reviewer']", "Reviewer")
      assert has_element?(view, "a[href='/agent/agents/planner/sessions']", "Sessions")
      assert has_element?(view, "a[href='/agent/agents/reviewer/sessions']", "Sessions")
      assert has_element?(view, "a[href='/agent/agents/#{agent.id}/config']", "Config")
      assert has_element?(view, "a[href='/agent/agents/#{second_agent.id}/config']", "Config")
      refute html =~ ">Edit<"
      refute html =~ ">Remove<"
    end

    test "New Agent asks for a type before showing any creation fields", %{conn: conn} do
      {:ok, index, _} = live(conn, ~p"/agent/agents")

      {:ok, picker, _} =
        index |> element("a", "New Agent") |> render_click() |> follow_redirect(conn)

      assert has_element?(picker, "h2", "Agent type")
      refute has_element?(picker, "[data-form-id='agent-config-form']")
      existing = AgentConfigs.list()

      for {kind, label} <- [
            {"standard", "Standard Agent"},
            {"voice", "Voice Agent"},
            {"host_voice", "Device Voice Agent"}
          ] do
        {:ok, picker, _} = live(conn, ~p"/agent/agents/new")

        {:ok, editor, _} =
          picker
          |> element("a[href='/agent/agents/new/type/#{kind}']", label)
          |> render_click()
          |> follow_redirect(conn)

        assert has_element?(editor, "[data-agent-editor='#{kind}'] h2", "New #{label}")
        refute has_element?(editor, "[name='agent[kind]']")
        assert AgentConfigs.list() == existing
      end
    end

    test "creates an agent", %{conn: conn} do
      insert_provider("openai", "openai")
      {:ok, toolset} = Toolsets.create(%{name: "readers", tool_names: ["file_read"]})

      {:ok, view, _html} = live(conn, ~p"/agent/agents/new/type/standard")

      react_form_submit(view, "agent-config-form", %{
        "agent" => %{
          "name" => "researcher",
          "assistant_name" => "Researcher",
          "assistant_profile" => "I research and verify facts.",
          "provider_model_state" => Formata.JSON.encode!(%{provider: "openai", model: "gpt-4.1"}),
          "system_prompt" => "Research carefully.",
          "toolset_ids" => [toolset.id],
          "permission_mode" => "restrict",
          "enabled" => "true"
        },
        "skill_ids" => []
      })

      agent = AgentConfigs.get_by_name("researcher")
      assert agent.assistant_name == "Researcher"
      assert agent.assistant_profile == "I research and verify facts."
      assert agent.toolset_id == toolset.id
      assert agent.toolset_ids == [toolset.id]
      assert agent.permission_mode == "restrict"
      assert_redirect(view, ~p"/agent/agents")
    end

    test "updates an agent", %{conn: conn} do
      insert_provider("openai", "openai")

      {:ok, agent} =
        AgentConfigs.create(%{
          name: "editor",
          label: "Editor",
          description: "Legacy description",
          provider: "openai",
          model: "gpt-4.1"
        })

      {:ok, view, _html} = live(conn, ~p"/agent/agents/#{agent.id}/config")
      assert has_element?(view, "label[for='agent-assistant-profile']", "Assistant profile")
      refute has_element?(view, "[name='agent[description]']")
      refute render(view) =~ "Legacy description"

      view
      |> react_form_submit("agent-config-form", %{
        "agent" => %{
          "assistant_name" => "Updated Editor",
          "assistant_profile" => "I review Elixir changes.\nI explain the tradeoffs.",
          "provider" => "openai",
          "model" => "gpt-4.1",
          "system_prompt" => "Edit carefully.",
          "workspace_path" => "~/.synapsis/agents/editor",
          "toolset_ids" => [""],
          "permission_mode" => "yolo",
          "enabled" => "true"
        },
        "skill_ids" => []
      })

      updated = AgentConfigs.get(agent.id)
      assert updated.assistant_name == "Updated Editor"
      assert updated.assistant_profile == "I review Elixir changes.\nI explain the tradeoffs."
      assert updated.description == agent.description
      assert updated.provider == agent.provider
      assert updated.model == agent.model
      assert updated.config == agent.config
      :ok = refute_redirected(view)
      assert has_element?(view, "[data-form-id='agent-config-form']")
      assert render(view) =~ "Updated Editor"

      assert :ok = Synapsis.Config.Store.reload(:agent)
      {:ok, reopened, _html} = live(conn, ~p"/agent/agents/#{agent.id}/config")
      assert has_element?(reopened, "#agent-assistant-profile", "I explain the tradeoffs.")
      react_form_submit(reopened, "agent-config-form", %{"agent" => %{"assistant_profile" => ""}})
      assert AgentConfigs.get(agent.id).assistant_profile == nil
    end

    test "stages and persists a portrait from the editor and can restore the default", %{
      conn: conn
    } do
      {:ok, agent} = AgentConfigs.create(%{name: "portrait-agent", label: "Legacy display"})
      path = ~p"/agent/agents/#{agent.id}/config"
      {:ok, view, html} = live(conn, path)

      assert html =~ agent.id
      assert has_element?(view, ~s(input[name="agent[assistant_name]"][value="Legacy display"]))

      assert has_element?(
               view,
               ~s(button[aria-controls="agent-portrait-dialog"] img[src^="/images/default-agent-portrait.webp"])
             )

      assert has_element?(view, "dialog#agent-portrait-dialog form#agent-portrait-form")
      refute has_element?(view, "dialog#agent-portrait-dialog[open]")
      refute has_element?(view, ~s(input[name="agent[id]"], input[name="agent[name]"]))
      refute has_element?(view, ~s([name="agent[label]"], [name="agent[icon]"]))

      invalid =
        file_input(view, "#agent-portrait-form", :portrait, [
          %{name: "not-an-image.png", content: "<svg></svg>", type: "image/png"}
        ])

      assert render_upload(invalid, "not-an-image.png") =~ "Choose a valid PNG"
      react_form_submit(view, "agent-config-form", %{"agent" => %{"assistant_name" => "Blocked"}})
      assert AgentConfigs.get(agent.id).assistant_name == nil

      png =
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGNgAAIAAAUAAYoz4wAAAAAASUVORK5CYII="

      upload =
        file_input(view, "#agent-portrait-form", :portrait, [
          %{name: "portrait.png", content: Base.decode64!(png), type: "image/png"}
        ])

      render_upload(upload, "portrait.png")
      uri = "data:image/png;base64,#{png}"
      assert has_element?(view, ~s(#agent-portrait-form img[src="#{uri}"]))
      assert AgentConfigs.get(agent.id).portrait == nil

      react_form_submit(view, "agent-config-form", %{
        "agent" => %{
          "assistant_name" => "Nova",
          "name" => "renamed",
          "id" => Ecto.UUID.generate()
        }
      })

      assert %{name: "portrait-agent", assistant_name: "Nova", portrait: ^uri} =
               AgentConfigs.get(agent.id)

      assert :ok = Synapsis.Config.Store.reload(:agent)
      {:ok, reloaded, _html} = live(conn, path)
      assert has_element?(reloaded, ~s(#agent-portrait-form img[src="#{uri}"]))
      assert has_element?(reloaded, ~s(button[data-edit-agent-portrait] img[src="#{uri}"]))
      assert has_element?(reloaded, ~s(input[name="agent[assistant_name]"][value="Nova"]))

      reloaded |> element("button[phx-click='use_default_portrait']") |> render_click()
      react_form_submit(reloaded, "agent-config-form", %{})
      assert AgentConfigs.get(agent.id).portrait == nil

      assert has_element?(
               reloaded,
               ~s(#agent-portrait-preview[src^="/images/default-agent-portrait.webp"])
             )
    end

    test "config routes render one form and save only the current tab", %{conn: conn} do
      {:ok, agent} =
        AgentConfigs.create(%{name: "scoped-agent", label: "Original", system_prompt: "Original"})

      path = "/agent/agents/#{agent.id}/config"
      {:ok, view, _html} = live(conn, path)

      view |> element("a[href='#{path}/prompt']") |> render_click()
      assert_patch(view, "#{path}/prompt")
      assert has_element?(view, "textarea[name='agent[system_prompt]']")
      refute has_element?(view, "select[name='model_options[context_window]']")
      refute has_element?(view, "input[name='skill_ids[]']")

      react_form_submit(view, "agent-config-form", %{
        "agent" => %{
          "system_prompt" => "Updated",
          "assistant_name" => "Wrong tab",
          "max_tokens" => 2048
        },
        "skill_ids" => [""]
      })

      {:ok, reopened, html} = live(conn, "#{path}/prompt")
      assert html =~ "Updated"
      assert has_element?(reopened, "a[href='#{path}/prompt'][aria-current='page']")
      saved = AgentConfigs.get(agent.id)
      assert saved.system_prompt == "Updated"
      assert saved.assistant_name == agent.assistant_name
      assert saved.max_tokens == agent.max_tokens
      refute Map.has_key?(saved.config, "skill_ids")
    end

    test "workspace and skill saves merge their settings from separately opened tabs", %{
      conn: conn
    } do
      {:ok, agent} = AgentConfigs.create(%{name: "separate-editors", config: %{"other" => true}})
      source = skill_source("separate-editors-source")
      {:ok, workspace, _} = live(conn, ~p"/agent/agents/#{agent.id}/config/workspace")
      {:ok, skills, _} = live(conn, ~p"/agent/agents/#{agent.id}/config/skills")

      react_form_submit(workspace, "agent-config-form", %{
        "agent" => %{"workspace_path" => "~/separate-editors"}
      })

      react_form_submit(skills, "agent-config-form", %{
        "backplane_skill_source_ids" => [source.id]
      })

      assert AgentConfigs.get(agent.id).config == %{
               "other" => true,
               "workspace_path" => "~/separate-editors",
               "backplane_skill_source_ids" => [source.id]
             }
    end

    test "preserves typed fields and grouped selections across config tabs", %{conn: conn} do
      {:ok, agent} = AgentConfigs.create(%{name: "draft-agent", label: "Draft Agent"})
      {:ok, toolset} = Toolsets.create(%{name: "draft-readers", tool_names: ["file_read"]})
      source = skill_source("draft-source")
      {:ok, view, _html} = live(conn, ~p"/agent/agents/#{agent.id}/config")

      react_form_change(view, "agent-config-form", %{
        "agent" => %{"assistant_name" => "Edited draft"}
      })

      open_config_tab(view, "tools")
      react_form_change(view, "agent-config-form", %{"agent" => %{"toolset_ids" => [toolset.id]}})
      open_config_tab(view, "skills")
      react_form_change(view, "agent-config-form", %{"backplane_skill_source_ids" => [source.id]})
      open_config_tab(view, "model")

      react_form_submit(view, "agent-config-form", %{
        "model_options" => %{"context_window" => 1024}
      })

      updated = AgentConfigs.get(agent.id)
      assert updated.assistant_name == agent.assistant_name
      assert updated.config["model_options"]["context_window"] == 1024
      assert updated.toolset_ids == []
      refute Map.has_key?(updated.config, "backplane_skill_source_ids")

      open_config_tab(view, "overview")
      react_form_submit(view, "agent-config-form", %{})
      open_config_tab(view, "tools")
      react_form_submit(view, "agent-config-form", %{})
      open_config_tab(view, "skills")
      react_form_submit(view, "agent-config-form", %{})

      updated = AgentConfigs.get(agent.id)
      assert updated.assistant_name == "Edited draft"
      assert updated.config["model_options"]["context_window"] == 1024
      assert updated.toolset_ids == [toolset.id]
      assert updated.config["backplane_skill_source_ids"] == [source.id]
    end

    test "discovery sources save and clear while legacy skill selections are ignored", %{
      conn: conn
    } do
      source = skill_source("agent-skill-discovery")

      {:ok, agent} =
        AgentConfigs.create(%{name: "source-policy-agent", config: %{"skill_ids" => ["old"]}})

      {:ok, view, _} = live(conn, ~p"/agent/agents/#{agent.id}/config/skills")
      refute has_element?(view, "input[name='skill_ids[]']")

      assert has_element?(
               view,
               "input[name='backplane_skill_source_ids[]'][value='#{source.id}']"
             )

      react_form_submit(view, "agent-config-form", %{
        "backplane_skill_source_ids" => ["", source.id],
        "skill_ids" => ["forged"]
      })

      config = AgentConfigs.get(agent.id).config
      assert config["backplane_skill_source_ids"] == [source.id]
      assert config["skill_ids"] == ["old"]

      react_form_submit(view, "agent-config-form", %{"backplane_skill_source_ids" => [""]})
      assert AgentConfigs.get(agent.id).config["backplane_skill_source_ids"] == []
    end

    test "availability changes preserve pending configuration drafts", %{conn: conn} do
      {:ok, agent} = AgentConfigs.create(%{name: "availability-draft", label: "Original"})
      {:ok, view, _html} = live(conn, ~p"/agent/agents/#{agent.id}/config")

      react_form_change(view, "agent-config-form", %{
        "agent" => %{"assistant_name" => "Pending label"}
      })

      open_config_tab(view, "model")

      react_form_change(view, "agent-config-form", %{
        "model_options" => %{"context_window" => 2048}
      })

      open_config_tab(view, "management")

      view
      |> element("button[phx-click='set_agent_enabled'][phx-value-enabled='false']")
      |> render_click()

      open_config_tab(view, "overview")
      react_form_submit(view, "agent-config-form", %{})
      open_config_tab(view, "model")
      react_form_submit(view, "agent-config-form", %{})

      updated = AgentConfigs.get(agent.id)
      refute updated.enabled
      assert updated.assistant_name == "Pending label"
      assert updated.config["model_options"]["context_window"] == 2048
    end

    test "Model saves ordered backup options and their individual settings", %{conn: conn} do
      provider = insert_provider("model-options", "openai")
      {:ok, first} = Synapsis.Models.create(%{provider_id: provider.id, model: "first"})
      {:ok, second} = Synapsis.Models.create(%{provider_id: provider.id, model: "second"})
      {:ok, agent} = AgentConfigs.create(%{name: "model-options-agent", max_tokens: 4096})
      path = ~p"/agent/agents/#{agent.id}/config/model"
      {:ok, view, _} = live(conn, path)
      context = "select[name='model_options[context_window]']"

      for {value, label} <- [
            {"128000", "128k"},
            {"256000", "256k"},
            {"384000", "384k"},
            {"500000", "500k"},
            {"768000", "768k"},
            {"1000000", "1M"}
          ] do
        assert has_element?(view, "#{context} option[value='#{value}']", label)
      end

      assert has_element?(view, "input[name='model_options[compact_ratio]'][value='0.9']")
      effort = "select[name='agent[reasoning_effort]']"
      assert has_element?(view, "#{effort} option[value='low']", "Light")
      assert has_element?(view, "#{effort} option[value='xhigh']", "XHigh")
      assert has_element?(view, "#{effort} option[value='max']", "Max")

      react_form_submit(view, "agent-config-form", %{
        "agent" => %{
          "provider" => provider.name,
          "model" => "gpt-4.1",
          "reasoning_effort" => "max"
        },
        "model_options" => %{
          "context_window" => "500000",
          "compact_ratio" => "0.45",
          "backups" => %{
            "0" => %{
              "model_id" => second.id,
              "name" => "Quick",
              "reasoning_effort" => "xhigh",
              "context_window" => "128000",
              "compact_ratio" => "0.95"
            },
            "1" => %{
              "model_id" => first.id,
              "name" => "Deep",
              "reasoning_effort" => "high",
              "context_window" => ""
            }
          }
        }
      })

      saved = AgentConfigs.get(agent.id)
      assert saved.reasoning_effort == "max"
      assert saved.max_tokens == 4096
      assert saved.config["model_options"]["context_window"] == 500_000
      assert saved.config["model_options"]["compact_ratio"] == 0.45

      assert [
               %{
                 "model_id" => second_id,
                 "name" => "Quick",
                 "reasoning_effort" => "xhigh",
                 "context_window" => 128_000,
                 "compact_ratio" => 0.95
               },
               %{
                 "model_id" => first_id,
                 "name" => "Deep",
                 "context_window" => nil,
                 "compact_ratio" => 0.9
               }
             ] =
               saved.config["model_options"]["backups"]

      assert {second_id, first_id} == {second.id, first.id}
      {:ok, reopened, _} = live(conn, path)

      assert has_element?(
               reopened,
               "input[name='model_options[backups][0][name]'][value='Quick']"
             )

      assert has_element?(
               reopened,
               "select[name='model_options[backups][0][context_window]'] option[value='128000'][selected]"
             )

      assert has_element?(
               reopened,
               "input[name='model_options[backups][0][compact_ratio]'][value='0.95']"
             )

      assert react_form_submit(reopened, "agent-config-form", %{
               "model_options" => %{"compact_ratio" => "0.96"}
             }) =~ "Compact ratio must be between 0.45 and 0.95"

      assert AgentConfigs.get(agent.id).config["model_options"] == saved.config["model_options"]
    end

    test "Save and Cancel stay inside the active card after remounts", %{conn: conn} do
      {:ok, agent} = AgentConfigs.create(%{name: "card-save", label: "Card Save"})
      {:ok, view, _html} = live(conn, ~p"/agent/agents/#{agent.id}/config")

      assert_save_target = fn ->
        [mount_id] =
          view
          |> element("[data-form-id='agent-config-form']")
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.query("[data-form-id]")
          |> LazyHTML.attribute("id")

        card = "form[id='#{mount_id}-controls'][data-dm-react-form].bg-surface-container"

        assert has_element?(view, "#{card} button[type='submit']", "Save")
        assert has_element?(view, "#{card} a[href='/agent/agents']", "Cancel")
        refute has_element?(view, "[data-agent-editor] button[form]")

        mount_id
      end

      initial_mount = assert_save_target.()

      open_config_tab(view, "model")

      model_mount = assert_save_target.()
      refute model_mount == initial_mount

      react_form_submit(view, "agent-config-form", %{
        "model_options" => %{"context_window" => 3072}
      })

      refute assert_save_target.() == model_mount
      assert AgentConfigs.get(agent.id).config["model_options"]["context_window"] == 3072
    end

    test "opens config page by agent name from sessions links", %{conn: conn} do
      {:ok, agent} = AgentConfigs.create(%{name: "main", label: "Main Agent"})

      {:ok, view, html} = live(conn, ~p"/agent/agents/main/config")

      assert html =~ "Main Agent"
      assert html =~ agent.id
      assert has_element?(view, "[data-form-id='agent-config-form']")
      assert has_element?(view, "nav[aria-label='Agent settings'] a[href$='/overview']")
      assert has_element?(view, "a[href='/agent/agents/main/sessions']", "Sessions")
      refute has_element?(view, "[name='agent_picker']")
      assert_unique_form_ids(html)
    end

    test "permission mode uses segments and changes only on save", %{conn: conn} do
      {:ok, agent} =
        AgentConfigs.create(%{
          name: "reviewer",
          label: "Reviewer",
          permission_mode: "restrict"
        })

      {:ok, view, _html} = live(conn, ~p"/agent/agents/#{agent.id}/config/tools")

      assert has_element?(view, ~s(#agent-permission-mode[aria-label="Permission mode"]))
      assert has_element?(view, "#agent-permission-mode-restrict[aria-pressed='true']")
      assert has_element?(view, "#agent-permission-mode-yolo[aria-pressed='false']")
      assert has_element?(view, "#agent-permission-mode-ask[aria-pressed='false']")
      refute has_element?(view, "select[name='agent[permission_mode]']")

      render_hook(view, "save_agent", %{
        "id" => "agent-config-form",
        "values" => %{
          "agent" => %{
            "assistant_name" => "Reviewer",
            "enabled" => "true"
          },
          "skill_ids" => []
        },
        "revision" => 1
      })

      assert AgentConfigs.get(agent.id).permission_mode == "restrict"
      :ok = refute_redirected(view)

      react_form_change(view, "agent-config-form", %{"agent" => %{"permission_mode" => "ask"}})
      assert AgentConfigs.get(agent.id).permission_mode == "restrict"

      react_form_submit(view, "agent-config-form", %{"agent" => %{"permission_mode" => "ask"}})
      assert AgentConfigs.get(agent.id).permission_mode == "ask"
      assert has_element?(view, "#agent-permission-mode-ask[aria-pressed='true']")
    end

    test "saves provider model from client-managed picker state when hidden values are stale",
         %{conn: conn} do
      insert_provider("openai", "openai")

      {:ok, agent} =
        AgentConfigs.create(%{
          name: "picker",
          label: "Picker"
        })

      {:ok, view, _html} = live(conn, ~p"/agent/agents/#{agent.id}/config")

      picker = %{
        "agent" => %{
          "assistant_name" => "Updated on Overview",
          "provider" => "",
          "model" => "",
          "provider_model_state" => Formata.JSON.encode!(%{provider: "openai", model: "gpt-4.1"})
        }
      }

      react_form_submit(view, "agent-config-form", picker)

      assert %{provider: nil, model: nil, assistant_name: "Updated on Overview"} =
               AgentConfigs.get(agent.id)

      open_config_tab(view, "model")
      picker = put_in(picker, ["agent", "assistant_name"], "Ignored on Model")
      react_form_submit(view, "agent-config-form", picker)

      updated = AgentConfigs.get(agent.id)
      assert updated.provider == "openai"
      assert updated.model == "gpt-4.1"
      assert updated.assistant_name == "Updated on Overview"
      :ok = refute_redirected(view)
    end

    test "adding and removing backup rows keeps edits in the model draft", %{conn: conn} do
      provider = insert_provider("backup-model", "openai")
      {:ok, backup} = Synapsis.Models.create(%{provider_id: provider.id, model: "backup"})
      {:ok, agent} = AgentConfigs.create(%{name: "backup-draft"})
      {:ok, view, _} = live(conn, ~p"/agent/agents/#{agent.id}/config/model")

      values = %{
        "agent" => %{"reasoning_effort" => "high"},
        "model_options" => %{"context_window" => "12345"}
      }

      assert add_backup_action(view, "add", values) =~ "Remove backup 1"

      [initial] =
        view
        |> element("[data-form-id='agent-config-form']")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-initial-values]")
        |> LazyHTML.attribute("data-initial-values")

      assert get_in(Formata.JSON.decode!(initial), ~w(model_options backups 0 compact_ratio)) ==
               0.9

      values =
        put_in(values, ["model_options", "backups"], %{
          "0" => %{"model_id" => backup.id, "name" => "Draft name", "reasoning_effort" => "low"}
        })

      assert add_backup_action(view, "add", values) =~ "Remove backup 2"

      assert has_element?(
               view,
               "input[name='model_options[backups][0][name]'][value='Draft name']"
             )

      refute Map.has_key?(AgentConfigs.get(agent.id).config, "model_options")

      add_backup_action(view, "remove-0", values)
      refute has_element?(view, "[data-backup-model-row]")

      assert has_element?(
               view,
               "select[name='model_options[context_window]'] option[value='12345'][selected]"
             )

      react_form_submit(view, "agent-config-form", %{})
      assert AgentConfigs.get(agent.id).config["model_options"]["backups"] == []
    end

    test "editing another agent field preserves an unavailable saved default", %{conn: conn} do
      provider =
        insert_provider("unavailable-default", "openai", %{
          config: %{"model_catalog_migrated" => true}
        })

      {:ok, model} =
        Synapsis.Models.create(%{
          provider_id: provider.id,
          model: "saved",
          context_window: 4096,
          enabled: false
        })

      {:ok, agent} =
        AgentConfigs.create(%{
          name: "preserved-default",
          provider: provider.name,
          model: model.model
        })

      {:ok, view, _} = live(conn, ~p"/agent/agents/#{agent.id}/config")

      react_form_change(view, "agent-config-form", %{
        "agent" => %{"assistant_name" => "Changed label"}
      })

      open_config_tab(view, "model")
      assert has_element?(view, "#agent-model-hidden[value='saved']")

      react_form_change(view, "agent-config-form", %{
        "model_options" => %{"context_window" => 2048}
      })

      open_config_tab(view, "overview")
      react_form_submit(view, "agent-config-form", %{})

      open_config_tab(view, "model")
      assert has_element?(view, "#agent-model-hidden[value='saved']")

      assert has_element?(
               view,
               "select[name='model_options[context_window]'] option[value='2048'][selected]"
             )

      react_form_submit(view, "agent-config-form", %{})

      updated = AgentConfigs.get(agent.id)
      assert updated.provider == provider.name
      assert updated.model == "saved"
      assert updated.config["model_options"]["context_window"] == 2048
      assert updated.assistant_name == "Changed label"
    end

    test "default model picker uses the configured catalog including manual IDs and excludes disabled choices",
         %{conn: conn} do
      provider =
        insert_provider("catalog-agent-provider", "openai", %{
          config: %{
            "model_catalog_migrated" => true,
            "available_models" => [%{"id" => "discovered-only"}]
          }
        })

      {:ok, _} =
        Synapsis.Models.create(%{
          provider_id: provider.id,
          model: "manual",
          name: "My manual model",
          context_window: 4096
        })

      {:ok, _} =
        Synapsis.Models.create(%{
          provider_id: provider.id,
          model: "disabled",
          context_window: 4096,
          enabled: false
        })

      {:ok, _view, html} = live(conn, ~p"/agent/agents/new/type/standard")
      assert html =~ "Default model"
      assert cascader_options(html) |> cascader_model_values(provider.name) == ["manual"]
    end

    test "config page lists provider available_models in model picker", %{conn: conn} do
      insert_provider("backplane", "openai", %{
        config: %{
          "available_models" => [
            %{"id" => "openai-codex/gpt-5.5", "name" => "openai-codex/gpt-5.5"},
            %{"id" => "fast", "name" => "fast"}
          ]
        }
      })

      {:ok, agent} =
        AgentConfigs.create(%{
          name: "backplane-agent",
          label: "Backplane Agent",
          provider: "backplane",
          model: "openai-codex/gpt-5.5"
        })

      {:ok, _view, html} = live(conn, ~p"/agent/agents/#{agent.id}/config/model")
      options = cascader_options(html)

      assert cascader_model_values(options, "backplane") == [
               "fast",
               "openai-codex/gpt-5.5"
             ]

      refute "gpt-4.1" in cascader_model_values(options, "backplane")
    end

    test "configures an agent from a rich vertical-tab workspace", %{conn: conn} do
      insert_provider("openai", "openai")

      {:ok, toolset} =
        Toolsets.create(%{
          name: "workspace",
          description: "Workspace tools",
          tool_names: ["file_read", "bash"]
        })

      {:ok, agent} =
        AgentConfigs.create(%{
          name: "builder",
          label: "Builder",
          description: "Builds changes",
          provider: "openai",
          model: "gpt-4.1",
          fallback_models: "openai/gpt-4o",
          reasoning_effort: "high",
          model_tier: "expert",
          permission_mode: "ask",
          max_tokens: 16_384,
          toolset_ids: [toolset.id],
          toolset_id: toolset.id
        })

      {:ok, view, html} = live(conn, ~p"/agent/agents/#{agent.id}/config")

      assert html =~ "Agent workspace"
      assert html =~ "Overview"
      refute html =~ "write-enabled"
      assert html =~ "Workspace"
      assert html =~ "Management"
      assert html =~ "Default model"
      assert html =~ "openai/gpt-4.1 (+1 backup)"

      assert has_element?(view, "nav[aria-label='Agent settings'] a[href$='/model']", "Model")
      refute has_element?(view, "#agent-provider-model-picker")
      refute has_element?(view, "#agent-backup-model-picker")

      assert has_element?(view, "nav[aria-label='Agent settings'] a[href$='/overview']")

      assert has_element?(
               view,
               "nav[aria-label='Agent settings'] a[href$='/workspace']"
             )

      refute has_element?(view, "nav[aria-label='Agent settings'] a[href$='/runtime']")
      assert has_element?(view, "nav[aria-label='Agent settings'] a[href$='/tools']")
      assert has_element?(view, "nav[aria-label='Agent settings'] a[href$='/skills']")
      assert has_element?(view, "nav[aria-label='Agent settings'] a[href$='/prompt']")

      assert has_element?(
               view,
               "nav[aria-label='Agent settings'] a[href$='/management']"
             )

      refute has_element?(view, "nav[aria-label='Agent settings'] a[href$='/delete']")
      open_config_tab(view, "model")
      assert cascader_value(render(view)) == ["openai", "gpt-4.1"]
      assert has_element?(view, "#agent-provider-model-picker[phx-hook='AgentModelPicker']")
      assert has_element?(view, "#agent-backup-models")
      assert has_element?(view, "input[name='agent[provider]']")
      assert has_element?(view, "input[name='agent[model]']")
      assert has_element?(view, "select[name='agent[reasoning_effort]']")
      assert has_element?(view, "select[name='model_options[context_window]']")
      open_config_tab(view, "workspace")
      assert has_element?(view, "input[name='agent[workspace_path]']")
      assert render(view) =~ "~/.synapsis/agents/builder"

      open_config_tab(view, "skills")
      assert has_element?(view, "a[href='/settings/skills']", "Manage Skills")
      refute has_element?(view, "input[name='skill_ids[]']")

      open_config_tab(view, "management")
      assert has_element?(view, "button[phx-click='start_wizard']", "Start Wizard")
      refute has_element?(view, "[data-form-id='agent-config-form']")

      open_config_tab(view, "tools")
      assert has_element?(view, "h3", "Tools")
      assert render(view) =~ "Workspace tools"
      assert has_element?(view, "#agent-permission-mode button[aria-pressed='true']")
      assert has_element?(view, "[data-testid='agent-toolset-list']")

      assert has_element?(
               view,
               "input[name='agent[toolset_ids][]'][value='#{toolset.id}'][checked]"
             )

      assert has_element?(
               view,
               "[data-form-id='agent-config-form'] button[type='submit']",
               "Save"
             )
    end

    test "config tools tab can add and remove multiple toolsets", %{conn: conn} do
      {:ok, reader_toolset} =
        Toolsets.create(%{
          name: "readers",
          description: "Read tools",
          tool_names: ["file_read"]
        })

      {:ok, mcp_toolset} =
        Toolsets.create(%{
          name: "docs-mcp",
          description: "Docs MCP tools",
          tool_names: ["mcp:docs:search"]
        })

      {:ok, agent} =
        AgentConfigs.create(%{
          name: "tool-user",
          label: "Tool User",
          toolset_ids: [reader_toolset.id],
          toolset_id: reader_toolset.id
        })

      {:ok, view, _html} = live(conn, ~p"/agent/agents/#{agent.id}/config")

      open_config_tab(view, "tools")

      assert has_element?(
               view,
               "input[name='agent[toolset_ids][]'][value='#{reader_toolset.id}'][checked]"
             )

      refute has_element?(
               view,
               "input[name='agent[toolset_ids][]'][value='#{mcp_toolset.id}'][checked]"
             )

      view
      |> react_form_submit("agent-config-form", %{
        "agent" => %{
          "assistant_name" => "Tool User",
          "toolset_ids" => [reader_toolset.id, mcp_toolset.id],
          "permission_mode" => "ask",
          "enabled" => "true"
        },
        "skill_ids" => []
      })

      updated = AgentConfigs.get(agent.id)
      assert updated.toolset_ids == [reader_toolset.id, mcp_toolset.id]
      assert updated.toolset_id == reader_toolset.id
      assert updated.permission_mode == "ask"
      refute render(view) =~ "mcp:docs:search"

      view
      |> react_form_submit("agent-config-form", %{
        "agent" => %{
          "assistant_name" => "Tool User",
          "toolset_ids" => [mcp_toolset.id],
          "permission_mode" => "ask",
          "enabled" => "true"
        },
        "skill_ids" => []
      })

      updated = AgentConfigs.get(agent.id)
      assert updated.toolset_ids == [mcp_toolset.id]
      assert updated.toolset_id == mcp_toolset.id

      refute has_element?(
               view,
               "input[name='agent[toolset_ids][]'][value='#{reader_toolset.id}'][checked]"
             )
    end

    test "provider model cascader lists enabled provider configs", %{conn: conn} do
      Providers.create(%{
        name: "custom-anthropic",
        type: "anthropic",
        base_url: "https://api.example.com/anthropic",
        enabled: true
      })

      Providers.create(%{
        name: "custom-openai",
        type: "openai",
        base_url: "https://api.example.com/openai",
        enabled: true
      })

      Providers.create(%{
        name: "disabled-openai",
        type: "openai",
        base_url: "https://api.example.com/disabled",
        enabled: false
      })

      {:ok, view, html} = live(conn, ~p"/agent/agents/new/type/standard")
      provider_values = cascader_options(html) |> Enum.map(& &1["value"])

      assert has_element?(view, "#agent-provider-model-picker[phx-hook='AgentModelPicker']")
      assert provider_values == ["custom-anthropic", "custom-openai"]
      refute "disabled-openai" in provider_values
    end

    test "provider model cascader prefers provider family models over transport type models",
         %{conn: conn} do
      Providers.create(%{
        name: "minimax-cn",
        type: "anthropic",
        base_url: "https://api.minimaxi.com/anthropic",
        api_key_encrypted: "sk-test",
        enabled: true
      })

      {:ok, _view, html} = live(conn, ~p"/agent/agents/new/type/standard")
      minimax_models = cascader_options(html) |> cascader_model_values("minimax-cn")

      assert "MiniMax-M2" in minimax_models
      refute "claude-sonnet-4-6" in minimax_models
    end

    test "provider model cascader only lists models supported by each provider", %{conn: conn} do
      {:ok, anthropic} =
        Providers.create(%{
          name: "anthropic",
          type: "anthropic",
          base_url: "https://api.anthropic.com",
          api_key_encrypted: "sk-ant-test",
          config: %{"model_catalog_migrated" => true},
          enabled: true
        })

      {:ok, openai} =
        Providers.create(%{
          name: "openai",
          type: "openai",
          base_url: "https://api.openai.com",
          api_key_encrypted: "sk-openai-test",
          config: %{"model_catalog_migrated" => true},
          enabled: true
        })

      for {provider, model, enabled} <- [
            {anthropic, "claude-sonnet-4-6", true},
            {openai, "gpt-4.1-mini", true},
            {openai, "gpt-4.1", false}
          ] do
        assert {:ok, _} =
                 Synapsis.Models.create(%{
                   provider_id: provider.id,
                   model: model,
                   context_window: 128_000,
                   enabled: enabled
                 })
      end

      {:ok, view, html} = live(conn, ~p"/agent/agents/new/type/standard")
      options = cascader_options(html)
      openai_models = cascader_model_values(options, "openai")
      anthropic_models = cascader_model_values(options, "anthropic")

      assert has_element?(view, "#agent-provider-model-picker[phx-hook='AgentModelPicker']")
      assert openai_models == ["gpt-4.1-mini"]
      assert "claude-sonnet-4-6" in anthropic_models
      refute "gpt-4.1" in openai_models
      refute "claude-sonnet-4-6" in openai_models
    end

    test "legacy backup models reopen as rows linked to the model catalog",
         %{conn: conn} do
      Providers.create(%{
        name: "openai",
        type: "openai",
        base_url: "https://api.openai.com",
        api_key_encrypted: "sk-openai-test",
        config: %{"enabled_models" => ["gpt-4.1", "gpt-4o", "o3"]},
        enabled: true
      })

      {:ok, agent} =
        AgentConfigs.create(%{
          name: "fallback_options",
          label: "Fallback Options",
          provider: "openai",
          model: "gpt-4.1",
          fallback_models: "openai/gpt-4o"
        })

      {:ok, view, html} = live(conn, ~p"/agent/agents/#{agent.id}/config/model")
      options = cascader_options(html)

      assert has_element?(view, "#agent-provider-model-picker[phx-hook='AgentModelPicker']")
      assert has_element?(view, "#agent-backup-models")
      {:ok, provider} = Providers.get_by_name("openai")
      {:ok, backup} = Synapsis.Models.get_by_identity(provider.id, "gpt-4o")
      assert has_element?(view, "[data-backup-model-row] option[value='#{backup.id}'][selected]")
      assert cascader_model_values(options, "openai") == ["gpt-4.1", "gpt-4o", "o3"]
    end

    test "provider model cascader uses saved provider model filters when registry has no match",
         %{conn: conn} do
      Providers.create(%{
        name: "custom-anthropic",
        type: "anthropic",
        base_url: "https://api.example.com/anthropic",
        api_key_encrypted: "sk-test",
        config: %{"enabled_models" => ["vendor-alpha", "vendor-beta"]},
        enabled: true
      })

      {:ok, _view, html} = live(conn, ~p"/agent/agents/new/type/standard")
      custom_models = cascader_options(html) |> cascader_model_values("custom-anthropic")

      assert custom_models == ["vendor-alpha", "vendor-beta"]
      refute "claude-sonnet-4-6" in custom_models
    end

    test "old runtime links return to Overview", %{conn: conn} do
      {:ok, agent} = AgentConfigs.create(%{name: "old-runtime-link"})

      assert {:error, {:live_redirect, %{to: path}}} =
               live(conn, ~p"/agent/agents/#{agent.id}/config/runtime")

      assert path == ~p"/agent/agents/#{agent.id}/config/overview"
    end

    test "wizard skips the removed runtime step", %{conn: conn} do
      {:ok, agent} = AgentConfigs.create(%{name: "wizard", label: "Wizard"})

      {:ok, view, _html} = live(conn, ~p"/agent/agents/#{agent.id}/config")

      open_config_tab(view, "management")

      view
      |> element("button[phx-click='start_wizard']")
      |> render_click()

      html = render(view)
      assert html =~ "Wizard step 1 of 6"
      assert html =~ "Next Step"

      view |> element("button[phx-click='wizard_next']") |> render_click()
      assert_patch(view, ~p"/agent/agents/#{agent.id}/config/model")
      assert render(view) =~ "Wizard step 2 of 6"
      assert has_element?(view, "#agent-provider-model-picker")

      view |> element("button[phx-click='wizard_next']") |> render_click()
      assert_patch(view, ~p"/agent/agents/#{agent.id}/config/workspace")

      view |> element("button[phx-click='wizard_next']") |> render_click()
      assert_patch(view, ~p"/agent/agents/#{agent.id}/config/tools")
    end

    test "management tab can disable and enable an agent", %{conn: conn} do
      {:ok, agent} = AgentConfigs.create(%{name: "toggleable", label: "Toggleable"})

      {:ok, view, _html} = live(conn, ~p"/agent/agents/#{agent.id}/config")

      open_config_tab(view, "management")

      view
      |> element("button[phx-click='set_agent_enabled'][phx-value-enabled='false']")
      |> render_click()

      refute AgentConfigs.get(agent.id).enabled

      view
      |> element("button[phx-click='set_agent_enabled'][phx-value-enabled='true']")
      |> render_click()

      assert AgentConfigs.get(agent.id).enabled
    end

    test "removes an agent only after exact long confirmation", %{conn: conn} do
      {:ok, agent} = AgentConfigs.create(%{name: "temporary", label: "Temporary"})

      {:ok, view, _html} = live(conn, ~p"/agent/agents/#{agent.id}/config")

      open_config_tab(view, "management")

      view
      |> react_form_submit("agent-delete-form", %{
        "confirmation" => "delete temporary"
      })

      assert AgentConfigs.get(agent.id)
      assert render(view) =~ "Type delete agent temporary to confirm"

      view
      |> react_form_submit("agent-delete-form", %{
        "confirmation" => "delete agent temporary"
      })

      refute AgentConfigs.get(agent.id)
      assert_redirect(view, ~p"/agent/agents")
    end

    test "default main agent has no delete controls in management", %{conn: conn} do
      {:ok, agent} = AgentConfigs.create(%{name: "main", label: "Main", is_default: true})

      {:ok, view, _html} = live(conn, ~p"/agent/agents/#{agent.id}/config")

      open_config_tab(view, "management")

      html = render(view)
      refute html =~ "Delete Agent"
      refute has_element?(view, "[data-form-id='agent-delete-form']")
      assert html =~ "Default agent cannot be deleted"
    end
  end

  defp insert_provider(name, type, attrs \\ %{}) do
    {:ok, provider} =
      %{
        name: name,
        type: type,
        base_url: "https://api.example.com",
        api_key_encrypted: "sk-test",
        enabled: true
      }
      |> Map.merge(attrs)
      |> Providers.create()

    provider
  end

  # Serialize successful native controls as FormData does in the browser. Only
  # React-managed markers obtain their mounted values from initial-values; never
  # merge that map over native controls or restore a missing native selection.
  defp native_agent_event(view, event, transform \\ &Function.identity/1) do
    html =
      view
      |> element("[data-form-id='agent-config-form']")
      |> render()
      |> LazyHTML.from_fragment()

    [id] = html |> LazyHTML.query("[data-form-id]") |> LazyHTML.attribute("id")

    values =
      html
      |> LazyHTML.query("input[name], textarea[name], select[name]")
      |> LazyHTML.to_tree()
      |> Enum.flat_map(fn {tag, attrs, children} ->
        attrs = Map.new(attrs)

        cond do
          Map.has_key?(attrs, "disabled") ->
            []

          attrs["type"] in ["checkbox", "radio"] and not Map.has_key?(attrs, "checked") ->
            []

          attrs["type"] in ["submit", "button", "reset", "file"] ->
            []

          tag == "textarea" ->
            [{attrs["name"], children |> LazyHTML.from_tree() |> LazyHTML.text()}]

          tag == "select" ->
            options =
              children |> LazyHTML.from_tree() |> LazyHTML.query("option") |> LazyHTML.to_tree()

            selected = Enum.filter(options, fn {_, a, _} -> List.keymember?(a, "selected", 0) end)
            selected = if selected == [], do: Enum.take(options, 1), else: selected

            Enum.map(selected, fn {_, a, c} ->
              {attrs["name"], Map.new(a)["value"] || c |> LazyHTML.from_tree() |> LazyHTML.text()}
            end)

          true ->
            [{attrs["name"], attrs["value"] || ""}]
        end
      end)
      |> Kernel.++(agent_managed_pairs(html))
      |> transform.()
      |> native_snapshot()

    render_hook(view, event, %{
      "id" => id,
      "values" => values,
      "revision" => System.unique_integer([:positive, :monotonic])
    })
  end

  defp put_native_value(pairs, name, value) do
    Enum.reject(pairs, fn {key, _} -> key == name end) ++ [{name, value}]
  end

  # The native hook initializes every rendered [] group, filters empty hidden
  # sentinels, and collects each checked value once before sending its snapshot.
  defp native_snapshot(pairs) do
    values = pairs |> URI.encode_query() |> Plug.Conn.Query.decode()

    pairs
    |> Enum.map(&elem(&1, 0))
    |> Enum.filter(&String.ends_with?(&1, "[]"))
    |> Enum.uniq()
    |> Enum.reduce(values, fn name, values ->
      selected = for {^name, value} <- pairs, value != "", do: value

      path =
        name
        |> String.trim_trailing("[]")
        |> String.replace("]", "")
        |> String.split("[")
        |> Enum.map(&Access.key(&1, %{}))

      put_in(values, path, Enum.uniq(selected))
    end)
  end

  defp open_config_tab(view, tab) do
    view |> element("nav[aria-label='Agent settings'] a[href$='/#{tab}']") |> render_click()
  end

  defp add_backup_action(view, action, values) do
    render_hook(view, "save_agent", %{
      "id" => agent_form_mount(view),
      "values" => values,
      "revision" => 1,
      "submitter" => %{"id" => "agent-backup-#{action}"}
    })
  end

  defp agent_form_mount(view) do
    view
    |> element("[data-form-id='agent-config-form']")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-form-id]")
    |> LazyHTML.attribute("id")
    |> hd()
  end

  defp agent_managed_pairs(html) do
    initial =
      html
      |> LazyHTML.query("[data-initial-values]")
      |> LazyHTML.attribute("data-initial-values")
      |> hd()
      |> Formata.JSON.decode!()

    html
    |> LazyHTML.query("[data-dm-react-field]")
    |> LazyHTML.attribute("data-dm-react-field")
    |> Enum.map(&Formata.JSON.decode!/1)
    |> Enum.reject(& &1["disabled"])
    |> Enum.map(fn field ->
      path = field["name"] |> String.replace("]", "") |> String.split("[")
      {field["name"], get_in(initial, path) || ""}
    end)
  end

  defp cascader_options(html) do
    ~r/<div[^>]*id="agent-provider-model-picker"[^>]*data-options="([^"]*)"/
    |> Regex.run(html)
    |> List.last()
    |> html_attribute_unescape()
    |> Formata.JSON.decode!()
  end

  defp cascader_value(html) do
    state =
      ~r/<input[^>]*id="agent-provider-model-state"[^>]*value="([^"]*)"/
      |> Regex.run(html)
      |> List.last()
      |> html_attribute_unescape()
      |> Formata.JSON.decode!()

    [state["provider"], state["model"]]
    |> Enum.reject(&(&1 in [nil, ""]))
  end

  defp html_attribute_unescape(value) do
    value
    |> String.replace("&quot;", "\"")
    |> String.replace("&#34;", "\"")
    |> String.replace("&amp;", "&")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
  end

  defp cascader_model_values(options, provider) do
    options
    |> Enum.find(%{"children" => []}, &(&1["value"] == provider))
    |> Map.get("children", [])
    |> Enum.map(& &1["value"])
  end
end
