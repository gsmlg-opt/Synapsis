defmodule Synapsis.Agent.Tools.MCPSourcesTest do
  use ExUnit.Case, async: false

  alias Synapsis.Agent.Tools.MCPSources
  alias Synapsis.MCP.Server
  alias Synapsis.MCPConfigs

  setup do
    Synapsis.DataCase.clear_config_store(:mcp)
    on_exit(fn -> Synapsis.DataCase.clear_config_store(:mcp) end)
    fixture = Gaoxy.Test.open()
    owner = self()
    state = start_supervised!({Agent, fn -> "original" end})

    Gaoxy.Test.stub(fixture, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Formata.JSON.decode!(body)

      result =
        case request["method"] do
          "initialize" ->
            %{
              "protocolVersion" => request["params"]["protocolVersion"],
              "capabilities" => %{"tools" => %{}},
              "serverInfo" => %{"name" => "sources", "version" => "1"}
            }

          "tools/list" ->
            %{
              "tools" =>
                for(
                  name <- ["shared", "agent-note::get_note"],
                  do: %{
                    "name" => name,
                    "description" => Agent.get(state, & &1),
                    "inputSchema" => fixture_schema(name, Agent.get(state, & &1))
                  }
                )
            }

          "tools/call" ->
            send(owner, :unexpected_tool_call)
            %{"content" => []}

          _ ->
            %{}
        end

      cond do
        Agent.get(state, & &1) == :offline ->
          Plug.Conn.resp(conn, 503, "offline")

        Map.has_key?(request, "id") ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.resp(
            200,
            Formata.JSON.encode!(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
          )

        true ->
          Plug.Conn.resp(conn, 202, "")
      end
    end)

    for method <- ["GET", "DELETE"],
        do: Gaoxy.Test.stub(fixture, method, "/mcp", &Plug.Conn.resp(&1, 200, ""))

    configs =
      for n <- 1..2 do
        {:ok, config} =
          MCPConfigs.create(%{
            name: "source-#{System.unique_integer([:positive])}-#{n}",
            transport: "streamable_http",
            url: String.trim_trailing(Gaoxy.Test.url(fixture), "/")
          })

        pid =
          start_supervised!(
            Supervisor.child_spec({Server, config}, id: config.id, restart: :temporary)
          )

        assert :ok = Server.await_ready(pid)
        on_exit(fn -> MCPConfigs.delete(config) end)
        {config, pid}
      end

    [{first, first_pid}, {second, second_pid}] = configs
    %{first: first, first_pid: first_pid, second: second, second_pid: second_pid, state: state}
  end

  test "shared host-memory authority uses the issued native descriptor revision" do
    names = Synapsis.Agent.Tools.HostMemory.names()
    assert {:ok, revisions} = MCPSources.revisions(%{mcp_sources: %{}}, names)
    assert revisions == Map.new(names, &{&1, Synapsis.Agent.Tools.HostMemory.revision()})
    assert Enum.all?(Map.values(revisions), &(&1 == 2))
  end

  test "explicit empty selection remains empty and never acquires configured sources" do
    assert {:ok, %{tools: [], mcp_sources: sources}} = MCPSources.capture(%{tools: []})
    assert sources == %{}

    assert {:ok, %{tools: ["synapsis::todo_read"], mcp_sources: %{}}} =
             MCPSources.capture(%{tools: ["synapsis::todo_read"], mcp_selection: policy(%{})})

    refute_received :unexpected_tool_call
  end

  test "unresolved saved toolsets fail before source discovery or selection", ctx do
    missing = for _ <- 1..129, do: Ecto.UUID.generate()

    agent = %{
      tools: [],
      tool_selection_error: {:toolsets_unavailable, missing},
      mcp_selection: %{"default" => "all", "sources" => %{}}
    }

    assert :ok = GenServer.stop(ctx.first_pid)
    assert :ok = GenServer.stop(ctx.second_pid)

    for operation <- [&MCPSources.capture/1, &MCPSources.refresh/1] do
      assert {:error,
              %Backplane.AgentRuntime.Error{
                class: :unsupported_capability,
                details: %{toolset_ids: ^missing}
              }} = operation.(agent)
    end

    refute_received :unexpected_tool_call
  end

  @tag :contract_version
  test "resolver contract errors reject capture and refresh before selected-source discovery",
       ctx do
    {:ok, saved} =
      Synapsis.AgentConfigs.create(%{
        name: "invalid-mcp-version-#{Ecto.UUID.generate()}",
        tools: ["send_message"],
        tool_contract_version: 0,
        config: %{"mcp_selection" => policy(%{ctx.first.id => %{"mode" => "all"}})}
      })

    on_exit(fn -> Synapsis.AgentConfigs.delete(saved) end)
    agent = Synapsis.Agent.Resolver.resolve(saved.name)
    assert Map.has_key?(agent, :tool_selection_error)

    for operation <- [&MCPSources.capture/1, &MCPSources.refresh/1] do
      assert {:error, %Backplane.AgentRuntime.Error{class: :validation}} = operation.(agent)
    end

    assert {:ok, %{generation: 1}} = Server.runtime_snapshot(ctx.first_pid)
    assert {:ok, %{generation: 1}} = Server.runtime_snapshot(ctx.second_pid)
    refute_received :unexpected_tool_call
  end

  test "legacy selections retain both same-name tools using persisted source UUIDs", ctx do
    names = [
      "synapsis::todo_read",
      "mcp:#{ctx.first.name}:shared",
      "mcp:#{ctx.second.name}:shared"
    ]

    assert {:ok, agent} = MCPSources.capture(%{tools: names})

    assert agent.tools ==
             ["synapsis::todo_read", flow(ctx.first, "shared"), flow(ctx.second, "shared")]
             |> Enum.sort()

    assert Map.keys(agent.mcp_sources) |> Enum.sort() == Enum.sort([ctx.first.id, ctx.second.id])
    assert {:ok, revisions} = MCPSources.revisions(agent, agent.tools)
    assert revisions == Map.new(agent.tools, &{&1, 1})
    assert {:ok, source} = Synapsis.MCP.runtime_snapshot(ctx.first.id)
    assert source == agent.mcp_sources[ctx.first.id]
    refute_received :unexpected_tool_call
  end

  test "saved source ids keep selecting a tool after its name changes", ctx do
    saved = native(ctx.first, "agent-note::get_note")
    assert {:ok, before} = MCPSources.capture(%{tools: [saved], tool_contract_version: 1})
    assert before.tools == [flow(ctx.first, "agent-note::get_note")]
    assert {:ok, renamed} = MCPConfigs.update(ctx.first, %{name: ctx.first.name <> "-renamed"})
    assert {:ok, after_rename} = MCPSources.capture(%{tools: [saved], tool_contract_version: 1})
    assert after_rename.tools == [flow(renamed, "agent-note::get_note")]
    assert before.mcp_sources == after_rename.mcp_sources
    refute Enum.any?(after_rename.tools, &String.contains?(&1, ctx.first.id))
  end

  test "all selected and none policy rules use raw names including namespace separators", ctx do
    selection = %{
      tools: ["obsolete mcp name"],
      mcp_selection:
        policy(
          %{
            ctx.first.id => %{"mode" => "none"},
            ctx.second.id => %{"mode" => "selected", "tools" => ["agent-note::get_note"]}
          },
          "all"
        )
    }

    assert {:ok, agent} = MCPSources.capture(selection)

    assert agent.tools ==
             [flow(ctx.second, "agent-note::get_note"), "obsolete mcp name"] |> Enum.sort()

    assert Map.keys(agent.mcp_sources) == [ctx.second.id]

    assert {:ok, all} =
             MCPSources.capture(%{
               tools: [],
               mcp_selection: policy(%{ctx.first.id => %{"mode" => "all"}})
             })

    assert Enum.sort(all.tools) ==
             Enum.sort([flow(ctx.first, "shared"), flow(ctx.first, "agent-note::get_note")])
  end

  test "missing selected sources and tools fail visibly without mutating saved selection", ctx do
    original = %{tools: [native(ctx.first, "missing")]}

    assert {:error, %{details: %{source_id: id, tools: ["missing"]}}} =
             MCPSources.capture(original)

    assert id == ctx.first.id
    assert original.tools == [native(ctx.first, "missing")]
    assert {:ok, _} = MCPConfigs.update(ctx.first, %{enabled: false})

    assert {:error, %{details: %{source_id: id}}} =
             MCPSources.capture(%{tools: [native(ctx.first, "shared")]})

    assert id == ctx.first.id
    foreign = Ecto.UUID.generate()

    assert {:error, _} =
             MCPSources.capture(%{
               tools: [],
               mcp_selection: policy(%{foreign => %{"mode" => "all"}})
             })

    assert {:error, _} = MCPSources.capture(%{tools: ["mcp:gone:shared"]})
    refute_received :unexpected_tool_call
  end

  test "current source generations become exact authority revisions", ctx do
    agent = %{tools: [native(ctx.first, "shared")]}
    assert {:ok, old} = MCPSources.capture(agent)
    Agent.update(ctx.state, fn _ -> "refreshed" end)
    assert :ok = Server.refresh(ctx.first_pid)
    assert {:ok, fresh} = MCPSources.capture(agent)
    assert {:ok, revisions} = MCPSources.revisions(fresh, fresh.tools)
    assert revisions[flow(ctx.first, "shared")] == 2
    assert old.mcp_sources[ctx.first.id].generation == 1
    assert {:error, _} = MCPSources.revisions(%{fresh | mcp_sources: %{}}, fresh.tools)
  end

  test "refresh captures only selected sources and retains explicit empty selection", ctx do
    assert {:ok, agent} = MCPSources.refresh(%{tools: [native(ctx.first, "shared")]})
    assert agent.mcp_sources[ctx.first.id].generation == 2
    assert {:ok, %{generation: 1}} = Server.runtime_snapshot(ctx.second_pid)
    assert {:ok, %{tools: [], mcp_sources: %{}}} = MCPSources.refresh(%{tools: []})
    assert {:ok, %{generation: 2}} = Server.runtime_snapshot(ctx.first_pid)
    refute_received :unexpected_tool_call
  end

  test "default all uses published plugin tools and skips an unavailable catalog on later captures",
       ctx do
    plugin = plugin_source(ctx.first.url)
    agent = %{tools: ["synapsis::todo_read"], mcp_selection: policy(%{}, "all")}

    assert {:ok, initial} = MCPSources.refresh(agent)
    refute Map.has_key?(initial.mcp_sources, plugin.id)
    assert Registry.lookup(Synapsis.MCP.Registry, {:config_id, plugin.id}) == []

    pid =
      start_supervised!(
        Supervisor.child_spec({Server, plugin}, id: plugin.id, restart: :temporary)
      )

    assert :ok = Server.await_ready(pid)
    assert {:ok, ready} = MCPSources.refresh(initial)
    assert flow(plugin, "shared") in ready.tools
    assert ready.mcp_sources[plugin.id].generation == 1

    # An asynchronous discovery failure invalidates the published snapshot.
    # The previously projected name must not become a required saved tool.
    Agent.update(ctx.state, fn _ -> :offline end)
    assert {:error, _} = Server.refresh(pid)
    assert {:ok, captured} = MCPSources.capture(ready)
    refute Map.has_key?(captured.mcp_sources, plugin.id)
    refute flow(plugin, "shared") in captured.tools
    assert flow(ctx.first, "shared") in captured.tools

    # Ordinary sources are still mandatory under the same all policy.
    assert {:error, %{details: %{source_id: id}}} = MCPSources.refresh(ready)
    assert id in [ctx.first.id, ctx.second.id]
  end

  test "a mixed plugin quarantines only implicitly selected unsupported tool schemas", ctx do
    Agent.update(ctx.state, fn _ -> "draft-07 tool" end)
    plugin = plugin_source(ctx.first.url)

    pid =
      start_supervised!(
        Supervisor.child_spec({Server, plugin}, id: plugin.id, restart: :temporary)
      )

    assert :ok = Server.await_ready(pid)
    assert {:ok, published} = Server.runtime_snapshot(pid)
    assert length(published.tools) == 2
    supported = flow(plugin, "shared")
    unsupported = flow(plugin, "agent-note::get_note")

    rules = %{ctx.first.id => %{"mode" => "none"}, ctx.second.id => %{"mode" => "none"}}
    agent = %{tools: [], mcp_selection: policy(rules, "all")}

    for names <- [[], [native(plugin, "shared")]] do
      assert {:ok, captured} = MCPSources.capture(%{agent | tools: names})
      assert captured.tools == [supported]
      assert captured.mcp_sources[plugin.id] === published

      assert {:ok, %{accepted: [^supported], authority: %{grants: [^supported]}}} =
               admit_plugin(captured, plugin.id)

      assert {:ok, recaptured} = MCPSources.capture(captured)
      assert recaptured.tools == [supported]
      assert recaptured.mcp_sources == captured.mcp_sources
    end

    assert {:error, %{class: :unsupported_capability}} =
             MCPSources.capture(%{agent | tools: [unsupported]})

    explicit = policy(Map.put(rules, plugin.id, %{"mode" => "all"}), "all")
    assert {:ok, strict} = MCPSources.capture(%{agent | mcp_selection: explicit})
    assert unsupported in strict.tools
    assert {:error, %{class: :unsupported_capability}} = admit_plugin(strict, plugin.id)

    Agent.update(ctx.state, fn _ -> "malformed schema" end)
    assert :ok = Server.refresh(pid)
    assert {:error, %{class: :validation}} = MCPSources.capture(agent)
  end

  test "explicit plugin tools, sources and resources fail closed while none overrides saved tools",
       ctx do
    plugin = plugin_source(ctx.first.url, %{"plugin_credential_id" => Ecto.UUID.generate()})
    source_id = plugin.id
    dynamic = %{tools: [], mcp_selection: policy(%{}, "all")}
    explicit = policy(%{source_id => %{"mode" => "all"}}, "all")

    for operation <- [&MCPSources.refresh/1, &MCPSources.capture/1] do
      for named <- [
            native(plugin, "agent-note::get_note"),
            flow(plugin, "agent-note::get_note"),
            "mcp:#{plugin.name}:agent-note::get_note"
          ] do
        assert {:error, %{details: %{source_id: ^source_id}}} =
                 operation.(%{dynamic | tools: [named]})
      end

      assert {:error, %{details: %{source_id: ^source_id}}} =
               operation.(%{dynamic | mcp_selection: explicit})

      assert {:error, %{details: %{source_id: ^source_id}}} =
               operation.(Map.put(dynamic, :mcp_resource_source_ids, [source_id]))

      assert {:ok, skipped} =
               operation.(%{
                 tools: [native(plugin, "shared")],
                 mcp_selection: policy(%{source_id => %{"mode" => "none"}}, "all")
               })

      refute Map.has_key?(skipped.mcp_sources, source_id)
    end

    assert {:error, %{details: %{source_id: id, tools: ["missing"]}}} =
             MCPSources.capture(%{dynamic | tools: [native(ctx.first, "missing")]})

    assert id == ctx.first.id
  end

  test "malformed and ambiguous policies fail instead of becoming an empty selection", ctx do
    for invalid <- [
          nil,
          %{},
          policy(%{ctx.first.id => %{"mode" => "selected"}}),
          policy(%{ctx.first.id => %{"mode" => "selected", "tools" => ["shared", "shared"]}}),
          policy(%{"not-a-uuid" => %{"mode" => "all"}}),
          policy(%{ctx.first.id => %{"mode" => "anything"}})
        ] do
      assert {:error, _} = MCPSources.capture(%{tools: [], mcp_selection: invalid})
    end

    for tools <- [
          nil,
          ["mcp::not-a-uuid::shared"],
          [native(ctx.first, "shared"), native(ctx.first, "shared")]
        ] do
      assert {:error, _} = MCPSources.capture(%{tools: tools})
    end
  end

  test "production Profiles retains MCP revisions and unselected restrictions with exact write policy",
       ctx do
    alias Synapsis.Agent.Tools.{MCP, Policy, Profiles}
    alias Synapsis.Session.Store
    assert :ok = Server.refresh(ctx.first_pid)
    saved = native(ctx.first, "shared")
    other = native(ctx.first, "agent-note::get_note")
    name = flow(ctx.first, "shared")
    assert {:ok, agent} = MCPSources.capture(%{tools: [saved], tool_contract_version: 1})
    assert agent.tools == [name]
    session = Ecto.UUID.generate()
    on_exit(fn -> Store.delete_session(session) end)

    raw = %Synapsis.SessionPermission{
      session_id: session,
      tool_contract_version: 1,
      allow_write: :allow,
      tool_overrides: %{other => :deny}
    }

    assert :ok = Store.put_value(session, "permission", raw)

    identity = %{
      caller: "mcp-profile",
      session_id: session,
      run_id: "opaque / run",
      incarnation: 1,
      catalog_revision: 1
    }

    context = %{agent: agent, session: %{id: session, config: %{"subagents" => false}}}
    assert {:ok, revisions} = MCPSources.revisions(agent, agent.tools)

    ceiling = %{
      caller: identity.caller,
      run_id: identity.run_id,
      grants: agent.tools,
      tool_revisions: revisions
    }

    assert {:ok, %{bundle: bundle, snapshot: snapshot}} =
             Profiles.build(context, identity, [], ceiling)

    assert Map.keys(bundle.registry.tools) == [name]
    descriptor = bundle.registry.tools[name]
    assert descriptor.backend == MCP
    assert descriptor.tool_revision == 2

    assert descriptor.schema == %{
             "type" => "object",
             "properties" => %{},
             "additionalProperties" => false
           }

    assert snapshot.permission_levels[name] == :write
    assert Map.has_key?(snapshot.known_bindings, flow(ctx.first, "agent-note::get_note"))

    invocation =
      Map.merge(Map.take(identity, [:run_id, :incarnation, :catalog_revision]), %{
        tool_name: name,
        tool_revision: 2,
        arguments: %{}
      })

    assert {:ok, sidecars} = Profiles.prepare_context(invocation, snapshot)
    assert :allow = Policy.prepare_tool(invocation, Map.put(sidecars, :input_kind, :function))
    assert :ok = Store.put_value(session, "permission", %{raw | allow_write: :deny})
    assert {:ok, %{snapshot: denied}} = Profiles.build(context, identity, [], ceiling)
    assert {:ok, sidecars} = Profiles.prepare_context(invocation, denied)

    assert {:deny, :policy_denied} =
             Policy.prepare_tool(invocation, Map.put(sidecars, :input_kind, :function))
  end

  defp fixture_schema(name, mode) do
    schema = %{"type" => "object", "properties" => %{}, "additionalProperties" => false}

    case {name, mode} do
      {"agent-note::get_note", "draft-07 tool"} ->
        Map.put(schema, "$schema", "http://json-schema.org/draft-07/schema#")

      {"agent-note::get_note", "malformed schema"} ->
        Map.put(schema, "required", 1)

      _ ->
        schema
    end
  end

  defp admit_plugin(agent, id) do
    alias Synapsis.Agent.Tools.{Catalog, MCP}

    run_id = "mixed-schema-test"
    scope = %{run_id: run_id, incarnation: 1, catalog_revision: 1, source: agent.mcp_sources[id]}
    {:ok, descriptors} = MCP.descriptors(scope)
    {:ok, revisions} = MCPSources.revisions(agent, agent.tools)
    authority = %{caller: "test", run_id: run_id, grants: agent.tools, tool_revisions: revisions}
    Catalog.compose([], descriptors, authority, agent.tools)
  end

  defp plugin_source(url, config \\ %{}) do
    plugin_id = Ecto.UUID.generate()
    id = Ecto.UUID.generate()

    {:ok, _} =
      Synapsis.Config.Store.put(:plugin, %{
        "id" => plugin_id,
        "kind" => "marketplace_installation",
        "name" => "plugin-#{plugin_id}",
        "enabled" => true,
        "mcp" => [
          %{
            "id" => id,
            "name" => "component-#{id}",
            "enabled" => true,
            "transport" => "streamable_http",
            "url" => url,
            "config" => Map.put(config, "plugin_release_id", plugin_id)
          }
        ]
      })

    on_exit(fn -> Synapsis.Config.Store.delete(:plugin, plugin_id) end)
    MCPConfigs.get(id)
  end

  defp policy(sources, default \\ "selected"), do: %{"default" => default, "sources" => sources}
  defp native(config, raw), do: "mcp::#{config.id}::#{raw}"
  defp flow(config, raw), do: "mcp::#{config.name}::#{raw}"
end
