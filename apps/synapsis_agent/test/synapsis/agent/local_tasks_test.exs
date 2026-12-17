defmodule Synapsis.Agent.LocalTasksTest do
  use ExUnit.Case, async: false

  import Synapsis.Agent.DaemonCase, only: [wait_for: 1]

  alias Synapsis.Agent.LocalTasks
  alias Synapsis.Agent.TestSupport.SessionHarness
  alias Synapsis.{LocalAgentConfigs, Sessions}
  alias Synapsis.Session.{DynamicSupervisor, LocalTaskStore, PendingInputStore}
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

    %{agent: id, session: session, adapter: Local.Runner.adapter(id)}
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
    assert {:ok, %{"interrupt_requested" => false}} = LocalTasks.interrupt(ctx.session, id)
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
