defmodule Synapsis.Session.NativeLocalDelegationFunctionalTest do
  use ExUnit.Case, async: false

  import Synapsis.Agent.DaemonCase, only: [wait_for: 1]

  alias Synapsis.Agent.LocalTasks
  alias Synapsis.Agent.TestSupport.{DeterministicProvider, SessionHarness}
  alias Synapsis.Agent.Tools.LocalDelegation
  alias Synapsis.{AgentConfigs, LocalAgentConfigs, Sessions, Toolsets}
  alias Synapsis.Provider.ToolName
  alias Synapsis.Session.{PendingInputStore, Worker}
  alias SynapsisLocalAgents.Event
  alias SynapsisLocalAgents.Test.ScriptedTransport

  @moduletag :functional
  @moduletag :tmp_dir
  @thread "thread-1"
  @turn "turn-1"

  setup %{tmp_dir: dir} do
    owner = self()
    previous = Application.get_env(:synapsis_local_agents, :codex_transport)

    Application.put_env(
      :synapsis_local_agents,
      :codex_transport,
      {ScriptedTransport, observer: owner}
    )

    {:ok, agent} =
      LocalAgentConfigs.create(%{name: "Local developer", kind: "codex", executable: "/bin/true"})

    {:ok, toolset} =
      Toolsets.create(%{
        name: "Development",
        tool_contract_version: 1,
        tool_names: LocalDelegation.names()
      })

    harness = SessionHarness.setup_session!(tmp_dir: dir, install_provider?: false)
    {:ok, _} = AgentConfigs.update(harness.agent_config, %{toolset_ids: [toolset.id]})

    on_exit(fn ->
      SynapsisLocalAgents.stop(agent.id)
      LocalAgentConfigs.delete(agent)
      SessionHarness.cleanup!(harness)
      Toolsets.delete(toolset)

      if previous,
        do: Application.put_env(:synapsis_local_agents, :codex_transport, previous),
        else: Application.delete_env(:synapsis_local_agents, :codex_transport)
    end)

    Gaoxy.Test.stub(harness.provider.fixture, "POST", "/v1/responses", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(owner, {:model_request, self(), Formata.JSON.decode!(body)})

      receive do
        {:reply, chunks} -> DeterministicProvider.send_sse(conn, chunks)
      after
        15_000 -> raise "missing scripted provider response"
      end
    end)

    session = harness.session.id
    SessionHarness.await_waiting!(session)
    :ok = SynapsisLocalAgents.subscribe(agent.id)
    :ok = SynapsisLocalAgents.start(agent.id)
    assert_receive {:transport_opened, wire}, 2_000

    answer(wire, "initialize", %{
      "userAgent" => "codex/0.177.4",
      "codexHome" => dir,
      "platformFamily" => "unix",
      "platformOs" => "linux"
    })

    assert_receive {:local_agent_event, %Event{type: :status, data: %{state: :running}}}, 2_000
    %{session: session, agent: agent.id, wire: wire}
  end

  test "a saved Toolset delegates through Conversation and queues one result while the parent is busy",
       ctx do
    assert :ok = Worker.send_message(ctx.session, "Ask the local developer to review this change")
    {handler, request} = request()

    assert Enum.sort(Enum.map(request["tools"], &ToolName.decode(&1["name"]))) ==
             Enum.sort(LocalDelegation.names())

    tool(handler, "synapsis::local_agents_list", "list", %{})
    {handler, request} = request()
    assert %{"agents" => agents} = result(request, "list")
    agent = ctx.agent

    assert %{"agent_id" => ^agent, "name" => "Local developer", "kind" => "codex"} =
             Enum.find(agents, &(&1["agent_id"] == agent))

    tool(handler, "synapsis::local_task_start", "start", %{
      "agent_id" => agent,
      "prompt" => "Review the changes"
    })

    answer(ctx.wire, "thread/start", %{"thread" => %{"id" => @thread}})

    assert %{
             "threadId" => @thread,
             "input" => [%{"type" => "text", "text" => "Review the changes"}]
           } =
             answer(ctx.wire, "turn/start", %{"turn" => turn("inProgress")})

    {handler, request} = request()

    assert %{"status" => "running", "thread_id" => @thread, "turn_id" => @turn, "task_id" => id} =
             started = result(request, "start")

    tool(handler, "synapsis::local_task_status", "status", %{"task_id" => id})
    {handler, request} = request()
    assert result(request, "status") == started

    notify(ctx.wire, "item/completed", %{
      "threadId" => @thread,
      "turnId" => @turn,
      "item" => %{"id" => "msg-1", "type" => "agentMessage", "text" => "Reviewed once"}
    })

    for _ <- 1..2,
        do:
          notify(ctx.wire, "turn/completed", %{"threadId" => @thread, "turn" => turn("completed")})

    queued = announcement(ctx.session, id, "queued")
    message_id = queued.id

    assert {:ok,
            %{
              "status" => "completed",
              "summary" => "Reviewed once",
              "delivery" => %{"status" => "deferred", "message_id" => ^message_id}
            }} = LocalTasks.status(ctx.session, id)

    respond(handler)
    assert announcement(ctx.session, id, "consumed").id == queued.id

    assert {:ok, %{"delivery" => %{"status" => "delivered", "message_id" => ^message_id}}} =
             LocalTasks.status(ctx.session, id)

    SessionHarness.await_waiting!(ctx.session)
    messages = Sessions.get_messages(ctx.session)

    assert [%{role: "assistant", parts: [%{content: content}]}] =
             Enum.filter(messages, &(&1.id == queued.id))

    assert content =~ "Reviewed once"
    assert List.last(messages).id == queued.id
    refute_receive {:model_request, _, _}
    refute_receive {:sent, _, %{"method" => "turn/start"}}
  end

  test "boot recovers a lost observer's original tool result while Conversation is still busy",
       ctx do
    assert :ok = Worker.send_message(ctx.session, "Ask the local developer for a review")
    {handler, _} = request()

    tool(handler, "synapsis::local_task_start", "start", %{
      "agent_id" => ctx.agent,
      "prompt" => "Review"
    })

    answer(ctx.wire, "thread/start", %{"thread" => %{"id" => @thread}})
    answer(ctx.wire, "turn/start", %{"turn" => turn("inProgress")})
    {handler, request} = request()
    id = result(request, "start")["task_id"]
    [{observer, _}] = Registry.lookup(Synapsis.Agent.RunRegistry, {LocalTasks, ctx.session, id})
    ref = Process.monitor(observer)
    Process.exit(observer, :kill)
    assert_receive {:DOWN, ^ref, :process, ^observer, :killed}

    supervisor = Synapsis.Agent.Supervisor
    recovery = Synapsis.Agent.LocalTaskRecovery
    assert :ok = Supervisor.terminate_child(supervisor, recovery)
    assert {:ok, _} = Supervisor.restart_child(supervisor, recovery)
    item = %{"type" => "agentMessage", "phase" => "final_answer", "text" => "Recovered review"}
    complete = %{turn("completed") | "items" => [item]}

    assert %{"threadId" => @thread} =
             answer(ctx.wire, "thread/resume", %{
               "thread" => %{"id" => @thread, "turns" => [complete]}
             })

    queued = announcement(ctx.session, id, "queued")
    assert :ok = LocalTasks.recover_session(ctx.session)
    tool(handler, "synapsis::local_task_status", "status", %{"task_id" => id})
    {handler, request} = request()

    assert %{"summary" => "Recovered review", "delivery" => %{"status" => "deferred"}} =
             result(request, "status")

    respond(handler)
    assert announcement(ctx.session, id, "consumed").id == queued.id
    SessionHarness.await_waiting!(ctx.session)
    assert :ok = LocalTasks.recover_session(ctx.session)

    assert [%{parts: [%{content: text}]}] =
             Enum.filter(Sessions.get_messages(ctx.session), &(&1.id == queued.id))

    assert text =~ "Recovered review"
    refute_receive {:model_request, _, _}

    for method <- ["thread/start", "turn/start", "thread/resume"],
        do: refute_receive({:sent, _, %{"method" => ^method}})
  end

  test "the interruption tool sends the stored thread and turn and waits for terminal evidence",
       ctx do
    assert :ok = Worker.send_message(ctx.session, "Start a review, then stop it")
    {handler, _} = request()

    tool(handler, "synapsis::local_task_start", "start", %{
      "agent_id" => ctx.agent,
      "prompt" => "Review"
    })

    answer(ctx.wire, "thread/start", %{"thread" => %{"id" => @thread}})
    answer(ctx.wire, "turn/start", %{"turn" => turn("inProgress")})
    {handler, request} = request()
    id = result(request, "start")["task_id"]
    tool(handler, "synapsis::local_task_interrupt", "interrupt", %{"task_id" => id})
    assert answer(ctx.wire, "turn/interrupt", %{}) == %{"threadId" => @thread, "turnId" => @turn}
    {handler, request} = request()
    assert %{"interrupt_requested" => true, "status" => "running"} = result(request, "interrupt")
    respond(handler)
    SessionHarness.await_waiting!(ctx.session)
    notify(ctx.wire, "turn/completed", %{"threadId" => @thread, "turn" => turn("interrupted")})
    announcement(ctx.session, id, "consumed")
    assert {:ok, %{"status" => "interrupted"}} = LocalTasks.status(ctx.session, id)
  end

  test "slow startup returns a receipt and keeps an early terminal until the turn is known",
       ctx do
    invocation = {"slow-turn", 1, "start"}
    start = fn -> LocalTasks.start(ctx.session, ctx.agent, "Review", invocation) end
    caller = Task.async(start)
    answer(ctx.wire, "thread/start", %{"thread" => %{"id" => @thread}})
    wire = ctx.wire
    assert_receive {:sent, ^wire, %{"method" => "turn/start", "id" => call_id}}, 2_000

    assert {:ok, %{"status" => "starting", "task_id" => id, "thread_id" => @thread} = receipt} =
             Task.await(caller, 4_000)

    assert {:ok, ^receipt} = start.()

    notify(wire, "item/completed", %{
      "threadId" => @thread,
      "turnId" => @turn,
      "item" => %{
        "id" => "answer",
        "type" => "agentMessage",
        "phase" => "final_answer",
        "text" => "Review complete"
      }
    })

    notify(wire, "turn/completed", %{"threadId" => @thread, "turn" => turn("completed")})
    assert_receive {:local_agent_event, %Event{type: :turn_completed, turn_id: @turn}}, 2_000
    send(wire, {:incoming, %{"id" => call_id, "result" => %{"turn" => turn("inProgress")}}})

    announcement(ctx.session, id, "consumed")

    assert {:ok, %{"status" => "completed", "summary" => "Review complete"}} =
             LocalTasks.status(ctx.session, id)

    refute_receive {:sent, _, %{"method" => "turn/start"}}
  end

  @tag capture_log: true
  test "a lost turn acknowledgement leaves one unconfirmed receipt and never resubmits", ctx do
    invocation = {"wire-loss", 1, "start"}
    start = fn -> LocalTasks.start(ctx.session, ctx.agent, "Review", invocation) end
    caller = Task.async(start)
    answer(ctx.wire, "thread/start", %{"thread" => %{"id" => @thread}})
    wire = ctx.wire
    assert_receive {:sent, ^wire, %{"method" => "turn/start"}}, 2_000
    send(wire, :drop_connection)

    assert {:ok,
            %{
              "task_id" => id,
              "thread_id" => @thread,
              "status" => "unknown_outcome",
              "reason" => "turn_unconfirmed"
            }} = Task.await(caller, 5_000)

    announcement(ctx.session, id, "consumed")
    assert {:ok, %{"task_id" => ^id, "status" => "unknown_outcome"}} = start.()
    assert {:ok, %{"tasks" => [%{"task_id" => ^id}]}} = LocalTasks.recent(ctx.session)
    refute_receive {:sent, _, %{"method" => "thread/start"}}
    refute_receive {:sent, _, %{"method" => "turn/start"}}
  end

  test "commentary alone cannot become a completed task's answer", ctx do
    caller =
      Task.async(fn -> LocalTasks.start(ctx.session, ctx.agent, "Review", "commentary") end)

    answer(ctx.wire, "thread/start", %{"thread" => %{"id" => @thread}})
    answer(ctx.wire, "turn/start", %{"turn" => turn("inProgress")})
    assert {:ok, %{"task_id" => id}} = Task.await(caller)

    notify(ctx.wire, "item/completed", %{
      "threadId" => @thread,
      "turnId" => @turn,
      "item" => %{
        "id" => "status",
        "type" => "agentMessage",
        "phase" => "commentary",
        "text" => "Still investigating"
      }
    })

    notify(ctx.wire, "turn/completed", %{"threadId" => @thread, "turn" => turn("completed")})
    announcement(ctx.session, id, "consumed")
    assert {:ok, %{"status" => "completed"} = task} = LocalTasks.status(ctx.session, id)
    refute Map.has_key?(task, "summary")
    assert [%{parts: [%{content: text}]}] = Sessions.get_messages(ctx.session)
    refute text =~ "Still investigating"
  end

  defp request do
    assert_receive {:model_request, handler, request}, 5_000
    {handler, request}
  end

  defp tool(handler, name, id, arguments) do
    send(
      handler,
      {:reply,
       [
         DeterministicProvider.tool_call_chunk(name, id, arguments),
         DeterministicProvider.finish_chunk("tool_calls")
       ]}
    )
  end

  defp respond(handler) do
    send(
      handler,
      {:reply,
       [
         DeterministicProvider.text_chunk("Request acknowledged"),
         DeterministicProvider.finish_chunk("stop")
       ]}
    )
  end

  defp result(request, id) do
    assert %{"output" => output} =
             Enum.find(
               request["input"],
               &(&1["type"] == "function_call_output" and &1["call_id"] == id)
             )

    Formata.JSON.decode!(output)
  end

  defp answer(wire, method, result) do
    assert_receive {:sent, ^wire, %{"id" => id, "method" => ^method} = call}, 5_000
    send(wire, {:incoming, %{"id" => id, "result" => result}})
    call["params"]
  end

  defp notify(wire, method, params),
    do: send(wire, {:incoming, %{"method" => method, "params" => params}})

  defp turn(status), do: %{"id" => @turn, "items" => [], "status" => status}

  defp announcement(session, id, status) do
    delivery = "#{session}/#{id}/announce"

    assert {:ok, entry} =
             wait_for(fn ->
               {:ok, inputs} = PendingInputStore.list_result(session)

               case Enum.filter(inputs, &(&1.delivery_id == delivery)) do
                 [%{status: ^status} = entry] -> {:ok, entry}
                 _ -> :retry
               end
             end)

    entry
  end
end
