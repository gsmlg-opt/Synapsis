defmodule Synapsis.Agent.DiagnosticsTest do
  use Synapsis.Agent.DataCase, async: false

  alias Synapsis.Agent.Diagnostics
  alias Synapsis.Agent.Events.RunEvent
  alias Synapsis.AgentRun

  @reporter Backplane.DiagnosticsClient.Reporter
  @now ~U[2026-11-28 00:35:00.000000Z]

  test "projects a coordinator fact from its native revision, sequence and correlations" do
    run = %AgentRun{
      id: "child-run",
      session_id: "session",
      parent_run_id: "parent-run",
      revision: 8,
      kind: "schedule",
      status: "waiting_approval",
      deadline_at: @now,
      prompt: "private user prompt",
      error: "private upstream response"
    }

    waiting =
      RunEvent.new("run.waiting_approval",
        run_id: run.id,
        session_id: run.session_id,
        sequence: 9,
        event_id: "native-event",
        correlation_id: "native-correlation",
        causation_id: "native-cause",
        occurred_at: @now,
        payload: %{"body" => "private event payload"}
      )

    report = Diagnostics.project({:critical, run, waiting})

    assert %{
             "event_type" => "run_waiting",
             "subject" => %{
               "run_id" => "child-run",
               "child_run_id" => "child-run",
               "parent_run_id" => "parent-run",
               "revision" => 8,
               "native_sequence" => 9
             },
             "correlation" => %{
               "correlation_id" => "native-correlation",
               "causation_id" => "native-cause"
             },
             "result" => %{
               "outcome" => "waiting",
               "wait_kind" => "approval",
               "phase" => "run.waiting_approval"
             },
             "evidence" => %{"references" => ["native-event"]}
           } = report

    refute JSON.encode!(report) =~ "private"
  end

  test "keeps session notifications observational and preserves an uncertain native terminal" do
    session =
      RunEvent.new("session.failed",
        session_id: "session",
        run_id: "native",
        payload: %{"message" => "private"}
      )

    assert %{"event_type" => "run_progress", "result" => %{"phase" => "session.failed"}} =
             report = Diagnostics.project({:session, session})

    assert report["subject"]["run_id"] == "native"
    refute Map.has_key?(report["result"], "outcome")

    assert %{
             "event_type" => "run_finished",
             "subject" => %{"run_id" => "native"},
             "result" => %{
               "phase" => "run_cancelled",
               "outcome" => "unknown_outcome",
               "workload" => "session_turn"
             }
           } =
             Diagnostics.project(
               {:native_terminal, "session", "native",
                %{type: :run_cancelled, state: :unknown_outcome}}
             )
  end

  test "provider and tool attempts keep native identifiers without request, result, or error bodies" do
    context =
      Diagnostics.provider_context(
        %{
          run_id: "run",
          turn_id: "turn",
          step_id: "step",
          attempt_id: "attempt",
          messages: "private request"
        },
        %{diagnostics_session_id: "session", provider_config: %{key: "private key"}},
        100
      )

    report =
      Diagnostics.project(
        {:provider, context,
         %{
           type: :response_failed,
           error: %{status: 429, message: "private provider body"}
         }, 125}
      )

    assert %{
             "event_type" => "provider_attempt",
             "duration_us" => 25_000,
             "subject" => %{
               "run_id" => "run",
               "turn_id" => "turn",
               "attempt_id" => "attempt",
               "operation_id" => "step"
             },
             "result" => %{
               "outcome" => "failure",
               "error_class" => "upstream_failure",
               "reason_code" => "http_429"
             },
             "quality" => %{"usage_status" => "unknown"}
           } = report

    successful =
      Diagnostics.project(
        {:provider, context,
         %{type: :response_completed, usage: %{output_tokens: 0, input_tokens: nil}}, 125}
      )

    assert successful["evidence"]["measurements"] == [%{"name" => "output_tokens", "value" => 0}]

    tool =
      Diagnostics.project(
        {:tool, "session", "run",
         %{
           tool_call_id: "tool",
           result: %{error: %{class: :forbidden, message: "private denial"}},
           arguments: "private args"
         }, true}
      )

    assert %{
             "event_type" => "tool_attempt",
             "subject" => %{"tool_invocation_id" => "tool"},
             "result" => %{"outcome" => "rejected", "error_class" => "expected_control_flow"}
           } = tool

    refute JSON.encode!(report) =~ "private"
    refute JSON.encode!(tool) =~ "private"
  end

  test "describes one prepared handoff with explicit parent and child identity" do
    assert %{
             "event_type" => "handoff",
             "subject" => %{
               "session_id" => "session",
               "parent_run_id" => "parent",
               "child_run_id" => "child",
               "attempt_id" => "admission"
             },
             "result" => %{"phase" => "child_prepared"}
           } = Diagnostics.project({:handoff, "session", "parent", "child", "admission"})
  end

  if Code.ensure_loaded?(@reporter) do
    alias Synapsis.Agent.Runs

    @receipt Backplane.DiagnosticsClient.Receipt

    test "the real SDK observes only confirmed run transitions and does not change return values" do
      owner = self()

      sender = fn batch ->
        events = Enum.map(batch["events"], & &1["event"])
        send(owner, {:reports, events})
        receipts = Enum.map(batch["events"], &apply(@receipt, :result, [&1, "stored"]))
        {:ok, apply(@receipt, :response, [:local, batch["batch_id"], receipts])}
      end

      start_supervised!(
        {@reporter,
         [
           source_id: "synapsis-test",
           application: "synapsis",
           interval_ms: 20,
           send_batch: sender
         ]}
      )

      assert {:ok, queued} =
               Runs.create(%{
                 kind: "manual",
                 source: "web",
                 prompt: "private prompt",
                 tool_profile: "read_only"
               })

      assert_receive {:reports, [created]}, 1_000
      assert created["result"]["phase"] == "run.created"
      assert created["subject"]["revision"] == queued.revision

      Process.put(:synapsis_run_events_put_result, {:error, :injected_write_failure})
      assert {:error, :injected_write_failure} = Runs.mark_starting(queued)
      assert Runs.get(queued.id).status == "queued"
      refute_receive {:reports, _}, 150

      Process.delete(:synapsis_run_events_put_result)
      assert {:ok, started} = Runs.mark_starting(queued)
      assert_receive {:reports, [accepted]}, 1_000
      assert accepted["result"]["phase"] == "run.starting"
      assert accepted["subject"]["revision"] == started.revision
      refute JSON.encode!(accepted) =~ "private prompt"
    after
      Process.delete(:synapsis_run_events_put_result)
    end
  end
end
