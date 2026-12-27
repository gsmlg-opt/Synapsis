defmodule Synapsis.Agent.Heartbeat.NativeAutomationDeliveryFunctionalTest do
  use Synapsis.Agent.DaemonCase, async: false
  @moduletag :functional

  alias Synapsis.Agent.Routines
  alias Synapsis.Agent.Automation.Execution
  alias Synapsis.Agent.Heartbeat.LocalScheduler
  alias Synapsis.Agent.Runtime.SessionAdapter
  alias Synapsis.Agent.TestSupport.DeterministicProvider
  alias Synapsis.Config.Store, as: ConfigStore
  alias Synapsis.Part.{Text, ToolResult}
  alias Synapsis.Session.{DynamicSupervisor, Store, Worker}
  alias Synapsis.Sessions

  @moduletag :tmp_dir
  @result "Automation completed\nexact bytes  "

  defmodule UnavailableChat do
    def append_automation_result(_id, _text, _opts), do: {:error, :unknown_outcome}
  end

  setup do
    assert {:ok, _} = wait_for_ready()
    :ok
  end

  test "ten healthy checks, a repeated outage and recovery retain every run and send two messages",
       ctx do
    fixture = fixture(ctx.tmp_dir, monitor: true)
    source = source(fixture)

    config =
      config(fixture, source, "isolated", "on_change", %{
        "schedule" => %{"kind" => "every", "everyMs" => 300_000},
        "prompt" => "Check the service",
        "name" => "Service health"
      })

    id = config["id"]

    runs =
      for n <- 1..14 do
        if n in [6, 12] do
          assert :ok = DynamicSupervisor.stop_session(source.id)
          assert :ok = ConfigStore.reload(:routine)
          assert :ok = LocalScheduler.reload()
        end

        assert {:ok, submitted} = Routines.trigger({"routine", id})
        assert_receive {:monitor_request, request, handler}, 5_000
        assert [prompt] = user_texts(request)
        assert String.starts_with?(prompt, "Check the service\n\n")
        assert prompt =~ "stable"
        assert submitted.prompt == "Check the service"
        status = if n in [11, 12], do: "alert", else: "ok"
        summary = "Check #{n} · #{status}"
        send(handler, {:result, %{"status" => status, "key" => "service", "summary" => summary}})
        assert {:ok, completed} = wait_for_run(submitted.id, "completed")
        assert completed.summary == summary
        observation = delivery(completed)
        assert observation["mode"] == "on_change"
        assert observation["condition"] == status
        assert observation == history_delivery(fixture, config, completed)

        case n do
          1 -> assert observation["suppression_reason"] == "baseline"
          11 -> assert observation["notification_reason"] == "alert"
          13 -> assert observation["notification_reason"] == "recovered"
          _ -> assert observation["suppression_reason"] == "unchanged"
        end

        assert observation["status"] == if(n in [11, 13], do: "delivered", else: "suppressed")
        assert length(assistant_texts(source.id)) == Enum.count([11, 13], &(&1 <= n))
        completed.id
      end

    assert assistant_texts(source.id) == [
             "Alert · Service health\nCheck 11 · alert",
             "Recovered · Service health\nCheck 13 · ok"
           ]

    assert {:ok, page} = Synapsis.RoutineRuns.page(fixture.agent.name, "routine", id)
    assert Enum.map(page.runs, & &1.id) == Enum.reverse(runs)

    for limit <- [1, 50] do
      assert {:ok, [visible], []} = Sessions.list_sidebar(fixture.agent.name, limit)
      assert visible.id == source.id
    end

    assert {:ok, execution} = Sessions.get(hd(page.runs).session_id)
    assert execution.id != source.id
    assert execution.messages != []
    assert {:ok, fork} = Sessions.fork(execution.id)
    on_exit(fn -> Sessions.delete(fork.id) end)
    assert {:ok, visible, []} = Sessions.list_sidebar(fixture.agent.name, 50)
    assert MapSet.new(visible, & &1.id) == MapSet.new([source.id, fork.id])

    assert requests(fixture, "source-model") == []
    assert length(requests(fixture, "automation-model")) == 14
  end

  test "task context uses only the last successful check, including quiet runs across reloads",
       ctx do
    fixture = fixture(ctx.tmp_dir, monitor: true)
    source = source(fixture)
    seed_source(source)
    config = config(fixture, source, "task", "on_change")
    other = config(fixture, source, "task", "on_change")
    healthy = fn text -> %{"status" => "ok", "key" => "service", "summary" => text} end

    {first, initial} = task_check(config, healthy.("Latency 8 ms"))
    assert first.metadata["automation_context"] == %{"source" => "task", "status" => "empty"}
    assert initial == Synapsis.Agent.Automation.Monitor.prompt(first, first.prompt)
    assert delivery(first)["suppression_reason"] == "baseline"

    {quiet, prompt} = task_check(config, healthy.("Latency 13 ms"))
    assert quiet.session_id != first.session_id
    assert quiet.metadata["automation_context"]["previous_run_id"] == first.id
    assert prompt =~ "Latency 8 ms"
    assert prompt =~ ~s("condition":"ok")
    assert prompt =~ DateTime.to_iso8601(first.finished_at)
    assert delivery(quiet)["suppression_reason"] == "unchanged"
    assert assistant_texts(source.id) == ["Source reply"]

    {unrelated, other_prompt} = task_check(other, healthy.("Different task"))
    assert other_prompt == initial
    assert delivery(unrelated)["suppression_reason"] == "baseline"
    assert :ok = ConfigStore.reload(:routine)
    assert :ok = LocalScheduler.reload()

    {failed, before_failure} = task_check(config, %{"summary" => "Invalid reply"}, "failed")
    assert delivery(failed)["notification_reason"] == "failed"
    {recovered, after_failure} = task_check(config, healthy.("Latency 10 ms"))
    assert delivery(recovered)["notification_reason"] == "recovered"
    assert before_failure == after_failure
    assert after_failure =~ "Latency 13 ms"
    assert recovered.metadata["automation_context"]["previous_run_id"] == quiet.id

    for omitted <- [
          "Source seed",
          "Source reply",
          "Latency 8 ms",
          "Invalid reply",
          "Different task"
        ] do
      refute after_failure =~ omitted
    end

    assert length(assistant_texts(source.id)) == 3
    assert {:ok, edited} = Routines.update({"routine", config["id"]}, %{"prompt" => "New check"})
    {changed, new_prompt} = task_check(edited, healthy.("New observation"))
    assert new_prompt == Synapsis.Agent.Automation.Monitor.prompt(changed, "New check")
    assert changed.metadata["automation_context"]["status"] == "empty"
    assert delivery(changed)["suppression_reason"] == "baseline"
  end

  test "history-only task context preserves final answer bytes and omits prior tool calls", ctx do
    fixture = fixture(ctx.tmp_dir)
    source = source(fixture)
    config = config(fixture, source, "task", "none", %{"automation_origin" => nil})
    id = config["id"]
    assert {:ok, run} = Routines.trigger({"routine", id})
    assert_receive {:automation_wire, false, request, _handler}, 5_000
    assert user_texts(request) == [config["prompt"]]
    first = completed(run, fixture)
    assert delivery(first)["status"] == "suppressed"

    assert {:ok, next} = Routines.trigger({"routine", id})
    assert_receive {:automation_wire, false, request, _handler}, 5_000
    assert [prompt] = user_texts(request)
    assert String.ends_with?(prompt, "\n\n" <> config["prompt"])
    assert prompt =~ Formata.JSON.encode!(@result)
    refute prompt =~ "automation-delivery-effect.txt"
    assert next.prompt == first.prompt
    second = completed(next, fixture)
    assert second.session_id != first.session_id
    assert delivery(second)["status"] == "suppressed"
    assert File.read!(Path.join(ctx.tmp_dir, "automation-delivery-effect.txt")) == "effecteffect"
    assert assistant_texts(source.id) == []
  end

  test "a large successful observation is bounded at a UTF-8 boundary in the next request", ctx do
    fixture = fixture(ctx.tmp_dir, monitor: true)
    config = config(fixture, source(fixture), "task", "on_change")
    prefix = String.duplicate("界", 1365)
    summary = prefix <> "🙂tail"
    {first, _} = task_check(config, %{"status" => "ok", "key" => "service", "summary" => summary})
    assert first.summary == summary
    assert delivery(first)["suppression_reason"] == "baseline"

    {second, prompt} =
      task_check(config, %{"status" => "ok", "key" => "service", "summary" => "Next"})

    assert String.valid?(prompt)
    assert prompt =~ Formata.JSON.encode!(prefix)
    refute prompt =~ "tail"
    assert second.metadata["automation_context"]["truncated"] == true
    assert delivery(second)["suppression_reason"] == "unchanged"
  end

  test "invalid answers fail the check and only a confirmed healthy answer reports recovery",
       ctx do
    fixture = fixture(ctx.tmp_dir, monitor: true)
    source = source(fixture)
    config = config(fixture, source, "isolated", "on_change")

    for {answer, status, delivery_status} <- [
          {%{}, "failed", "delivered"},
          {%{"status" => "ok", "summary" => "Missing key"}, "failed", "suppressed"},
          {%{"status" => "ok", "key" => "good", "summary" => "Ready"}, "completed", "delivered"}
        ] do
      assert {:ok, submitted} = Routines.trigger({"routine", config["id"]})
      assert_receive {:monitor_request, _request, handler}, 5_000
      send(handler, {:result, answer})
      assert {:ok, run} = wait_for_run(submitted.id, status)
      assert %{"status" => ^delivery_status} = delivery(run)
      assert history_delivery(fixture, config, run)["status"] == delivery_status
      if status == "failed", do: assert(run.error =~ "invalid_monitor_result")
    end

    assert [
             "Check failed · Native automation delivery\nSee run history for details.",
             "Recovered · Native automation delivery\nReady"
           ] = assistant_texts(source.id)

    assert requests(fixture, "source-model") == []
  end

  test "boot recovers a committed check failure once without another execution or open chat",
       ctx do
    fixture = fixture(ctx.tmp_dir)
    source = source(fixture)
    config = config(fixture, source, "isolated", "on_change")
    assert :ok = DynamicSupervisor.stop_session(source.id)
    run = monitor_run(config)

    # Stop between the terminal transaction and the normal delivery task.
    assert {:ok, failed} = Runs.mark_failed(run, "provider unavailable")
    assert failed.metadata["automation_delivery"]["notification_reason"] == "failed"
    assert {:ok, pending, _} = Synapsis.AutomationMonitor.pending_page()
    assert failed.id in pending
    assert %{"status" => "pending"} = history_delivery(fixture, config, failed)
    assert [] == Sessions.get_messages(source.id)
    supervisor = start_supervised!(Task.Supervisor)
    deps = %{runs: Runs, sessions: Sessions, run_events: Synapsis.Agent.RunEvents}
    assert {:ok, [], 0, []} = Synapsis.Agent.Daemon.Recovery.run(deps, 1, supervisor, 2_000)

    assert {:ok, :received} =
             wait_for(fn ->
               if length(assistant_texts(source.id)) == 1, do: {:ok, :received}, else: :retry
             end)

    assert ["Check failed · Native automation delivery\nSee run history for details."] =
             assistant_texts(source.id)

    assert %{"status" => "delivered", "message_id" => message_id} =
             history_delivery(fixture, config, failed)

    assert {:ok, remaining, _} = Synapsis.AutomationMonitor.pending_page()
    refute failed.id in remaining
    assert :ok = DynamicSupervisor.stop_session(source.id)
    assert :ok = Execution.recover_notifications(Sessions)
    assert {:ok, %{"message_id" => ^message_id}} = Execution.deliver(failed, Sessions, 5_000)
    assert [%{id: ^message_id}] = Sessions.get_messages(source.id)
    assert requests(fixture, "source-model") == []
    assert requests(fixture, "automation-model") == []
  end

  test "a quiet check retries an unacknowledged notice and recovery cannot overtake it", ctx do
    fixture = fixture(ctx.tmp_dir)
    source = source(fixture)
    config = config(fixture, source, "isolated", "on_change")

    assert {:ok, failed} = Runs.mark_failed(monitor_run(config), "timeout")

    assert {:error, :automation_delivery_unknown_outcome} =
             Execution.deliver(failed, UnavailableChat, 1_000)

    assert %{"status" => "unknown_outcome"} = history_delivery(fixture, config, failed)
    assert [] == assistant_texts(source.id)
    assert {:ok, quiet} = Runs.mark_failed(monitor_run(config), "offline")

    assert {:ok, %{"suppression_reason" => "unchanged"}} =
             Execution.deliver(quiet, Sessions, 5_000)

    assert %{"status" => "delivered"} = history_delivery(fixture, config, failed)
    assert [failure] = assistant_texts(source.id)
    assert failure =~ "Check failed"

    alert = monitor_result(config, "alert", "Offline")
    recovered = monitor_result(config, "ok", "Online")

    assert {:error, :automation_delivery_unknown_outcome} =
             Execution.deliver(recovered, UnavailableChat, 1_000)

    assert [^failure] = assistant_texts(source.id)
    assert :ok = DynamicSupervisor.stop_session(source.id)
    assert :ok = Execution.recover_notifications(Sessions)
    assert :ok = Execution.recover_notifications(Sessions)
    assert {:ok, %{"status" => "delivered"}} = Execution.deliver(recovered, Sessions, 5_000)

    assert [
             ^failure,
             "Alert · Native automation delivery\nOffline",
             "Recovered · Native automation delivery\nOnline"
           ] = assistant_texts(source.id)

    for run <- [alert, recovered] do
      assert %{"status" => "delivered"} = history_delivery(fixture, config, run)
    end

    assert requests(fixture, "source-model") == []
    assert requests(fixture, "automation-model") == []
  end

  test "a busy source accepts one deferred alert and history follows the durable receipt", ctx do
    fixture = fixture(ctx.tmp_dir, stream_source: true, monitor: true)
    source = source(fixture)
    config = config(fixture, source, "isolated", "on_change")
    assert :ok = Worker.send_message(source.id, "Source active prompt")
    assert_receive {:source_streaming, handler}, 5_000
    assert {:ok, submitted} = Routines.trigger({"routine", config["id"]})
    assert_receive {:monitor_request, _, monitor}, 5_000
    send(monitor, {:result, %{"status" => "alert", "key" => "down", "summary" => "Offline"}})
    assert {:ok, completed} = wait_for_run(submitted.id, "completed")
    assert %{"status" => "deferred", "message_id" => id} = delivery(completed)
    assert history_delivery(fixture, config, completed)["status"] == "deferred"
    assert {:ok, pending, _} = Synapsis.AutomationMonitor.pending_page()
    assert completed.id in pending
    assert :ok = Execution.recover_notifications(Sessions)
    assert assistant_texts(source.id) == []
    send(handler, :continue_source_execution)

    assert {:ok, :delivered} =
             wait_for(fn ->
               case history_delivery(fixture, config, completed) do
                 %{"status" => "delivered", "message_id" => ^id} -> {:ok, :delivered}
                 _ -> :retry
               end
             end)

    assert {:ok, remaining, _} = Synapsis.AutomationMonitor.pending_page()
    refute completed.id in remaining
    assert length(Enum.filter(Sessions.get_messages(source.id), &(&1.id == id))) == 1
    assert length(requests(fixture, "source-model")) == 1
  end

  test "current context and announce retain the submitted origin and actual provider overrides",
       ctx do
    fixture = fixture(ctx.tmp_dir, hold_automation: true)
    source = source(fixture)
    other = source(fixture)
    seed_source(source)
    authored = "  Authored automation\nkeep exact bytes  "
    config = config(fixture, source, "current", "announce", %{"prompt" => authored})
    assert {:ok, submitted} = Routines.trigger({"routine", config["id"]})
    assert submitted.metadata["automation_origin"] == origin(fixture, source)
    assert submitted.metadata["retained"] == %{"trace" => "original"}
    assert submitted.provider == fixture.automation_provider
    assert submitted.model == "automation-model"
    assert_receive {:automation_wire, false, request, handler}, 5_000

    expected =
      "Recent conversation:\n- User: Source seed\n- Assistant: Source reply\n\n" <> authored

    assert user_texts(request) == [expected]
    assert request["model"] == "automation-model"

    assert {:ok, _} =
             Routines.update({"routine", config["id"]}, %{
               "automation_origin" => origin(fixture, other),
               "session_target" => "isolated",
               "delivery" => %{"mode" => "none"},
               "prompt" => "Replacement prompt"
             })

    send(handler, :continue_automation_execution)
    completed = completed(submitted, fixture)
    assert completed.metadata["automation_origin"] == origin(fixture, source)
    assert completed.metadata["session_target"] == "current"
    assert completed.metadata["delivery"] == %{"mode" => "announce"}
    assert completed.metadata["automation_context"]["status"] == "available"
    assert completed.metadata["automation_context"]["source_session_id"] == source.id
    assert completed.session_id not in [source.id, other.id]

    assert {:ok, delivered} =
             wait_for(fn ->
               if @result in assistant_texts(source.id), do: {:ok, :delivered}, else: :retry
             end)

    assert delivered == :delivered
    assert assistant_texts(source.id) == ["Source reply", @result]
    assert Sessions.get_messages(other.id) == []
    assert delivery(completed)["status"] == "delivered"
    assert delivery(completed)["source_session_id"] == source.id
    assert requests(fixture, "source-model") |> length() == 1
    assert {:ok, turns} = Store.list_turns(source.id)
    assert List.last(turns).parts == [%{type: "text", text: @result}]
    receipt = history_delivery(fixture, config, completed)
    assert receipt["status"] == "delivered"
    assert receipt["message_id"] == List.last(turns).id

    [{old_worker, _}] = Registry.lookup(Synapsis.Session.Registry, source.id)
    assert :ok = DynamicSupervisor.stop_session(source.id)
    assert :ok = Sessions.ensure_running(source.id)
    [{new_worker, _}] = Registry.lookup(Synapsis.Session.Registry, source.id)
    assert old_worker != new_worker
    assert history_delivery(fixture, config, completed) == receipt
    assert :ok = Worker.send_message(source.id, "Recall after automation")
    assert_receive {:source_wire, replay, _handler}, 5_000
    assert {"assistant", @result} in wire_texts(replay)
    assert_receive {:run_event, %{type: "session.completed"}}, 10_000
    assert Enum.count(assistant_texts(source.id), &(&1 == @result)) == 1
    assert File.read!(Path.join(ctx.tmp_dir, "automation-delivery-effect.txt")) == "effect"
  end

  test "isolated execution omits source context and none suppresses source delivery", ctx do
    fixture = fixture(ctx.tmp_dir)
    source = source(fixture)
    seed_source(source)
    authored = "Isolated authored prompt\nunchanged  "
    config = config(fixture, source, "isolated", "none", %{"prompt" => authored})
    assert {:ok, run} = Routines.trigger({"routine", config["id"]})
    assert_receive {:automation_wire, false, request, _handler}, 5_000
    assert user_texts(request) == [authored]
    completed = completed(run, fixture)
    assert completed.session_id != source.id
    assert completed.metadata["automation_context"]["status"] == "omitted"
    assert delivery(completed)["status"] == "suppressed"
    assert history_delivery(fixture, config, completed)["status"] == "suppressed"
    assert {:ok, visible, []} = Sessions.list_sidebar(fixture.agent.name, 50)
    assert MapSet.new(visible, & &1.id) == MapSet.new([source.id, completed.session_id])
    assert assistant_texts(source.id) == ["Source reply"]
    assert length(requests(fixture, "source-model")) == 1
  end

  test "a real heartbeat-kind at timer uses an empty exact source and announces after retirement",
       ctx do
    fixture = fixture(ctx.tmp_dir)
    source = source(fixture)
    assert {:ok, %{context: nil}} = Sessions.automation_context(source.id)

    target =
      DateTime.utc_now() |> DateTime.add(2_000, :millisecond) |> DateTime.truncate(:millisecond)

    config =
      config(fixture, source, "current", "announce", %{
        "kind" => "heartbeat",
        "schedule" => %{"kind" => "at", "at" => DateTime.to_iso8601(target)}
      })

    assert :ok = LocalScheduler.reload()

    assert {:ok, run} =
             wait_for(
               fn ->
                 case Enum.find(Runs.list_recent(limit: 100), &(&1.routine_id == config["id"])) do
                   nil -> :retry
                   run -> {:ok, run}
                 end
               end,
               10_000
             )

    completed = completed(run, fixture)
    assert completed.kind == "heartbeat"
    assert DateTime.compare(completed.scheduled_for, target) == :eq
    assert completed.metadata["automation_origin"] == origin(fixture, source)

    assert completed.metadata["automation_context"]["status"] == "empty",
           "context: #{inspect(completed.metadata["automation_context"])}; source: #{inspect(Sessions.automation_context(source.id))}"

    assert completed.provider == fixture.automation_provider
    assert completed.model == "automation-model"

    assert {:ok, :retired} =
             wait_for(fn ->
               if Enum.all?(ConfigStore.list(:routine), &(&1["id"] != config["id"])),
                 do: {:ok, :retired},
                 else: :retry
             end)

    assert delivery(completed)["status"] == "delivered"
    assert assistant_texts(source.id) == [@result]
    assert requests(fixture, "source-model") == []
    assert {:ok, ^completed} = Runs.fetch(run.id)
  end

  test "active source context stays detached and completed announce defers before the next queued prompt",
       ctx do
    fixture = fixture(ctx.tmp_dir, stream_source: true)
    source = source(fixture)
    assert :ok = Worker.send_message(source.id, "Source active prompt")
    assert_receive {:source_streaming, handler}, 5_000
    assert_receive {"text_delta", %{text: "Source live fragment"}}, 5_000
    [{source_worker, _}] = Registry.lookup(Synapsis.Session.Registry, source.id)
    {_, data} = :sys.get_state(source_worker)
    pointer = SessionAdapter.automation_snapshot(data.runtime_pid, 5_000)
    before = Backplane.AgentRuntime.Conversation.status(pointer.root).messages
    config = config(fixture, source, "current", "announce")
    assert {:ok, run} = Routines.trigger({"routine", config["id"]})
    assert_receive {:automation_wire, false, request, _handler}, 5_000
    [prompt] = user_texts(request)

    assert String.starts_with?(
             prompt,
             "Recent conversation:\n- User: Source active prompt\n- Assistant: Source live fragment\n\n"
           )

    completed = completed(run, fixture)
    assert completed.session_id != source.id
    assert delivery(completed)["status"] == "deferred"
    deferred = history_delivery(fixture, config, completed)
    assert deferred["status"] == "deferred"
    assert Backplane.AgentRuntime.Conversation.status(pointer.root).messages == before
    assert assistant_texts(source.id) == []
    assert :ok = Worker.send_message(source.id, "Queued source followup")
    send(handler, :continue_source_execution)
    assert_receive {:source_wire, following, _handler}, 5_000
    texts = wire_texts(following)

    assert Enum.find_index(texts, &(&1 == {"assistant", @result})) <
             Enum.find_index(texts, &(&1 == {"user", "Queued source followup"}))

    assert_receive {:run_event, %{type: "session.completed"}}, 10_000
    assert_receive {:run_event, %{type: "session.completed"}}, 10_000

    assert {:ok, :flushed} =
             wait_for(fn ->
               if @result in assistant_texts(source.id), do: {:ok, :flushed}, else: :retry
             end)

    assert Enum.count(assistant_texts(source.id), &(&1 == @result)) == 1
    assert length(requests(fixture, "source-model")) == 2
    settled = history_delivery(fixture, config, completed)
    assert settled["status"] == "delivered"
    assert is_binary(settled["message_id"])
    assert settled["message_id"] == deferred["message_id"]
    assert {:ok, ^completed} = Runs.fetch(completed.id)
  end

  defp task_check(config, result, status \\ "completed") do
    assert {:ok, submitted} = Routines.trigger({"routine", config["id"]})
    assert_receive {:monitor_request, request, handler}, 5_000
    send(handler, {:result, result})
    assert [prompt] = user_texts(request)
    assert {:ok, run} = wait_for_run(submitted.id, status)
    assert run.prompt == config["prompt"]
    {run, prompt}
  end

  defp history_delivery(fixture, config, run) do
    assert {:ok, %{runs: [entry]}} =
             Synapsis.RoutineRuns.page(fixture.agent.name, "routine", config["id"],
               run_id: run.id
             )

    assert entry.id == run.id
    entry.automation_delivery
  end

  defp monitor_run(config) do
    id = config["id"]

    assert {:ok, run} =
             Runs.create(%{
               kind: "schedule",
               source: "scheduler",
               assistant_name: config["agent_name"],
               status: "running",
               routine_id: id,
               prompt: config["prompt"],
               metadata:
                 Execution.metadata(config, %{
                   "automation_ref" => %{"source" => "routine", "id" => id},
                   "routine_name" => config["name"]
                 })
             })

    run
  end

  defp monitor_result(config, status, summary) do
    run = monitor_run(config)
    json = Formata.JSON.encode!(%{"status" => status, "key" => "service", "summary" => summary})
    assert {:ok, ^summary, signal} = Synapsis.Agent.Automation.Monitor.result(run, json)

    assert {:ok, terminal} =
             Runs.mark_completed(run, summary, %{
               metadata: Map.put(run.metadata, "automation_signal", signal)
             })

    terminal
  end

  defp origin(fixture, source), do: %{"agent_id" => fixture.agent.id, "session_id" => source.id}

  defp config(fixture, source, target, mode, extra \\ %{}) do
    assert {:ok, saved} =
             ConfigStore.put(
               :routine,
               Map.merge(
                 %{
                   "id" => Ecto.UUID.generate(),
                   "name" => "Native automation delivery",
                   "kind" => "schedule",
                   "enabled" => true,
                   "schedule" => %{
                     "kind" => "every",
                     "everyMs" => 600_000,
                     "anchorMs" => System.system_time(:millisecond) + 600_000
                   },
                   "agent_name" => fixture.agent.name,
                   "tool_profile" => "native_agent",
                   "provider" => fixture.automation_provider,
                   "model" => "automation-model",
                   "prompt" => "Perform the automation effect",
                   "max_runtime_ms" => 30_000,
                   "automation_contract_version" => 1,
                   "automation_origin" => origin(fixture, source),
                   "session_target" => target,
                   "wake_mode" => "now",
                   "delivery" => %{"mode" => mode},
                   "metadata" => %{
                     "retained" => %{"trace" => "original"},
                     "automation_origin" => %{"session_id" => "untrusted metadata"}
                   }
                 },
                 extra
               )
             )

    saved
  end

  defp completed(run, fixture) do
    assert {:ok, completed} = wait_for_run(run.id, "completed")
    assert completed.summary == @result
    assert completed.tool_profile == "native_agent"
    assert completed.capability_snapshot["agent_id"] == fixture.agent.id
    assert completed.capability_snapshot["tool_names"] == ["exec_command"]

    assert [%ToolResult{is_error: false} = result] =
             for(
               message <- Sessions.get_messages(completed.session_id),
               %ToolResult{} = part <- message.parts,
               do: part
             )

    assert_receive {:automation_wire, true, following, _handler}, 5_000

    assert %{
             "type" => "function_call_output",
             "call_id" => result.tool_use_id,
             "output" => result.content
           } in following[
             "input"
           ]

    assert {:ok, turns} = Store.list_turns(completed.session_id)

    assert Enum.any?(
             for(turn <- turns, part <- turn.parts, do: part),
             &(&1[:type] == "tool_result" and &1[:content] == result.content)
           )

    completed
  end

  defp delivery(run) do
    assert {:ok, event} =
             wait_for(fn ->
               case Synapsis.AgentEvents.list(work_id: run.id, event_type: "automation.delivery") do
                 [event] -> {:ok, event}
                 _ -> :retry
               end
             end)

    event.payload
  end

  defp seed_source(source) do
    assert :ok = Worker.send_message(source.id, "Source seed")
    assert_receive {:source_wire, _request, _handler}, 5_000
    assert_receive {:run_event, %{type: "session.completed"}}, 10_000
  end

  defp source(fixture) do
    assert {:ok, session} =
             Sessions.create(fixture.agent.name, %{
               agent: fixture.agent.name,
               config: %{
                 "workspace_path" => fixture.root,
                 "subagents" => false,
                 "memory_context" => false
               }
             })

    assert :ok = Phoenix.PubSub.subscribe(Synapsis.PubSub, "session:#{session.id}")
    on_exit(fn -> Sessions.delete(session.id) end)
    session
  end

  defp assistant_texts(id),
    do:
      for(
        %{role: "assistant", parts: parts} <- Sessions.get_messages(id),
        %Text{content: text} <- parts,
        do: text
      )

  defp user_texts(request), do: for({"user", text} <- wire_texts(request), do: text)

  defp wire_texts(request),
    do: Enum.map(request["input"], &{&1["role"], content(&1["content"])})

  defp content(text) when is_binary(text), do: text

  defp content(blocks) when is_list(blocks),
    do: Enum.map_join(blocks, "", &Map.get(&1, "text", ""))

  defp content(_), do: ""

  defp requests(fixture, model),
    do: Agent.get(fixture.log, &Enum.filter(&1, fn request -> request["model"] == model end))

  defp fixture(root, opts \\ []) do
    http = Gaoxy.Test.open()
    provider = "automation-execution-#{Ecto.UUID.generate()}"
    override = provider <> "-override"
    owner = self()
    log = start_supervised!({Agent, fn -> [] end})

    for name <- [provider, override] do
      assert :ok =
               Synapsis.Provider.Registry.register(name, %{
                 type: "openai",
                 api_key: "test-key",
                 base_url: String.trim_trailing(Gaoxy.Test.url(http), "/")
               })
    end

    assert {:ok, agent} =
             Synapsis.AgentConfigs.create(%{
               name: provider,
               provider: provider,
               model: "source-model",
               tools: ["exec_command"],
               tool_contract_version: 1,
               config: %{"workspace_path" => root}
             })

    Gaoxy.Test.stub(http, "POST", "/v1/responses", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Formata.JSON.decode!(body)
      Agent.update(log, &(&1 ++ [request]))
      target? = request["model"] == "automation-model"
      following? = Enum.any?(request["input"], &(&1["type"] == "function_call_output"))

      cond do
        target? and opts[:monitor] == true ->
          send(owner, {:monitor_request, request, self()})

          receive do
            {:result, observation} ->
              DeterministicProvider.send_sse(conn, [
                DeterministicProvider.text_chunk(Formata.JSON.encode!(observation)),
                DeterministicProvider.finish_chunk("stop")
              ])
          after
            5_000 -> raise "monitor fixture was not released"
          end

        target? ->
          send(owner, {:automation_wire, following?, request, self()})

          if not following? and opts[:hold_automation] do
            receive do
              :continue_automation_execution -> :ok
            after
              15_000 -> raise "automation fixture was not released"
            end
          end

          chunks =
            if following? do
              [
                DeterministicProvider.text_chunk(@result),
                DeterministicProvider.finish_chunk("stop")
              ]
            else
              [
                DeterministicProvider.tool_call_chunk("exec_command", "automation-effect", %{
                  "cmd" => "printf effect >> automation-delivery-effect.txt",
                  "login" => false,
                  "yield_time_ms" => 1000
                }),
                DeterministicProvider.finish_chunk("tool_calls")
              ]
            end

          DeterministicProvider.send_sse(conn, chunks)

        opts[:stream_source] == true and List.last(user_texts(request)) == "Source active prompt" ->
          conn =
            conn
            |> Plug.Conn.put_resp_content_type("text/event-stream")
            |> Plug.Conn.send_chunked(200)

          {:ok, conn} =
            Plug.Conn.chunk(
              conn,
              "data: #{Formata.JSON.encode!(DeterministicProvider.text_chunk("Source live fragment"))}\n\n"
            )

          send(owner, {:source_streaming, self()})

          receive do
            :continue_source_execution -> :ok
          after
            15_000 -> raise "source fixture was not released"
          end

          DeterministicProvider.send_sse(conn, [DeterministicProvider.finish_chunk("stop")])

        true ->
          send(owner, {:source_wire, request, self()})

          DeterministicProvider.send_sse(conn, [
            DeterministicProvider.text_chunk("Source reply"),
            DeterministicProvider.finish_chunk("stop")
          ])
      end
    end)

    on_exit(fn ->
      for config <- ConfigStore.list(:routine),
          config["agent_name"] == agent.name,
          do: ConfigStore.delete(:routine, config["id"])

      LocalScheduler.reload()

      for run <- Runs.list_recent(limit: 100),
          run.assistant_name == agent.name,
          is_binary(run.session_id),
          do: Sessions.delete(run.session_id)

      Synapsis.AgentConfigs.delete(agent)
      for name <- [provider, override], do: Synapsis.Provider.Registry.unregister(name)
    end)

    %{agent: agent, root: root, log: log, automation_provider: override}
  end
end
