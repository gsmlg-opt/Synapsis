defmodule Synapsis.Session.WorkerSubagentsTest do
  use ExUnit.Case, async: false

  alias Synapsis.Agent.TestSupport.{
    AbortableHTTP,
    DeterministicProvider,
    SessionHarness
  }

  alias Synapsis.Session.Worker

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} = ctx do
    opts = [
      tmp_dir: tmp_dir,
      text: "runtime answer",
      session_config: %{},
      install_provider?: false
    ]

    harness = SessionHarness.setup_session!(opts)

    if ctx[:omitted_session_config] do
      assert {:ok, _} =
               Synapsis.AgentConfigs.update(harness.agent_config, %{
                 tools: ~w(spawn_agent wait_agent)
               })

      :ok = Synapsis.Session.DynamicSupervisor.stop_session(harness.session.id)
      {:ok, meta} = Synapsis.Session.Store.get_meta(harness.session.id)
      :ok = Synapsis.Session.Store.put_meta(harness.session.id, Map.delete(meta, :config))
    end

    unless ctx[:custom_provider] do
      Gaoxy.Test.stub(harness.provider.fixture, "POST", "/v1/responses", fn conn ->
        DeterministicProvider.send_sse(conn, [
          DeterministicProvider.text_chunk("runtime answer"),
          DeterministicProvider.finish_chunk("stop")
        ])
      end)
    end

    on_exit(fn -> SessionHarness.cleanup!(harness) end)
    SessionHarness.subscribe!(harness.session.id)
    SessionHarness.ensure_running!(harness.session.id)
    %{harness: harness, id: harness.session.id}
  end

  test "subagent setting persists and is restored by the Worker", %{id: id} do
    assert {:ok, %{config: %{"subagents" => true}}} = Worker.set_subagents(id, true)

    assert %{session: %{config: %{"subagents" => true}}, subagents: %{agents: []}} =
             Worker.snapshot(id)

    assert {:ok, %{config: %{"subagents" => false}}} = Worker.set_subagents(id, false)
    assert {:error, :invalid_setting} = Worker.set_subagents(id, "true")
  end

  test "default session runs one real Conversation and persists each message once", %{id: id} do
    assert %{session: %{config: config}} = Worker.snapshot(id)
    refute Map.has_key?(config, "subagents")
    assert :ok = Synapsis.Sessions.send_message(id, "hello runtime")
    assert_receive {:run_event, %{type: "session.completed"}}, 10_000
    assert :ok = SessionHarness.await_waiting!(id)

    assert [
             %{role: "user", parts: [%Synapsis.Part.Text{content: "hello runtime"}]},
             %{role: "assistant", parts: [%Synapsis.Part.Text{content: "runtime answer"}]}
           ] = Synapsis.Sessions.get_messages(id)

    assert :ok = Synapsis.Sessions.send_message(id, "again")
    assert_receive {:run_event, %{type: "session.completed"}}, 10_000
    assert [_, _, %{role: "user"}, %{role: "assistant"}] = Synapsis.Sessions.get_messages(id)
    assert {:error, :not_found} = Worker.resolve_runtime(id, "stale-interaction", true)
    assert {:error, :retry_unavailable_with_subagents} = Worker.retry(id)
    assert {:error, :regenerate_unavailable_with_subagents} = Worker.regenerate(id, "any-message")
    assert {:error, :checkpoint_unavailable_with_subagents} = Worker.push_checkpoint(id)
    assert {:error, :checkpoint_unavailable_with_subagents} = Worker.rollback_checkpoint(id)
  end

  @tag omitted_session_config: true
  @tag custom_provider: true
  test "omitted session config drives real HTTP root, child and canonical tool history", %{
    id: id,
    harness: harness
  } do
    owner = self()

    assert {:ok, _} =
             Synapsis.AgentConfigs.update(harness.agent_config, %{
               assistant_name: "Nova Text",
               assistant_profile: "I coordinate research across agents."
             })

    {_state, worker_data} = :sys.get_state(worker_pid(id))
    assert worker_data.project_path == Path.expand(harness.tmp_dir)

    files = [
      {"AGENTS.md", "Follow the text fixture operating rules"},
      {"SOUL.md", "Use the text fixture voice"},
      {"USER.md", "The text fixture user prefers short notes"},
      {"MEMORY.md", "Retain the text fixture decision"}
    ]

    for {name, marker} <- files,
        do: File.write!(Path.join(worker_data.project_path, name), marker)

    base_prompt =
      Synapsis.Agent.ContextBuilder.load_base_prompt(
        :coding,
        Synapsis.Agent.Resolver.resolve(harness.agent_name)
      )

    install_provider(harness, fn conn, request ->
      messages = request["input"]
      child? = Enum.any?(messages, &(user_text(&1) == "child marker"))
      send(owner, {:http_request, child?, request})

      cond do
        child? ->
          answer(conn, "child evidence")

        not tool_result?(messages, "spawn-child") ->
          call(conn, "spawn_agent", "spawn-child", %{
            "task_name" => "researcher",
            "message" => "child marker",
            "fork_turns" => "none"
          })

        not tool_result?(messages, "wait-child") ->
          call(conn, "wait_agent", "wait-child", %{"timeout_ms" => 10_000})

        true ->
          answer(conn, "parent combined evidence")
      end
    end)

    assert %{session: %{config: nil}} = Worker.snapshot(id)
    assert {:error, :retry_unavailable_with_subagents} = Worker.retry(id)
    assert {:error, :regenerate_unavailable_with_subagents} = Worker.regenerate(id, "any-message")
    assert {:error, :checkpoint_unavailable_with_subagents} = Worker.push_checkpoint(id)
    assert {:error, :checkpoint_unavailable_with_subagents} = Worker.rollback_checkpoint(id)
    assert :ok = Worker.send_message(id, "coordinate child")
    assert_receive {:http_request, false, first}, 10_000
    assert [user] = first["input"]
    assert user_text(user) == "coordinate child"
    root_prompt = first["instructions"]

    for {_name, marker} <- files do
      assert length(:binary.matches(root_prompt, marker)) == 1
    end

    assert root_prompt =~ ~s(Your configured name is "Nova Text".)
    assert root_prompt =~ "I coordinate research across agents."
    assert_receive {:http_request, true, %{"instructions" => child_prompt}}, 10_000

    for {name, marker} <- files do
      if name in ["AGENTS.md", "SOUL.md"] do
        assert length(:binary.matches(child_prompt, marker)) == 1
      else
        refute child_prompt =~ marker
      end
    end

    refute child_prompt =~ "<workspace_memory>"
    assert child_prompt =~ base_prompt
    assert_receive {:run_event, %{type: "session.completed"}}, 15_000

    assert %{subagents: %{agents: [%{name: "/root/researcher", status: :completed}]}} =
             Worker.snapshot(id)

    messages = Synapsis.Sessions.get_messages(id)
    parts = Enum.flat_map(messages, & &1.parts)
    assert Enum.count(parts, &match?(%Synapsis.Part.ToolUse{tool: "spawn_agent"}, &1)) == 1
    assert Enum.count(parts, &match?(%Synapsis.Part.ToolUse{tool: "wait_agent"}, &1)) == 1
    assert Enum.any?(parts, &match?(%Synapsis.Part.Text{content: "parent combined evidence"}, &1))

    assert Enum.any?(parts, fn
             %Synapsis.Part.Text{content: text} -> String.contains?(text, "child evidence")
             _ -> false
           end)

    names = Enum.map(first["tools"], & &1["name"])
    assert "spawn_agent" in names
    refute "task" in names
  end

  @tag custom_provider: true
  test "assistant-mode input queues behind one active runtime", %{id: id, harness: harness} do
    owner = self()

    install_provider(harness, fn conn, request ->
      if List.last(request["input"]) |> user_text() == "first" do
        send(owner, {:provider_waiting, self()})

        receive do
          :release -> :ok
        after
          5_000 -> :ok
        end
      end

      answer(conn, "queued response")
    end)

    assert {:ok, _} = Worker.set_subagents(id, true)
    # Exercise the query-loop execution mode without replacing the fixture agent.
    pid = worker_pid(id)

    :sys.replace_state(pid, fn {state, data} -> {state, %{data | execution_mode: :query_loop}} end)

    assert :ok = Worker.send_message(id, "first")
    assert_receive {:provider_waiting, handler}, 5_000
    assert :ok = Worker.send_message(id, "second")
    assert_receive {"input_queued", %{content: "second"}}, 1_000
    assert {:error, :session_busy} = Worker.set_subagents(id, false)
    send(handler, :release)
    assert_receive {:run_event, %{type: "session.completed"}}, 10_000
    assert_receive {:run_event, %{type: "session.completed"}}, 10_000

    assert ["first", "second"] ==
             for(
               %{role: "user", parts: [%Synapsis.Part.Text{content: text}]} <-
                 Synapsis.Sessions.get_messages(id),
               do: text
             )
  end

  @tag custom_provider: true
  test "confirmed cancellation retires a generation and the next prompt succeeds", %{
    id: id,
    harness: harness
  } do
    owner = self()

    install_provider(harness, fn conn, request ->
      if List.last(request["input"]) |> user_text() == "cancel this" do
        # The worker may close the socket as soon as the test receives :provider_waiting.
        conn =
          conn
          |> Gaoxy.HTTP.put_stream_timeout(6_000)
          |> Plug.Conn.put_resp_content_type("text/event-stream")
          |> Plug.Conn.send_chunked(200)

        send(owner, {:provider_waiting, self()})

        case AbortableHTTP.await(conn, :release, 5_000, owner) do
          {:disconnected, conn} -> conn
          {_outcome, conn} -> answer(conn, "late answer")
        end
      else
        answer(conn, "after cancellation")
      end
    end)

    assert :ok = Worker.send_message(id, "cancel this")
    assert_receive {:provider_waiting, handler}, 5_000
    {_state, before} = :sys.get_state(worker_pid(id))
    assert :ok = Worker.cancel(id)
    assert_receive {"done", _}, 10_000
    assert :ok = SessionHarness.await_waiting!(id)
    refute_receive {:run_event, %{type: "session.completed"}}, 50
    send(handler, :release)
    assert :ok = Worker.send_message(id, "continue")
    # A stale adapter cannot replace the current root identity or roster.
    send(worker_pid(id), {:runtime_started, before.runtime_epoch, "stale-root"})
    send(worker_pid(id), {:runtime_roster, before.runtime_epoch, %{agents: [%{name: "stale"}]}})
    assert_receive {:run_event, %{type: "session.completed"}}, 10_000
    assert %{subagents: %{agents: []}} = Worker.snapshot(id)

    assert Enum.any?(Synapsis.Sessions.get_messages(id), fn message ->
             Enum.any?(
               message.parts,
               &match?(%Synapsis.Part.Text{content: "after cancellation"}, &1)
             )
           end)
  end

  defp install_provider(harness, fun) do
    Gaoxy.Test.stub(harness.provider.fixture, "POST", "/v1/responses", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      fun.(conn, Formata.JSON.decode!(body))
    end)
  end

  defp call(conn, name, id, args),
    do:
      DeterministicProvider.send_sse(conn, [
        DeterministicProvider.tool_call_chunk(name, id, args),
        DeterministicProvider.finish_chunk("tool_calls")
      ])

  defp answer(conn, text),
    do:
      DeterministicProvider.send_sse(conn, [
        DeterministicProvider.text_chunk(text),
        DeterministicProvider.finish_chunk("stop")
      ])

  defp tool_result?(messages, id),
    do: Enum.any?(messages, &(&1["type"] == "function_call_output" and &1["call_id"] == id))

  defp user_text(%{"role" => "user", "content" => text}) when is_binary(text), do: text

  defp user_text(%{"role" => "user", "content" => parts}) when is_list(parts),
    do: Enum.map_join(parts, &(&1["text"] || ""))

  defp user_text(_), do: nil
  defp worker_pid(id), do: GenServer.whereis({:via, Registry, {Synapsis.Session.Registry, id}})
end
