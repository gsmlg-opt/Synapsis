defmodule SynapsisWeb.AgentLive.LocalTaskPanelTest do
  use SynapsisWeb.ConnCase

  alias Synapsis.Agent.LocalTasks
  alias Synapsis.Session.LocalTaskStore
  alias Synapsis.{AgentConfigs, LocalAgentConfigs, Sessions}
  alias SynapsisLocalAgents, as: Local
  alias SynapsisLocalAgents.Event
  alias SynapsisWeb.LocalAgentFakeAdapter, as: Fake

  setup do
    previous = Application.get_env(:synapsis_local_agents, :adapters)
    Application.put_env(:synapsis_local_agents, :adapters, %{"codex" => Fake})
    :persistent_term.put({Fake, :observer}, self())

    {:ok, local} =
      LocalAgentConfigs.create(%{name: "Build reviewer", kind: "codex", executable: "/bin/true"})

    {:ok, agent} =
      AgentConfigs.create(%{name: "task-panel-#{System.unique_integer([:positive])}"})

    {:ok, session} =
      Sessions.create(agent.name, %{provider: "openai", model: "fixture", agent: agent.name})

    on_exit(fn ->
      Local.stop(local.id)
      LocalAgentConfigs.delete(local)
      Sessions.delete(session.id)
      AgentConfigs.delete(agent)
      :persistent_term.erase({Fake, :observer})

      if previous,
        do: Application.put_env(:synapsis_local_agents, :adapters, previous),
        else: Application.delete_env(:synapsis_local_agents, :adapters)
    end)

    :ok = Local.subscribe(local.id)

    %{
      local: local.id,
      agent: agent.name,
      session: session.id,
      path: ~p"/agent/agents/#{agent.name}/sessions/#{session.id}"
    }
  end

  test "a live delegation exposes progress, an exact thread link, and confirmed cancellation",
       ctx do
    adapter = start(ctx)
    {:ok, view, _} = live(ctx.conn, ctx.path)
    render_async(view)
    refute has_element?(view, "#local-tasks-toggle")
    {:ok, task} = LocalTasks.start(ctx.session, ctx.local, "Review", "test-panel")
    id = task["task_id"]
    assert_receive {:fake_adapter_call, :start_turn, _}
    eventually(fn -> has_element?(view, "#local-task-#{id}", "Running") end)

    assert has_element?(
             view,
             "#local-task-#{id} a[href='/local-agents/#{ctx.local}/threads/th-new']",
             "Open thread"
           )

    emit(adapter, :item_started, %{item: %{type: "agentMessage", text: "unpublished"}})
    eventually(fn -> has_element?(view, "#local-task-#{id}", "Writing reply") end)
    refute render(view) =~ "unpublished"
    view |> element("#local-task-#{id} [phx-click=cancel_task]") |> render_click()
    assert_receive {:fake_adapter_call, :interrupt_turn, ["th-new", "tu-2"]}, 2_000
    eventually(fn -> has_element?(view, "#local-task-#{id}", "Cancellation requested") end)
    refute has_element?(view, "#local-task-#{id}", "Interrupted")
    emit(adapter, :turn_completed, %{status: "interrupted"})
    eventually(fn -> has_element?(view, "#local-task-#{id}", "Posted to chat") end)
    assert has_element?(view, "#local-task-#{id}", "Interrupted")
    refute has_element?(view, "[phx-click=cancel_task]")
  end

  test "reopening an older receipt recovers exactly once and preserves the original conversation",
       ctx do
    adapter = start(ctx)
    task = receipt(ctx)
    id = task["task_id"]
    :ok = LocalTaskStore.reserve(ctx.session, task)
    Fake.recover_as(adapter, {:ok, %{status: "completed", text: "The recovered answer"}})

    {:ok, view, _} = live(ctx.conn, ctx.path)
    assert_receive {:fake_adapter_call, :recover_turn, ["th-new", "tu-2"]}, 3_000
    eventually(fn -> has_element?(view, "#local-task-#{id}", "Posted to chat") end)
    assert has_element?(view, "#local-task-result-#{id}", "The recovered answer")
    assert [%{id: message_id}] = Sessions.get_messages(ctx.session)
    render_click(element(view, "[phx-click=refresh_tasks]"))
    render_async(view)
    assert [%{id: ^message_id}] = Sessions.get_messages(ctx.session)

    {:ok, other} =
      Sessions.create(ctx.agent, %{provider: "openai", model: "fixture", agent: ctx.agent})

    on_exit(fn -> Sessions.delete(other.id) end)
    render_patch(view, ~p"/agent/agents/#{ctx.agent}/sessions/#{other.id}")
    send(view.pid, {:local_task_changed, ctx.session})
    render_async(view)
    refute has_element?(view, "#local-task-#{id}")
    refute has_element?(view, "#local-tasks-toggle")
    assert Sessions.get_messages(other.id) == []
    refute_receive {:fake_adapter_call, _, _}
  end

  test "an adapter coming online triggers a check and manual checks never restart work", ctx do
    task = receipt(ctx)
    id = task["task_id"]
    :ok = LocalTaskStore.reserve(ctx.session, task)
    {:ok, view, _} = live(ctx.conn, ctx.path)
    render_async(view)
    assert has_element?(view, "#local-task-#{id}", "Outcome unknown")
    assert %{state: :stopped} = Local.status(ctx.local)
    eventually(fn -> has_element?(view, "[phx-click=check_task]:not([disabled])") end)
    view |> element("[phx-click=check_task]") |> render_click()
    render_async(view)
    assert has_element?(view, "#local-task-#{id}", "Start the local agent")
    # The open panel should clear the stale notice without launching a
    # competing history scan. Only the background worker owns this event.
    :ok = :sys.suspend(Synapsis.Agent.LocalTaskRecovery)

    adapter =
      try do
        adapter = start(ctx)
        eventually(fn -> not has_element?(view, "#local-task-#{id}", "Start the local agent") end)
        render_async(view)
        refute_receive {:fake_adapter_call, _, _}
        adapter
      after
        :sys.resume(Synapsis.Agent.LocalTaskRecovery)
      end

    assert_receive {:fake_adapter_call, :recover_turn, ["th-new", "tu-2"]}, 2_000
    refute_receive {:fake_adapter_call, :recover_turn, _}
    assert has_element?(view, "#local-task-#{id}", "Outcome unknown")
    refute has_element?(view, "[phx-click=cancel_task]")
    Fake.recover_as(adapter, {:ok, %{status: "running", text: "Answer before reattachment"}})
    eventually(fn -> has_element?(view, "[phx-click=check_task]:not([disabled])") end)
    view |> element("[phx-click=check_task]") |> render_click()
    eventually(fn -> has_element?(view, "#local-task-#{id}", "Running") end)
    emit(adapter, :turn_completed, %{status: "completed"})

    eventually(fn ->
      has_element?(view, "#local-task-result-#{id}", "Answer before reattachment")
    end)

    refute_receive {:fake_adapter_call, :start_turn, _}
  end

  test "history pages use saved task IDs and never guess an unacknowledged turn", ctx do
    start(ctx)

    tasks =
      for _ <- 1..12 do
        task = Map.delete(%{receipt(ctx) | "status" => "starting"}, "turn_id")
        :ok = LocalTaskStore.reserve(ctx.session, task)
        task
      end

    oldest = hd(tasks)["task_id"]
    {:ok, view, _} = live(ctx.conn, ctx.path)
    render_async(view)
    refute has_element?(view, "#local-task-#{oldest}")
    refute has_element?(view, "[phx-click=check_task]")
    view |> element("[phx-click=older_tasks]") |> render_click()
    render_async(view)
    assert has_element?(view, "#local-task-#{oldest}", "did not confirm a turn ID")
    assert has_element?(view, "#local-tasks-toggle", "Page 2")
    assert has_element?(view, "[phx-click=older_tasks][disabled]")
    view |> element("[phx-click=newer_tasks]") |> render_click()
    render_async(view)
    refute has_element?(view, "#local-task-#{oldest}")
    refute_receive {:fake_adapter_call, _, _}
  end

  defp start(%{local: id}) do
    :ok = Local.start(id)

    assert_receive {:local_agent_event,
                    %Event{type: :status, agent_id: ^id, data: %{state: :running}}},
                   2_000

    Local.Runner.adapter(id)
  end

  defp receipt(ctx) do
    %{
      "task_id" => Ecto.UUID.generate(),
      "agent_id" => ctx.local,
      "agent_name" => "Build reviewer",
      "kind" => "codex",
      "status" => "running",
      "thread_id" => "th-new",
      "turn_id" => "tu-2",
      "created_at" => DateTime.utc_now() |> DateTime.to_iso8601()
    }
  end

  defp emit(adapter, type, data),
    do: Fake.emit(adapter, %Event{type: type, thread_id: "th-new", turn_id: "tu-2", data: data})

  defp eventually(fun, attempts \\ 100)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, attempts) do
    unless fun.() do
      Process.sleep(20)
      eventually(fun, attempts - 1)
    end
  end
end
