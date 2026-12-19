defmodule Synapsis.Agent.LocalTasksTest do
  use ExUnit.Case, async: false

  import Synapsis.Agent.DaemonCase, only: [wait_for: 1]

  alias Synapsis.Agent.{LocalTaskRecovery, LocalTasks}
  alias Synapsis.Agent.TestSupport.SessionHarness
  alias Synapsis.{LocalAgentConfigs, Sessions}
  alias Synapsis.Session.{DynamicSupervisor, LocalTaskStore, PendingInputStore, Store}
  alias SynapsisLocalAgents, as: Local
  alias SynapsisLocalAgents.Event
  alias SynapsisLocalAgents.Test.FakeAdapter

  @moduletag :tmp_dir
  @moduletag :functional
  @invocation {"native-test", 1, "invocation-1"}

  setup %{tmp_dir: dir} do
    harness = SessionHarness.setup_session!(tmp_dir: dir, install_provider?: false)
    session = harness.session.id
    SessionHarness.await_waiting!(session)
    previous = Application.get_env(:synapsis_local_agents, :adapters)
    Application.put_env(:synapsis_local_agents, :adapters, %{"codex" => FakeAdapter})
    :persistent_term.put({FakeAdapter, :observer}, self())

    {:ok, config} =
      LocalAgentConfigs.create(%{name: "Dev", kind: "codex", executable: "/bin/true"})

    id = config.id

    on_exit(fn ->
      Local.stop(id)
      LocalAgentConfigs.delete(config)
      :persistent_term.erase({FakeAdapter, :observer})

      if previous,
        do: Application.put_env(:synapsis_local_agents, :adapters, previous),
        else: Application.delete_env(:synapsis_local_agents, :adapters)

      SessionHarness.cleanup!(harness)
    end)

    :ok = Local.subscribe(id)
    :ok = Local.start(id)

    assert_receive {:local_agent_event,
                    %Event{agent_id: ^id, type: :status, data: %{state: :running}}},
                   2_000

    # The runner broadcasts to its local topic before it publishes globally.
    # Finish that startup pass before creating and immediately losing an observer.
    adapter = Local.Runner.adapter(id)
    await_recovery()
    %{agent: id, session: session, adapter: adapter}
  end

  test "one invocation creates one turn and announces only that turn's final public text", ctx do
    task = submit(ctx)
    id = task["task_id"]

    assert {:ok, ^task} =
             LocalTasks.start(ctx.session, ctx.agent, "Review this change", @invocation)

    refute_receive {:fake_adapter_call, :start_thread, []}

    emit(ctx, :item_completed, %{item: %{type: "agentMessage", text: "Working"}})
    emit(ctx, :turn_completed, %{status: "failed"}, turn_id: "another-turn")
    emit(ctx, :turn_completed, %{status: "failed"}, thread_id: "another-thread")

    emit(ctx, :item_completed, %{item: %{type: "agentMessage", text: String.duplicate("结", 1400)}})

    emit(ctx, :item_completed, %{item: %{type: "tool", text: "tool detail"}})

    :ok = DynamicSupervisor.stop_session(ctx.session)
    emit(ctx, :turn_completed, %{status: "completed"})
    emit(ctx, :turn_completed, %{status: "completed"})
    receipt = delivered(ctx.session, id)

    assert {:ok, %{"status" => "completed", "summary" => result, "truncated" => true}} =
             LocalTasks.status(ctx.session, id)

    assert result == String.duplicate("结", 1365)

    assert [%{id: message_id, role: "assistant", parts: [%{content: text}]}] =
             Sessions.get_messages(ctx.session)

    assert message_id == receipt.id
    assert text =~ result <> "…"
    assert text =~ id
    refute text =~ "Working"
    refute text =~ "tool detail"

    assert {:ok, %{"tasks" => [%{"task_id" => ^id} = brief], "truncated" => false}} =
             LocalTasks.recent(ctx.session)

    refute Map.has_key?(brief, "summary")

    assert {:ok, %{"task_id" => ^id, "status" => "completed"}} =
             LocalTasks.start(ctx.session, ctx.agent, "Review this change", @invocation)

    refute_receive {:fake_adapter_call, :start_turn, _}
  end

  test "a replay gap stays interruptible and the remote terminal settles the task", ctx do
    id = submit(ctx)["task_id"]
    emit(ctx, :turn_recovery_required, %{reason: "replay_gap"})

    assert {:ok, _} =
             wait_for(fn ->
               case LocalTasks.status(ctx.session, id) do
                 {:ok, %{"status" => "recovery_required"}} = result -> result
                 _ -> :retry
               end
             end)

    assert {:ok, %{"status" => "recovery_required", "interrupt_requested" => true}} =
             LocalTasks.interrupt(ctx.session, id)

    assert_receive {:fake_adapter_call, :interrupt_turn, ["th-new", "tu-2"]}
    assert {:ok, %{"status" => "recovery_required"}} = LocalTasks.status(ctx.session, id)
    emit(ctx, :turn_completed, %{status: "interrupted"})
    delivered(ctx.session, id)

    assert {:ok, %{"status" => "interrupted", "interrupt_requested" => false}} =
             LocalTasks.interrupt(ctx.session, id)

    refute_receive {:fake_adapter_call, :interrupt_turn, _}
  end

  test "a stopped adapter is never started by the tool or replaced mid-task", ctx do
    assert {:ok, target} = Local.pin(ctx.agent)
    id = submit(ctx)["task_id"]
    :ok = Local.stop(ctx.agent)
    delivered(ctx.session, id)

    assert {:ok, %{"status" => "unknown_outcome", "reason" => "adapter_stopped"}} =
             LocalTasks.status(ctx.session, id)

    assert {:error, :not_running} = LocalTasks.start(ctx.session, ctx.agent, "New", "new-call")
    assert %{state: :stopped} = Local.status(ctx.agent)
    :ok = Local.start(ctx.agent)
    assert_receive {:local_agent_event, %Event{type: :status, data: %{state: :running}}}, 2_000
    assert {:error, :not_running} = Local.start_turn(target, "th-new", "Retry")
    assert_receive {:fake_adapter_call, :recover_turn, ["th-new", "tu-2"]}, 2_000
    assert {:ok, %{"interrupt_requested" => false}} = LocalTasks.interrupt(ctx.session, id)
    assert {:ok, %{"status" => "unknown_outcome"}} = LocalTasks.status(ctx.session, id)
    refute_receive {:fake_adapter_call, _, _}
  end

  test "an abandoned receipt stays unconfirmed after observer loss and is never dispatched twice",
       ctx do
    id = submit(ctx)["task_id"]
    [{pid, _}] = Registry.lookup(Synapsis.Agent.RunRegistry, {LocalTasks, ctx.session, id})
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    assert {:ok, %{"task_id" => ^id, "status" => "unknown_outcome", "reason" => "observer_lost"}} =
             LocalTasks.start(ctx.session, ctx.agent, "Review this change", @invocation)

    refute_receive {:fake_adapter_call, _, _}
  end

  test "observation expiry leaves the remote outcome open without interrupting or retrying",
       ctx do
    id = submit(ctx)["task_id"]
    [{pid, _}] = Registry.lookup(Synapsis.Agent.RunRegistry, {LocalTasks, ctx.session, id})
    send(pid, :observation_expired)
    delivered(ctx.session, id)
    emit(ctx, :turn_completed, %{status: "completed"})

    assert {:ok, %{"status" => "unknown_outcome", "reason" => "observation_timeout"}} =
             LocalTasks.start(ctx.session, ctx.agent, "Review this change", @invocation)

    assert [%{role: "assistant", parts: [%{content: text}]}] = Sessions.get_messages(ctx.session)
    assert text =~ "unknown_outcome"
    refute_receive {:fake_adapter_call, _, _}
  end

  test "agent readiness recovers the original turn without an open chat or session worker", ctx do
    id = abandon(ctx)
    :ok = DynamicSupervisor.stop_session(ctx.session)
    FakeAdapter.recover_as(ctx.adapter, {:ok, %{status: "completed", text: "Finished offline"}})

    emit(ctx, :status, %{state: :running})
    assert_receive {:fake_adapter_call, :recover_turn, ["th-new", "tu-2"]}, 2_000
    receipt = delivered(ctx.session, id)
    :ok = DynamicSupervisor.stop_session(ctx.session)

    emit(ctx, :status, %{state: :running})
    refute_receive {:fake_adapter_call, _, _}
    assert [%{id: message_id, parts: [%{content: text}]}] = Sessions.get_messages(ctx.session)
    assert message_id == receipt.id
    assert text =~ "Finished offline"
  end

  test "boot reattaches an active turn and repeated readiness leaves its observer alone", ctx do
    id = abandon(ctx)
    :ok = DynamicSupervisor.stop_session(ctx.session)
    FakeAdapter.recover_as(ctx.adapter, {:ok, %{status: "running", text: nil}})
    restart_recovery()
    assert_receive {:fake_adapter_call, :recover_turn, ["th-new", "tu-2"]}, 2_000
    await_recovery()
    assert [] = Registry.lookup(Synapsis.Session.Registry, ctx.session)
    assert {:ok, %{"status" => "running"}} = LocalTasks.status(ctx.session, id)

    assert [{observer, _}] =
             Registry.lookup(Synapsis.Agent.RunRegistry, {LocalTasks, ctx.session, id})

    for _ <- 1..5, do: emit(ctx, :status, %{state: :running})
    refute_receive {:fake_adapter_call, _, _}

    assert [{^observer, _}] =
             Registry.lookup(Synapsis.Agent.RunRegistry, {LocalTasks, ctx.session, id})

    emit(ctx, :item_completed, %{item: %{type: "agentMessage", text: "After restart"}})
    emit(ctx, :turn_completed, %{status: "completed"})
    receipt = delivered(ctx.session, id)
    :ok = DynamicSupervisor.stop_session(ctx.session)
    restart_recovery()
    await_recovery()
    assert [] = Registry.lookup(Synapsis.Session.Registry, ctx.session)
    assert [%{id: message_id, parts: [%{content: text}]}] = Sessions.get_messages(ctx.session)
    assert text =~ "After restart"
    assert receipt.id == message_id
    refute_receive {:fake_adapter_call, _, _}
  end

  test "boot repairs saved but unannounced results with the local agent stopped", ctx do
    id = abandon(ctx)
    :ok = Local.stop(ctx.agent)
    :ok = DynamicSupervisor.stop_session(ctx.session)
    {:ok, active} = LocalTaskStore.fetch(ctx.session, id)
    final = Map.merge(active, %{"status" => "completed", "summary" => "Ready before shutdown"})
    :ok = LocalTaskStore.update(ctx.session, active, final)
    restart_recovery()
    receipt = delivered(ctx.session, id)
    assert [%{id: message_id, parts: [%{content: text}]}] = Sessions.get_messages(ctx.session)
    assert receipt.id == message_id
    assert text =~ "Ready before shutdown"
    assert %{state: :stopped} = Local.status(ctx.agent)
    refute_receive {:fake_adapter_call, _, _}
  end

  test "boot restores queued delivery with the same message ID", ctx do
    {id, message_id} = queued_result(ctx)
    restart_recovery()
    assert delivered(ctx.session, id).id == message_id
    restart_recovery()
    await_recovery()

    assert [%{id: ^message_id, parts: [%{content: "Queued result"}]}] =
             Sessions.get_messages(ctx.session)

    refute_receive {:fake_adapter_call, _, _}
  end

  test "readiness reaches a later page without delivering another agent's answers", ctx do
    id = abandon(ctx)
    {:ok, active} = LocalTaskStore.fetch(ctx.session, id)
    other = Ecto.UUID.generate()
    # These sort ahead of the selected turn and would require no live
    # adapter to post. None should be reconciled on this agent's event.
    for n <- 1..25 do
      task =
        Map.merge(active, %{
          "agent_id" => other,
          "task_id" =>
            "ffffffff-ffff-4fff-8fff-" <> String.pad_leading(Integer.to_string(n), 12, "0"),
          "status" => "completed",
          "summary" => "Other agent's result"
        })

      :ok = LocalTaskStore.reserve(ctx.session, task)
    end

    assert {:ok, page, cursor} = LocalTaskStore.pending_page()
    refute is_nil(cursor)
    refute {ctx.session, id, ctx.agent} in page
    FakeAdapter.recover_as(ctx.adapter, {:ok, %{status: "completed", text: "Only this one"}})
    emit(ctx, :status, %{state: :running})
    assert_receive {:fake_adapter_call, :recover_turn, ["th-new", "tu-2"]}, 2_000
    delivered(ctx.session, id)
    await_recovery()
    assert [%{parts: [%{content: text}]}] = Sessions.get_messages(ctx.session)
    assert text =~ "Only this one"
    refute_receive {:fake_adapter_call, _, _}
  end

  test "readiness during a boot check schedules a fresh pass without dispatching again", ctx do
    id = abandon(ctx)
    :ok = :sys.suspend(ctx.adapter)

    try do
      restart_recovery()

      assert {:ok, _} =
               wait_for(fn ->
                 case Registry.lookup(Synapsis.Agent.RunRegistry, {LocalTasks, ctx.session, id}) do
                   [{pid, :checking}] -> {:ok, pid}
                   _ -> :retry
                 end
               end)

      for _ <- 1..3 do
        send(
          LocalTaskRecovery,
          {:local_agent_event,
           %Event{agent_id: ctx.agent, type: :status, data: %{state: :running}}}
        )
      end

      assert :sys.get_state(LocalTaskRecovery).pending == MapSet.new([ctx.agent])
    after
      :sys.resume(ctx.adapter)
    end

    for _ <- 1..2,
        do: assert_receive({:fake_adapter_call, :recover_turn, ["th-new", "tu-2"]}, 2_000)

    await_recovery()
    assert {:ok, %{"status" => "unknown_outcome"}} = LocalTasks.status(ctx.session, id)
    assert [] = Sessions.get_messages(ctx.session)
    refute_receive {:fake_adapter_call, _, _}
  end

  test "a replacement ready before the previous observer exits still recovers the answer", ctx do
    id = submit(ctx)["task_id"]
    [{owner, _}] = Registry.lookup(Synapsis.Agent.RunRegistry, {LocalTasks, ctx.session, id})
    true = :erlang.suspend_process(owner)

    try do
      :ok = Local.stop(ctx.agent)
      :ok = Local.start(ctx.agent)
      assert_receive {:local_agent_event, %Event{type: :status, data: %{state: :running}}}, 2_000
      adapter = Local.Runner.adapter(ctx.agent)
      FakeAdapter.recover_as(adapter, {:ok, %{status: "completed", text: "Reconnected"}})

      assert {:ok, :waiting} =
               wait_for(fn ->
                 if :sys.get_state(LocalTaskRecovery).retry == MapSet.new([ctx.agent]),
                   do: {:ok, :waiting},
                   else: :retry
               end)

      refute_receive {:fake_adapter_call, _, _}
    after
      :erlang.resume_process(owner)
    end

    assert_receive {:fake_adapter_call, :recover_turn, ["th-new", "tu-2"]}, 3_000
    await_recovery()

    assert [%{parts: [%{content: notice}]}, %{parts: [%{content: result}]}] =
             Sessions.get_messages(ctx.session)

    assert notice =~ "unknown_outcome"
    assert result =~ "Reconnected"
    refute_receive {:fake_adapter_call, _, _}
  end

  test "a fresh observer can confirm and announce an exact answer only once", ctx do
    id = abandon(ctx)
    FakeAdapter.recover_as(ctx.adapter, {:ok, %{status: "completed", text: "Recovered answer"}})
    :ok = :sys.suspend(ctx.adapter)
    check = Task.async(fn -> LocalTasks.recover(ctx.session, id) end)

    try do
      assert {:ok, _} =
               wait_for(fn ->
                 case Registry.lookup(Synapsis.Agent.RunRegistry, {LocalTasks, ctx.session, id}) do
                   [{pid, _}] -> {:ok, pid}
                   [] -> :retry
                 end
               end)

      assert {:ok, %{"status" => "unknown_outcome"}} = LocalTasks.status(ctx.session, id)
      assert {:ok, %{"interrupt_requested" => false}} = LocalTasks.interrupt(ctx.session, id)
      LocalTasks.recover(ctx.session, id)
    after
      :sys.resume(ctx.adapter)
    end

    assert {:ok, %{"status" => "completed", "summary" => "Recovered answer"}} = Task.await(check)
    assert_receive {:fake_adapter_call, :recover_turn, ["th-new", "tu-2"]}
    receipt = delivered(ctx.session, id)
    :ok = DynamicSupervisor.stop_session(ctx.session)

    assert {:ok, %{"delivery" => %{"message_id" => message_id}}} =
             LocalTasks.recover(ctx.session, id)

    assert message_id == receipt.id
    assert [%{id: ^message_id}] = Sessions.get_messages(ctx.session)
    refute_receive {:fake_adapter_call, _, _}
  end

  test "an exact running turn can be interrupted after reattachment", ctx do
    id = abandon(ctx)
    FakeAdapter.recover_as(ctx.adapter, {:ok, %{status: "running", text: nil}})
    assert {:ok, %{"status" => "running"}} = LocalTasks.recover(ctx.session, id)
    assert_receive {:fake_adapter_call, :recover_turn, ["th-new", "tu-2"]}
    assert {:ok, %{"interrupt_requested" => true}} = LocalTasks.interrupt(ctx.session, id)
    assert_receive {:fake_adapter_call, :interrupt_turn, ["th-new", "tu-2"]}
    assert {:ok, %{"status" => "running"}} = LocalTasks.status(ctx.session, id)
    emit(ctx, :turn_completed, %{status: "interrupted"})
    delivered(ctx.session, id)
    assert {:ok, %{"status" => "interrupted"}} = LocalTasks.status(ctx.session, id)
    refute_receive {:fake_adapter_call, _, _}
  end

  test "unconfirmed evidence and a changed destination never submit or cancel a turn", ctx do
    id = abandon(ctx)
    assert {:error, :unconfirmed} = LocalTasks.recover(ctx.session, id)
    assert_receive {:fake_adapter_call, :recover_turn, ["th-new", "tu-2"]}
    assert {:ok, %{"status" => "unknown_outcome"}} = LocalTasks.status(ctx.session, id)
    assert {:error, :not_found} = LocalTasks.recover(Ecto.UUID.generate(), id)
    :ok = Local.stop(ctx.agent)
    assert {:error, :not_running} = LocalTasks.recover(ctx.session, id)
    assert %{state: :stopped} = Local.status(ctx.agent)

    {:ok, _} =
      LocalAgentConfigs.update(LocalAgentConfigs.get(ctx.agent), %{codex_home: "/different"})

    :ok = Local.start(ctx.agent)
    assert_receive {:local_agent_event, %Event{type: :status, data: %{state: :running}}}, 2_000
    assert is_pid(Local.Runner.adapter(ctx.agent))
    await_recovery()
    assert {:error, :target_changed} = LocalTasks.recover(ctx.session, id)
    assert {:ok, %{"interrupt_requested" => false}} = LocalTasks.interrupt(ctx.session, id)
    assert [] = Sessions.get_messages(ctx.session)
    refute_receive {:fake_adapter_call, _, _}
  end

  test "a previous uncertainty notice cannot consume the final answer's delivery ID", ctx do
    id = submit(ctx)["task_id"]
    :ok = Local.stop(ctx.agent)
    unknown = delivered(ctx.session, id)
    restart_recovery()
    await_recovery()
    assert %{state: :stopped} = Local.status(ctx.agent)
    refute_receive {:fake_adapter_call, _, _}

    # Configure the new adapter before the queued running event is handled.
    :ok = :sys.suspend(LocalTaskRecovery)

    try do
      :ok = Local.start(ctx.agent)
      assert_receive {:local_agent_event, %Event{type: :status, data: %{state: :running}}}, 2_000

      FakeAdapter.recover_as(
        Local.Runner.adapter(ctx.agent),
        {:ok, %{status: "completed", text: "Confirmed answer"}}
      )
    after
      :sys.resume(LocalTaskRecovery)
    end

    assert_receive {:fake_adapter_call, :recover_turn, ["th-new", "tu-2"]}, 2_000
    await_recovery()
    assert {:ok, %{"status" => "completed"} = result} = LocalTasks.status(ctx.session, id)
    refute Map.has_key?(result, "reason")

    assert {:ok, %{"delivery" => %{"message_id" => message_id}}} =
             LocalTasks.recover(ctx.session, id)

    refute message_id == unknown.id

    assert [%{parts: [%{content: notice}]}, %{id: ^message_id, parts: [%{content: answer}]}] =
             Sessions.get_messages(ctx.session)

    assert notice =~ "unknown_outcome"
    assert answer =~ "Confirmed answer"
    refute_receive {:fake_adapter_call, _, _}
  end

  test "history beyond page one repairs a missing announcement without probing the client", ctx do
    id = abandon(ctx)
    {:ok, active} = LocalTaskStore.fetch(ctx.session, id)
    final = Map.merge(active, %{"status" => "completed", "summary" => "Saved before crash"})
    :ok = LocalTaskStore.update(ctx.session, active, final)

    for n <- 1..22 do
      :ok =
        LocalTaskStore.reserve(ctx.session, %{
          "task_id" => Ecto.UUID.generate(),
          "agent_id" => ctx.agent,
          "kind" => "codex",
          "status" => "starting",
          "created_at" => DateTime.utc_now() |> DateTime.add(n) |> DateTime.to_iso8601()
        })
    end

    assert {:ok, page, cursor} = LocalTasks.history(ctx.session)
    assert length(page) == 10
    refute Enum.any?(page, &(&1["task_id"] == id))
    assert {:ok, _, cursor} = LocalTasks.history(ctx.session, cursor)
    assert {:ok, [_, _, %{"task_id" => ^id}], nil} = LocalTasks.history(ctx.session, cursor)

    :ok = LocalTasks.recover_session(ctx.session)
    receipt = delivered(ctx.session, id)
    :ok = LocalTasks.recover_session(ctx.session)
    assert [%{id: message_id, parts: [%{content: text}]}] = Sessions.get_messages(ctx.session)
    assert message_id == receipt.id
    assert text =~ "Saved before crash"
    refute_receive {:fake_adapter_call, _, _}
  end

  test "reopening a queued result restores the session and delivers the original message once",
       ctx do
    {id, message_id} = queued_result(ctx)

    assert {:ok, [%{"delivery" => %{"status" => "deferred", "message_id" => ^message_id}}], nil} =
             LocalTasks.history(ctx.session)

    assert :ok = LocalTasks.recover_session(ctx.session)
    assert delivered(ctx.session, id).id == message_id
    assert :ok = LocalTasks.recover_session(ctx.session)

    assert [%{id: ^message_id, parts: [%{content: "Queued result"}]}] =
             Sessions.get_messages(ctx.session)

    refute_receive {:fake_adapter_call, _, _}
  end

  test "a delivery interrupted during its final write is never replayed", ctx do
    {id, message_id} = queued_result(ctx)
    assert {:ok, snapshot = {:present, [entry], _}} = Store.read_pending_inputs(ctx.session)
    claim = Ecto.UUID.generate()
    inflight = Map.merge(entry, %{status: "inflight", completion_claim: claim})
    assert :ok = Store.compare_put_pending_inputs(ctx.session, snapshot, [inflight])

    restart_recovery()
    await_recovery()
    assert [] = Registry.lookup(Synapsis.Session.Registry, ctx.session)
    assert :ok = LocalTasks.recover_session(ctx.session)

    assert {:ok, %{"status" => "completed", "delivery" => %{"status" => "unknown_outcome"}}} =
             LocalTasks.recover(ctx.session, id)

    assert [%{status: "inflight", id: ^message_id, completion_claim: ^claim}] =
             PendingInputStore.list(ctx.session)

    assert {:ok, []} = Store.list_turns(ctx.session)
    refute_receive {:fake_adapter_call, _, _}
  end

  defp restart_recovery do
    supervisor = Synapsis.Agent.Supervisor
    assert :ok = Supervisor.terminate_child(supervisor, LocalTaskRecovery)
    assert {:ok, _} = Supervisor.restart_child(supervisor, LocalTaskRecovery)
  end

  defp await_recovery do
    assert {:ok, :idle} =
             wait_for(fn ->
               case :sys.get_state(LocalTaskRecovery) do
                 %{task: nil, retry: nil} -> {:ok, :idle}
                 _ -> :retry
               end
             end)
  end

  defp queued_result(ctx) do
    id = abandon(ctx)
    assert :ok = DynamicSupervisor.stop_session(ctx.session)
    assert {:ok, active} = LocalTaskStore.fetch(ctx.session, id)
    final = Map.merge(active, %{"status" => "completed", "summary" => "Queued result"})
    assert :ok = LocalTaskStore.update(ctx.session, active, final)

    assert {:ok, input} =
             PendingInputStore.append_assistant(
               ctx.session,
               "Queued result",
               "#{ctx.session}/#{id}/announce"
             )

    {id, input.id}
  end

  defp abandon(ctx) do
    id = submit(ctx)["task_id"]
    [{pid, _}] = Registry.lookup(Synapsis.Agent.RunRegistry, {LocalTasks, ctx.session, id})
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    id
  end

  test "deleting the originating session fences a late terminal", ctx do
    id = submit(ctx)["task_id"]
    [{pid, _}] = Registry.lookup(Synapsis.Agent.RunRegistry, {LocalTasks, ctx.session, id})
    ref = Process.monitor(pid)
    :ok = DynamicSupervisor.stop_session(ctx.session)
    assert :ok = Synapsis.Session.Store.delete_session(ctx.session)
    emit(ctx, :turn_completed, %{status: "completed"})
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
    assert {:error, :not_found} = LocalTaskStore.fetch(ctx.session, id)
    assert {:ok, [], false} = LocalTaskStore.recent(ctx.session, 10)
  end

  defp submit(ctx) do
    assert {:ok, %{"status" => "running", "thread_id" => "th-new", "turn_id" => "tu-2"} = task} =
             LocalTasks.start(ctx.session, ctx.agent, "Review this change", @invocation)

    assert_receive {:fake_adapter_call, :start_thread, []}
    assert_receive {:fake_adapter_call, :start_turn, ["th-new", "Review this change"]}
    task
  end

  defp emit(ctx, type, data, opts \\ []) do
    FakeAdapter.emit(ctx.adapter, %Event{
      type: type,
      thread_id: opts[:thread_id] || "th-new",
      turn_id: opts[:turn_id] || "tu-2",
      data: data
    })
  end

  defp delivered(session, id) do
    delivery_id = "#{session}/#{id}/announce"

    assert {:ok, receipt} =
             wait_for(fn ->
               case PendingInputStore.list_result(session) do
                 {:ok, [%{status: "consumed", delivery_id: ^delivery_id} = entry]} -> {:ok, entry}
                 _ -> :retry
               end
             end)

    receipt
  end
end
