defmodule Synapsis.Agent.Automation.MonitorTest do
  use Synapsis.Agent.DataCase, async: false

  alias Synapsis.Agent.Automation.Monitor
  alias Synapsis.Agent.Runs
  alias Synapsis.AutomationMonitor
  alias Synapsis.Session.Store

  setup do
    session = Ecto.UUID.generate()
    id = Ecto.UUID.generate()
    assert :ok = Store.put_meta(session, %{id: session, agent: "main"})
    on_exit(fn -> Store.delete_session(session) end)

    attrs = %{
      kind: "schedule",
      status: "running",
      source: "scheduler",
      assistant_name: "main",
      routine_id: id,
      prompt: "Check the API",
      metadata: %{
        "automation_contract_version" => 1,
        "automation_ref" => %{"source" => "routine", "id" => id},
        "automation_origin" => %{"agent_id" => Ecto.UUID.generate(), "session_id" => session},
        "delivery" => %{"mode" => "on_change"}
      }
    }

    %{session: session, attrs: attrs}
  end

  test "a changing summary does not change the key, while a new key does", %{attrs: attrs} do
    assert %{"suppression_reason" => "baseline"} = complete(attrs, observation("ok", "1", "v1"))

    assert %{"suppression_reason" => "unchanged"} =
             complete(attrs, observation("ok", "1", "Updated at noon"))

    assert %{"notification_reason" => "changed"} = complete(attrs, observation("ok", "2", "v2"))

    assert %{"notification_reason" => "alert"} =
             complete(attrs, observation("alert", "2", "Offline"))

    assert %{"notification_reason" => "recovered"} =
             complete(attrs, observation("ok", "2", "Online"))
  end

  test "first alert is immediate and a changed task or route gets an independent baseline", %{
    attrs: attrs
  } do
    assert %{"notification_reason" => "alert"} =
             complete(attrs, observation("alert", "down", "Outage"))

    assert %{"suppression_reason" => "baseline"} =
             complete(%{attrs | prompt: "Check another API"}, "new")

    assert %{"suppression_reason" => "baseline"} =
             complete(%{attrs | assistant_name: "other"}, "old")
  end

  test "switching task memory does not repeat an alert or lose its recovery", %{attrs: attrs} do
    fresh = put_in(attrs.metadata["session_target"], "isolated")
    remembered = put_in(attrs.metadata["session_target"], "task")

    assert %{"notification_reason" => "alert"} =
             complete(fresh, observation("alert", "down", "Offline"))

    assert %{"suppression_reason" => "unchanged"} =
             complete(remembered, observation("alert", "down", "Still offline"))

    assert %{"notification_reason" => "recovered"} =
             complete(fresh, observation("ok", "up", "Ready"))
  end

  test "text answers ignore whitespace only and malformed observations cannot signal recovery", %{
    attrs: attrs
  } do
    assert %{"suppression_reason" => "baseline"} = complete(attrs, "  Service healthy ")
    assert %{"suppression_reason" => "unchanged"} = complete(attrs, "Service\n\thealthy")
    assert %{"notification_reason" => "changed"} = complete(attrs, "Service degraded")

    for text <- [
          "",
          " ",
          "{",
          "{}",
          "```json\n{}\n```",
          observation("ok", "", "Good"),
          observation("ok", "ok", " ")
        ] do
      assert {:error, _} = Monitor.result(attrs, text)
    end
  end

  test "a fenced JSON answer compares like the equivalent object", %{attrs: attrs} do
    json = observation("alert", "down", "Unavailable")
    assert %{"notification_reason" => "alert"} = complete(attrs, "```json\n#{json}\n```")
    assert %{"suppression_reason" => "unchanged"} = complete(attrs, json)
    assert %{"notification_reason" => "changed"} = complete(attrs, "Status not known")
  end

  test "a mismatched frozen reference cannot advance another monitor", %{attrs: attrs} do
    run = new_run(%{attrs | routine_id: Ecto.UUID.generate()})
    assert {:ok, failed} = Runs.mark_failed(run, "misrouted")
    refute failed.metadata["automation_delivery"]

    assert %{"suppression_reason" => "baseline"} =
             complete(attrs, observation("ok", "ready", "Ready"))
  end

  test "pending notifications preserve commit order across page boundaries", %{attrs: attrs} do
    runs =
      for n <- 1..35 do
        run = new_run(attrs)
        assert {:ok, terminal} = Runs.mark_completed(run, "state #{n}")
        terminal
      end

    expected = runs |> tl() |> Enum.map(& &1.id)
    assert {:ok, first, cursor} = AutomationMonitor.pending_page()
    assert length(first) == 32
    assert {:ok, rest, nil} = AutomationMonitor.pending_page(cursor)
    assert first ++ rest == expected
    assert {:ok, before, nil} = AutomationMonitor.pending_before(Enum.at(runs, 3))
    assert before == Enum.take(expected, 2)
  end

  test "failed, timed out and interrupted checks alert once until the next good result", %{
    attrs: attrs
  } do
    failed = new_run(attrs)
    assert {:ok, first} = Runs.mark_failed(failed, "unavailable")
    assert first.metadata["automation_delivery"]["notification_reason"] == "failed"
    assert {:ok, timeout} = Runs.mark_timed_out(new_run(attrs), %{error: "another reason"})
    assert timeout.metadata["automation_delivery"]["suppression_reason"] == "unchanged"
    assert {:ok, interrupted} = Runs.mark_interrupted(new_run(attrs), "restart")
    assert interrupted.metadata["automation_delivery"]["suppression_reason"] == "unchanged"
    assert {:ok, cancelled} = Runs.mark_cancelled(new_run(attrs))
    refute Map.has_key?(cancelled.metadata, "automation_delivery")

    assert %{"notification_reason" => "recovered"} =
             complete(attrs, observation("ok", "ok", "Healthy"))
  end

  test "concurrent commits elect one notification and event replay cannot advance the checkpoint",
       %{attrs: attrs} do
    runs = for _ <- 1..3, do: {new_run(attrs), Ecto.UUID.generate()}

    decisions =
      runs
      |> Task.async_stream(
        fn {run, event} ->
          assert {:ok, terminal} = Runs.mark_failed(run, "down", %{event_id: event})
          terminal
        end,
        timeout: 10_000
      )
      |> Enum.map(fn {:ok, run} -> run end)

    assert Enum.count(decisions, &(&1.metadata["automation_delivery"]["status"] == "pending")) ==
             1

    assert Enum.count(decisions, &(&1.metadata["automation_delivery"]["status"] == "suppressed")) ==
             2

    healthy = observation("ok", "ok", "Healthy")
    assert %{"notification_reason" => "recovered"} = complete(attrs, healthy)

    for {{run, event}, terminal} <- Enum.zip(runs, decisions) do
      assert {:ok, ^terminal} = Runs.mark_failed(run, "down", %{event_id: event})
    end

    assert %{"suppression_reason" => "unchanged"} = complete(attrs, healthy)
  end

  test "a failed commit leaves no baseline or notification, and deletion removes queued notices",
       %{attrs: attrs, session: session} do
    run = new_run(attrs)
    Process.put(:synapsis_agent_runs_put_result, {:error, :unavailable})
    assert {:error, :unavailable} = Runs.mark_failed(run, "down")
    Process.delete(:synapsis_agent_runs_put_result)
    assert {:ok, ids, _} = AutomationMonitor.pending_page()
    refute run.id in ids
    assert {:ok, terminal} = Runs.mark_failed(run, "down")
    assert terminal.metadata["automation_delivery"]["status"] == "pending"
    assert {:ok, ids, _} = AutomationMonitor.pending_page()
    assert run.id in ids
    assert :ok = Store.delete_session(session)
    assert {:ok, ids, _} = AutomationMonitor.pending_page()
    refute run.id in ids

    assert %{"status" => "unavailable"} =
             complete(attrs, observation("alert", "down", "Unavailable"))
  end

  defp observation(status, key, summary),
    do: Formata.JSON.encode!(%{"status" => status, "key" => key, "summary" => summary})

  defp new_run(attrs) do
    assert {:ok, run} = Runs.create(attrs)
    run
  end

  defp complete(attrs, text) do
    run = new_run(attrs)
    assert {:ok, summary, signal} = Monitor.result(run, text)

    assert {:ok, terminal} =
             Runs.mark_completed(run, summary, %{
               metadata: Map.put(run.metadata, "automation_signal", signal)
             })

    assert {:ok, ^terminal} = Runs.fetch(run.id)
    terminal.metadata["automation_delivery"]
  end
end
