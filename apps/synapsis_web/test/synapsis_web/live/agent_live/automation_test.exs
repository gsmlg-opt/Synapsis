defmodule SynapsisWeb.AgentLive.AutomationTest do
  use SynapsisWeb.ConnCase

  alias Synapsis.Agent.{Daemon, Routines, Runs}
  alias Synapsis.Agent.Heartbeat.LocalScheduler
  alias Synapsis.AgentConfigs
  alias Synapsis.Config.Store
  alias Synapsis.Session.Store, as: SessionStore

  test "Automation opens from Agent settings and lists the stored schedule and result", %{
    conn: conn
  } do
    agent = create_agent()
    other = create_agent()
    routine = store_routine(agent.name, %{"last_status" => "completed"})
    foreign = store_routine(other.name)
    {:ok, parent, _html} = live(conn, ~p"/agent/agents/#{agent.id}/config")

    parent |> element("nav[aria-label='Agent settings'] a", "Automation") |> render_click()
    assert_patch(parent, ~p"/agent/agents/#{agent.id}/config/automation")

    view = automation_child(parent, agent)
    assert has_element?(view, row(routine), "Next run")
    assert has_element?(view, row(routine), "2035-01-01 01:00:00 UTC")
    assert has_element?(view, row(routine), "Last result")
    assert has_element?(view, row(routine), "completed")
    refute has_element?(view, row(foreign))
    refute has_element?(parent, "[data-form-id='agent-config-form']")

    Store.merge_existing(:routine, routine["id"], %{"last_status" => "failed"})
    Synapsis.Agent.RunEvents.publish_routine_updated(Map.put(routine, "source", "routine"))
    assert has_element?(view, row(routine), "failed")
  end

  test "Add schedule binds the current Agent and accepts one-time and recurring execution", %{
    conn: conn
  } do
    agent = create_agent()
    other = create_agent()
    view = open_automation(conn, agent)

    for {time, expected} <- [
          {" 0 1 * * * ", "0 1 * * *"},
          {"2035-01-01T09:00:00+08:00", %{"kind" => "at", "at" => "2035-01-01T01:00:00Z"}}
        ] do
      view |> element("button", "Add schedule") |> render_click()
      assert has_element?(view, "#agent-schedule-form input[name='routine[schedule]']")
      assert has_element?(view, "#agent-schedule-form textarea[name='routine[prompt]']")
      refute has_element?(view, "#agent-schedule-form [name='routine[agent_name]']")
      refute has_element?(view, "#agent-schedule-form [name='routine[name]']")

      prompt = "Scheduled #{System.unique_integer([:positive])}"

      render_submit(view, "save_schedule", %{
        "routine" => %{"schedule" => time, "prompt" => prompt, "agent_name" => other.name}
      })

      assert render_async(view, 2_000) =~ "Schedule added"
      assert routine = Enum.find(Routines.list(), &(&1["prompt"] == prompt))
      cleanup_routine(routine["id"])
      assert routine["agent_name"] == agent.name
      assert routine["enabled"]
      assert routine["tool_profile"] == "native_agent"
      assert routine["schedule"] == expected
      assert has_element?(view, row(routine), prompt)
    end
  end

  test "invalid times retain the form without creating a schedule", %{conn: conn} do
    agent = create_agent()
    view = open_automation(conn, agent)
    view |> element("button", "Add schedule") |> render_click()

    view
    |> form("#agent-schedule-form", %{
      "routine" => %{"schedule" => "2000-01-01T09:00:00+08:00", "prompt" => "Check status"}
    })
    |> render_submit()

    assert has_element?(view, "[role='alert']", "future execution time")
    assert has_element?(view, "#agent-schedule-form textarea", "Check status")
    refute Enum.any?(Routines.list(), &(&1["agent_name"] == agent.name))
  end

  test "Notify on change binds a recurring check to a selected active chat for this Agent", %{
    conn: conn
  } do
    agent = create_agent()
    other = create_agent()
    chat = chat(agent, "My chat")
    foreign = chat(other, "Other chat")
    archived = chat(agent, "Old chat")
    assert :ok = SessionStore.set_archived(archived, true)
    chat(agent, "Detached run", %{"daemon_run_id" => Ecto.UUID.generate()})
    chat(agent, "Voice chat", %{"agent_kind" => "voice"})

    view = open_automation(conn, agent)
    view |> element("button", "Add schedule") |> render_click()
    render_async(view)
    refute has_element?(view, "#routine_session_id")

    params = %{
      "schedule" => "*/5 * * * *",
      "prompt" => "Check service",
      "delivery" => "on_change"
    }

    view |> form("#agent-schedule-form", %{"routine" => params}) |> render_change()
    render_async(view)
    assert has_element?(view, "#routine_session_id option[value='#{chat}']", "My chat")

    for label <- ["Other chat", "Old chat", "Detached run", "Voice chat"] do
      refute has_element?(view, "#routine_session_id option", label)
    end

    for invalid <- [foreign, archived, ""] do
      render_submit(view, "save_schedule", %{"routine" => Map.put(params, "session_id", invalid)})
      assert render_async(view) =~ "Choose an active chat"
    end

    params = Map.put(params, "session_id", chat)
    assert :ok = SessionStore.set_archived(chat, true)
    render_submit(view, "save_schedule", %{"routine" => params})
    assert render_async(view) =~ "Choose an active chat"
    assert :ok = SessionStore.set_archived(chat, false)
    once = Map.put(params, "schedule", "2035-01-01T01:00:00Z")
    render_submit(view, "save_schedule", %{"routine" => once})
    assert render_async(view) =~ "recurring UTC cron schedule"
    refute Enum.any?(Routines.list(), &(&1["agent_name"] == agent.name))
    view |> form("#agent-schedule-form", %{"routine" => params}) |> render_submit()
    assert render_async(view) =~ "Schedule added"
    [routine] = Enum.filter(Routines.list(), &(&1["agent_name"] == agent.name))
    cleanup_routine(routine["id"])
    assert routine["automation_origin"] == %{"agent_id" => agent.id, "session_id" => chat}
    assert routine["session_target"] == "isolated"
    assert routine["delivery"] == %{"mode" => "on_change"}
    assert routine["schedule"]["expr"] == "*/5 * * * *"
    assert has_element?(view, row(routine), "Notify on change")

    assert has_element?(
             view,
             "#{row(routine)} a[href='/agent/agents/#{agent.name}/sessions/#{chat}']",
             "Open chat"
           )
  end

  test "run history shows quiet checks, pages back and isolates the selected Agent", %{conn: conn} do
    agent = create_agent()
    routine = store_routine(agent.name)
    other = store_routine(create_agent().name)
    view = open_automation(conn, agent)
    execution = Ecto.UUID.generate()

    for n <- 1..12 do
      assert {:ok, _} =
               Runs.create(%{
                 kind: "schedule",
                 status: "completed",
                 assistant_name: agent.name,
                 prompt: "Check service",
                 session_id: if(n == 12, do: execution),
                 summary: if(n == 12, do: "Result 12.\n  Detail.", else: "Result #{n}."),
                 finished_at: DateTime.add(~U[2026-01-01 00:00:00.000000Z], n, :second),
                 metadata: %{
                   "automation_ref" => %{"source" => "routine", "id" => routine["id"]},
                   "automation_delivery" => %{
                     "mode" => "on_change",
                     "status" => "suppressed",
                     "suppression_reason" => if(n == 1, do: "baseline", else: "unchanged")
                   }
                 }
               })
    end

    render_click(view, "run_history", %{"source" => "routine", "id" => other["id"]})
    assert render_async(view) =~ "Unable to load run history"
    refute has_element?(view, "section[aria-label='Run history']")
    view |> element("#{row(routine)} button", "Run history") |> render_click()
    html = render_async(view)

    assert html
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("section[aria-label='Run history'] li:first-child p")
           |> LazyHTML.text() == "Result 12.\n  Detail."

    assert has_element?(
             view,
             "a[href='/agent/agents/#{agent.name}/sessions/#{execution}']",
             "View run"
           )

    assert html =~ "Quiet · Unchanged"
    refute html =~ "Result 1."
    view |> element("button", "Older runs") |> render_click()
    assert render_async(view) =~ "Quiet · Initial result"
    refute has_element?(view, "section[aria-label='Run history'] a")
    refute has_element?(view, "button", "Older runs")
    view |> element("button", "Refresh history") |> render_click()
    assert render_async(view) =~ "Result 12."
    view |> element("button", "Close") |> render_click()
    refute has_element?(view, "section[aria-label='Run history']")
  end

  test "Run now queues the assigned routine and enable state is persisted per Agent", %{
    conn: conn
  } do
    agent = create_agent()
    other = create_agent()
    routine = store_routine(agent.name)
    id = routine["id"]
    foreign = store_routine(other.name)
    view = open_automation(conn, agent)
    Phoenix.PubSub.subscribe(Synapsis.PubSub, "agent:daemon")

    for event <- ["run_schedule", "set_schedule_enabled"] do
      render_click(view, event, %{
        "source" => "routine",
        "id" => foreign["id"],
        "enabled" => "false"
      })

      assert render_async(view, 2_000) =~ "no longer assigned"
    end

    assert {:ok, %{"enabled" => true}} = Routines.get({"routine", foreign["id"]})

    view |> element("#{row(routine)} button", "Disable") |> render_click()
    assert render_async(view, 2_000) =~ "Automation disabled"
    assert {:ok, %{"enabled" => false}} = Routines.get({"routine", id})
    assert has_element?(view, "#{row(routine)} button[phx-click='run_schedule'][disabled]")

    view |> element("#{row(routine)} button", "Enable") |> render_click()
    assert render_async(view, 2_000) =~ "Automation enabled"
    assert {:ok, %{"enabled" => true}} = Routines.get({"routine", id})

    view |> element("#{row(routine)} button", "Run now") |> render_click()
    assert render_async(view, 2_000) =~ "Run queued"

    assert_receive {:agent_daemon_event,
                    %{event: "agent.routine.triggered", routine_id: ^id, run_id: run_id}}

    on_exit(fn -> Daemon.cancel(run_id) end)
    assert {:ok, run} = Runs.fetch(run_id)
    assert run.assistant_name == agent.name
    assert run.prompt == routine["prompt"]
  end

  defp open_automation(conn, agent) do
    {:ok, parent, _html} = live(conn, ~p"/agent/agents/#{agent.id}/config/automation")
    automation_child(parent, agent)
  end

  defp automation_child(parent, agent),
    do: find_live_child(parent, "agent-automation-#{agent.id}")

  defp create_agent do
    {:ok, agent} =
      AgentConfigs.create(%{name: "automation-#{System.unique_integer([:positive])}"})

    on_exit(fn -> AgentConfigs.delete(agent) end)
    agent
  end

  defp chat(agent, title, config \\ %{}) do
    id = Ecto.UUID.generate()

    assert :ok =
             SessionStore.put_meta(id, %{
               id: id,
               agent: agent.name,
               title: title,
               config: Map.put(config, "interactive", true)
             })

    on_exit(fn -> SessionStore.delete_session(id) end)
    id
  end

  defp store_routine(agent_name, attrs \\ %{}) do
    id = Ecto.UUID.generate()

    {:ok, routine} =
      Store.put(
        :routine,
        Map.merge(
          %{
            "id" => id,
            "agent_name" => agent_name,
            "name" => "Routine #{id}",
            "prompt" => "Check status",
            "kind" => "schedule",
            "schedule" => "0 1 1 1 *",
            "next_run_at" => "2035-01-01T01:00:00Z",
            "enabled" => true
          },
          attrs
        )
      )

    cleanup_routine(id)
    routine
  end

  defp cleanup_routine(id) do
    on_exit(fn ->
      Store.delete(:routine, id)
      LocalScheduler.reload()
    end)
  end

  defp row(routine), do: "#automation-routine-#{routine["id"]}"
end
