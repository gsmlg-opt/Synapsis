defmodule SynapsisWeb.SamgitaLiveTest do
  use SynapsisWeb.ConnCase
  import SynapsisWeb.ReactFormHelpers

  alias Synapsis.SamgitaConfig
  alias Synapsis.Samgita.{Devices, Inbox}

  @event %{
    "schema_version" => "1.0",
    "event_id" => "evt-l1",
    "delivery_attempt_id" => "att-1",
    "created_at" => "2026-11-12T00:00:00Z",
    "correlation_id" => "c-1",
    "type" => "task.updated",
    "project_ref" => "p-1",
    "payload" => %{}
  }

  setup do
    for device <- Devices.list(), do: SynapsisSamgita.Inbound.disconnect(device["id"])
    Synapsis.DataCase.clear_config_store(:samgita)
    Synapsis.DataCase.clear_coord("coord/samgita/inbox/")
    SynapsisSamgita.disconnect()
    on_exit(fn -> Synapsis.DataCase.clear_coord("coord/samgita/inbox/") end)
    :ok
  end

  test "renders the page and the appbar entry", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/samgita")
    assert has_element?(view, "h1", "Samgita")
    assert has_element?(view, "header.appbar a[href='/samgita']")
  end

  test "saves the Samgita base url", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/samgita")
    react_form_submit(view, "samgita-url-form", %{"base_url" => "http://10.100.10.28:4870"})
    assert SamgitaConfig.get().base_url == "http://10.100.10.28:4870"
  end

  test "connecting one configured identity does not register other Agents", %{conn: conn} do
    {:ok, selected} = Synapsis.AgentConfigs.create(%{name: "samgita-selected"})
    {:ok, other} = Synapsis.AgentConfigs.create(%{name: "samgita-other"})
    {:ok, disabled} = Synapsis.AgentConfigs.create(%{name: "samgita-disabled", enabled: false})

    on_exit(fn ->
      for device <- Devices.list(), do: SynapsisSamgita.Inbound.disconnect(device["id"])
      for agent <- [selected, other, disabled], do: Synapsis.AgentConfigs.delete(agent)
    end)

    :ok = SamgitaConfig.put_base_url("http://127.0.0.1:1")
    {:ok, view, _html} = live(conn, ~p"/samgita")
    assert has_element?(view, "#samgita-identity option[value='agent:#{selected.id}']")
    refute has_element?(view, "#samgita-identity option[value='agent:#{disabled.id}']")
    react_form_submit(view, "samgita-identity-form", %{"identity" => "agent:#{disabled.id}"})
    render_async(view)
    assert Devices.list() == []
    react_form_submit(view, "samgita-identity-form", %{"identity" => "agent:#{selected.id}"})
    render_async(view)
    assert [%{"source_id" => id, "source_kind" => "agent"}] = Devices.list()
    assert id == selected.id
  end

  test "remembered identities hide tokens and can be disconnected and forgotten independently", %{
    conn: conn
  } do
    {:ok, first} =
      Devices.select("agent", "first", "First identity", "synapsis", "http://127.0.0.1:1")

    {:ok, second} =
      Devices.select("local_agent", "second", "Second identity", "sigma", "http://127.0.0.1:1")

    {:ok, first_token} = Devices.resolve_token(first["id"])
    {:ok, second_token} = Devices.resolve_token(second["id"])
    {:ok, view, html} = live(conn, ~p"/samgita")
    refute html =~ first_token
    refute html =~ second_token
    assert has_element?(view, "#samgita-device-#{first["id"]}", "First identity")
    assert has_element?(view, "#samgita-device-#{second["id"]}", "Second identity")

    view
    |> element("#samgita-device-#{first["id"]} [phx-value-action='disconnect']")
    |> render_click()

    render_async(view)
    assert {:ok, %{"enabled" => false}} = Devices.get(first["id"])
    assert {:ok, %{"enabled" => true}} = Devices.get(second["id"])

    view
    |> element("#samgita-device-#{first["id"]} [phx-value-action='forget']")
    |> render_click()

    render_async(view)
    assert {:error, :credential_unavailable} = Devices.resolve_token(first["id"])
    assert {:ok, ^second_token} = Devices.resolve_token(second["id"])
    assert has_element?(view, "#samgita-device-#{first["id"]}", "forgotten")
    refute has_element?(view, "#samgita-device-#{first["id"]} [phx-value-action='connect']")
  end

  test "the same event on two devices retains separate processing state", %{conn: conn} do
    {:ok, :new, _} = Inbox.record(@event, "device-first")
    {:ok, :new, _} = Inbox.record(@event, "device-second")
    {:ok, view, _html} = live(conn, ~p"/samgita")
    assert has_element?(view, "[data-grid-row=\'samgita-event-device-first-evt-l1\']", "pending")
    assert has_element?(view, "[data-grid-row=\'samgita-event-device-second-evt-l1\']", "pending")

    grid_click(
      view,
      "samgita-events-grid",
      "[data-grid-row='samgita-event-device-first-evt-l1'] [phx-click='open_mark_processed']"
    )

    react_form_submit(view, "mark-processed-form", %{"note" => "first only"})
    render_async(view)

    assert {:ok, %{"processing_status" => "completed", "note" => "first only"}} =
             Inbox.get("evt-l1", "device-first")

    assert {:ok, %{"processing_status" => "pending"}} = Inbox.get("evt-l1", "device-second")

    assert has_element?(
             view,
             "[data-grid-row=\'samgita-event-device-first-evt-l1\']",
             "completed"
           )

    assert has_element?(view, "[data-grid-row=\'samgita-event-device-second-evt-l1\']", "pending")
  end

  test "task view accepts updates only from its selected identity", %{conn: conn} do
    {:ok, device} =
      Devices.select("agent", "selected", "Selected identity", "synapsis", "http://127.0.0.1:1")

    {:ok, _} = Devices.disable(device["id"])
    {:ok, view, _html} = live(conn, ~p"/samgita")
    view |> element("#samgita-device-#{device["id"]} [phx-click='use_device']") |> render_click()
    render_async(view)

    attempt = %{
      id: "a-selected",
      device_id: device["id"],
      project_id: "p-1",
      task_id: "t-1",
      state: "leased",
      version: 1,
      lease_expires_at: nil,
      start_deadline: nil,
      last_error: nil
    }

    SynapsisSamgita.Events.broadcast_attempt(attempt)

    SynapsisSamgita.Events.broadcast_attempt(%{
      attempt
      | id: "a-other",
        device_id: "other-device"
    })

    assert has_element?(view, "#samgita-attempt-a-selected")
    refute has_element?(view, "#samgita-attempt-a-other")
    assert has_element?(view, "#samgita-tasks", "Selected identity")
  end

  test "uncertain execution state is visible only in its device's Task view", %{conn: conn} do
    alias Synapsis.Samgita.Executions

    {:ok, device} =
      Devices.select("agent", "selected", "Selected identity", "synapsis", "http://127.0.0.1:1")

    {:ok, _} = Devices.disable(device["id"])
    event = %{"project_ref" => "project-1", "task_ref" => "task-visible", "event_id" => "event-1"}
    {:ok, :new, entry} = Executions.enqueue(device["id"], event)

    {:ok, _} =
      Executions.update(entry["id"], "recovery_required", %{
        "last_error" => "report_outcome_unconfirmed"
      })

    {:ok, :new, _} = Executions.enqueue("another-device", %{event | "task_ref" => "task-hidden"})
    on_exit(fn -> Synapsis.DataCase.clear_coord("coord/samgita/executions/") end)
    {:ok, view, _} = live(conn, ~p"/samgita")
    view |> element("#samgita-device-#{device["id"]} [phx-click='use_device']") |> render_click()
    render_async(view)

    assert has_element?(
             view,
             "#samgita-executions [data-task-id='task-visible']",
             "report_outcome_unconfirmed"
           )

    assert has_element?(view, "#samgita-executions", "will not restart automatically")
    refute has_element?(view, "#samgita-executions [data-task-id='task-hidden']")
    refute has_element?(view, "[phx-click='rebind_attempt']")
  end

  test "recovery actions use the selected identity's journal row and show the observed Task state",
       %{conn: conn} do
    alias Synapsis.Samgita.Executions
    alias SynapsisSamgita.{Events, Inbound}
    alias SynapsisSamgita.Test.SamgitaStub

    server = Gaoxy.Test.open()
    owner = self()

    Gaoxy.Test.expect_once(
      server,
      "GET",
      "/app-server",
      &Gaoxy.Test.WebSocket.upgrade(&1, echo: false)
    )

    Gaoxy.Test.stub(server, "GET", "/api/agent/projects", fn conn ->
      SamgitaStub.json(conn, 200, %{"data" => []})
    end)

    Gaoxy.Test.stub(server, "GET", "/api/agent/projects/project-1/tasks/task-1", fn conn ->
      send(owner, {:observed_task, Plug.Conn.get_req_header(conn, "x-agent-connection")})
      SamgitaStub.json(conn, 200, %{"data" => %{"id" => "task-1", "state" => "in_progress"}})
    end)

    Gaoxy.Test.stub(server, "GET", "/api/agent/projects/project-1/events", fn conn ->
      SamgitaStub.json(conn, 200, %{"data" => []})
    end)

    Gaoxy.Test.expect_once(
      server,
      "POST",
      "/api/agent/projects/project-1/attempts/attempt-1/rebind",
      fn conn ->
        send(owner, {:rebind, Plug.Conn.get_req_header(conn, "x-agent-connection")})
        SamgitaStub.json(conn, 409, %{"errors" => %{"code" => "ownership_lost"}})
      end
    )

    {:ok, device} = Devices.select("agent", "local", "Local", "synapsis", Gaoxy.Test.url(server))
    device_id = device["id"]

    on_exit(fn ->
      Synapsis.DataCase.clear_coord("coord/samgita/executions/")
      Inbound.disconnect(device_id)
    end)

    Events.subscribe_devices()
    {:ok, _} = Inbound.connect(device_id)
    socket = confirm_recovery_device(server)
    assert_receive {:samgita_device_status, %{state: :connected, device_id: ^device_id}}, 3_000

    event = Map.merge(@event, %{"project_ref" => "project-1", "task_ref" => "task-1"})
    {:ok, :new, entry} = Executions.enqueue(device_id, event)
    {:ok, :new, foreign} = Executions.enqueue("another-device", event)
    {:ok, owned} = Executions.start(entry["id"])
    :ok = Executions.save_proof(entry["id"], "fixture-lease-proof", owned["owner_token"])

    {:ok, _} =
      Executions.update_owned(entry["id"], owned["owner_token"], "progress_requested", %{
        "attempt_id" => "attempt-1",
        "attempt_version" => 3,
        "connection_id" => "previous",
        "connection_generation" => 1,
        "agent_id" => "agent-1",
        "session_id" => "session-1"
      })

    {:ok, _} = Executions.revoke(entry["id"], "connection_changed")
    {:ok, view, _} = live(conn, ~p"/samgita")
    view |> element("#samgita-device-#{device_id} [phx-click='use_device']") |> render_click()
    render_async(view)
    assert has_element?(view, "[phx-click='rebind_attempt'][phx-value-id='#{entry["id"]}']")

    assert render_click(view, "rebind_attempt", %{"id" => foreign["id"]}) =~
             "Execution action unavailable"

    view |> element("[phx-click='reconcile_execution']") |> render_click()
    render_async(view)
    assert_received {:observed_task, ["current"]}
    assert has_element?(view, "#samgita-executions", "Samgita reports Task state: in_progress")
    assert has_element?(view, "#samgita-executions", "progress operation: unconfirmed")

    {:ok, _} =
      Executions.update(entry["id"], "recovery_required", %{"connection_id" => "current"})

    view |> element("[phx-click='refresh_executions']") |> render_click()
    refute has_element?(view, "[phx-click='rebind_attempt']")

    {:ok, _} =
      Executions.update(entry["id"], "recovery_required", %{"connection_id" => "previous"})

    view |> element("[phx-click='refresh_executions']") |> render_click()
    view |> element("[phx-click='rebind_attempt']") |> render_click()
    render_async(view)
    assert_received {:rebind, ["current"]}
    assert has_element?(view, "#samgita-executions", "Attempt rebind: rejected")
    refute has_element?(view, "[phx-click='rebind_attempt']")

    Gaoxy.Test.WebSocket.close(socket, 1008, "test complete")
    assert_receive {:samgita_device_status, %{state: :error, device_id: ^device_id}}, 3_000
    assert_receive {:gaoxy_test_event, _, _, %{type: :websocket_closed}}, 3_000
  end

  defp confirm_recovery_device(server) do
    fixture = Gaoxy.Test.info(server).fixture_id

    assert_receive {:gaoxy_test_event, ^fixture, request,
                    %{type: :websocket_established, session: socket}},
                   3_000

    assert_receive {:gaoxy_test_event, ^fixture, ^request,
                    %{type: :websocket_received, payload: bootstrap}},
                   3_000

    assert %{"type" => "agent/connect"} = JSON.decode!(bootstrap)

    connection = %{"id" => "current", "agent_id" => "agent-1", "generation" => 2}

    Gaoxy.Test.WebSocket.send(
      socket,
      :text,
      JSON.encode!(%{"type" => "agent/connected", "connection" => connection})
    )

    assert_receive {:gaoxy_test_event, ^fixture, ^request,
                    %{type: :websocket_received, payload: wire}},
                   3_000

    assert %{"method" => "connection/initialize"} = initialize = JSON.decode!(wire)

    result = %{
      "version" => "1.0",
      "capabilities" => ["project_events.v1"],
      "connection_id" => "current"
    }

    {:ok, response} = SamgitaProtocol.Client.response_to(initialize, {:ok, result})
    Gaoxy.Test.WebSocket.send(socket, :text, JSON.encode!(response))
    socket
  end

  test "a generated token is revealed once and never rendered again", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/samgita")

    render_click(element(view, "[phx-click='rotate_secret'][phx-value-kind='app_server_token']"))
    {:ok, token} = SamgitaConfig.resolve_secret(:app_server_token)
    assert has_element?(view, "[data-role=revealed-secret]", token)

    {:ok, view, html} = live(conn, ~p"/samgita")
    refute html =~ token
    assert has_element?(view, "[data-role=app_server_token-status]", "configured")
  end

  test "lists inbox events and marks one processed", %{conn: conn} do
    {:ok, :new, _} = Inbox.record(@event)
    {:ok, view, _html} = live(conn, ~p"/samgita")

    assert has_element?(view, "[data-grid-row=\'samgita-event-evt-l1\']", "pending")

    grid_click(
      view,
      "samgita-events-grid",
      "[phx-click='open_mark_processed'][phx-value-id='evt-l1']"
    )

    react_form_submit(view, "mark-processed-form", %{"note" => "seen"})
    render_async(view)

    assert {:ok, %{"processing_status" => "completed", "note" => "seen"}} = Inbox.get("evt-l1")
    assert render(view) =~ "not reported to Samgita: not_connected"
    assert has_element?(view, "[data-grid-row=\'samgita-event-evt-l1\']", "completed")
  end

  test "a new delivery appears without reloading", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/samgita")
    {:ok, :new, _} = Inbox.record(@event)
    SynapsisSamgita.Events.broadcast_inbox_changed("evt-l1")

    assert render(view) =~ "evt-l1"
  end

  test "tasks require a connection", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/samgita")
    assert has_element?(view, "#samgita-tasks", "Not connected")
    assert has_element?(view, "[phx-click='connect']")
  end

  test "attempt rows offer the next operator steps", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/samgita")

    base = %{
      id: "a-1",
      project_id: "p-1",
      task_id: "t-1",
      version: 1,
      lease_expires_at: nil,
      start_deadline: "2026-11-12T00:00:30Z",
      last_error: nil
    }

    refute has_element?(view, "[phx-click='connect'][disabled]")
    SynapsisSamgita.Events.broadcast_attempt(Map.put(base, :state, "leased"))
    assert has_element?(view, "[phx-click='attempt_start'][phx-value-id='a-1']")
    assert has_element?(view, "#samgita-attempt-a-1 [data-role=start-deadline]", "00:00:30")
    assert has_element?(view, "[phx-click='connect'][disabled]")

    SynapsisSamgita.Events.broadcast_attempt(%{base | version: 2} |> Map.put(:state, "running"))
    refute has_element?(view, "[phx-click='attempt_start'][phx-value-id='a-1']")
    refute has_element?(view, "#samgita-attempt-a-1 [data-role=start-deadline]")
    assert has_element?(view, "[phx-click='open_progress'][phx-value-id='a-1']")
    assert has_element?(view, "[phx-click='open_report'][phx-value-id='a-1']")

    SynapsisSamgita.Events.broadcast_attempt(
      %{base | last_error: "stale_version"}
      |> Map.put(:state, "running")
    )

    assert has_element?(view, "#samgita-attempt-a-1", "stale_version")
  end

  test "project coordination exposes ownership, evidence and human review without accepting work",
       %{conn: conn} do
    alias Synapsis.Samgita.Coordination
    event = Map.merge(@event, %{"type" => "manual.triggered", "event_id" => "coordination-ui"})
    {:ok, :new, entry} = Coordination.enqueue("manager-device", event)

    on_exit(fn ->
      Concord.Turso.replace_prefix("coord/samgita/coordination/", [], timeout: 5_000)
    end)

    assert {:ok, _} =
             Coordination.update(entry["id"], fn current ->
               {:ok,
                Map.merge(current, %{
                  "phase" => "awaiting_human_review",
                  "owner_token" => "private-coordinator-token",
                  "children" => %{
                    "one" => %{
                      "task_id" => "task-one",
                      "title" => "Verified change",
                      "assignee_agent_id" => "worker-device",
                      "task_state" => "awaiting_review",
                      "attempt_id" => "attempt-one",
                      "attempt_state" => "succeeded",
                      "result" => %{
                        "summary" => "Verified two checks",
                        "runtime" => %{"session_id" => "session-one"}
                      },
                      "artifact_references" => []
                    },
                    "two" => %{
                      "task_id" => "task-two",
                      "title" => "External result",
                      "assignee_agent_id" => "remote-worker",
                      "task_state" => "awaiting_review",
                      "attempt_id" => "attempt-two",
                      "attempt_state" => "succeeded",
                      "evidence_scope" => "event_and_task_state_only"
                    }
                  }
                })}
             end)

    {:ok, view, html} = live(conn, ~p"/samgita")
    assert has_element?(view, "#samgita-coordination", "Manager device: manager-device")
    assert has_element?(view, "[data-role=coordination-counts]", "2 awaiting review")
    refute has_element?(view, "[phx-click='refresh_coordination']")
    assert has_element?(view, "[data-coordination-task='task-one']", "worker-device")
    assert has_element?(view, "[data-coordination-task='task-one']", "Verified two checks")
    assert has_element?(view, "[data-coordination-task='task-one']", "session-one")

    assert has_element?(
             view,
             "[data-coordination-task='task-one']",
             "Human review and acceptance are still required"
           )

    assert has_element?(
             view,
             "[data-coordination-task='task-two']",
             "Only event and Task state are visible"
           )

    refute html =~ "private-coordinator-token"
  end

  test "a busy chat's committed receipt updates the visible project without a refresh", %{
    conn: conn
  } do
    alias Synapsis.Samgita.Coordination
    alias Synapsis.Session.{PendingInputStore, Store}
    chat = Ecto.UUID.generate()
    notice = Ecto.UUID.generate()

    on_exit(fn ->
      Store.delete_session(chat)
      Synapsis.DataCase.clear_coord("coord/samgita/coordination/")
    end)

    :ok = Store.put_meta(chat, %{id: chat, title: "Updates", updated_at: DateTime.utc_now()})

    {:ok, input} =
      PendingInputStore.append_assistant(chat, "Verified", "#{chat}/#{notice}/announce")

    {:ok, :new, entry} =
      Coordination.enqueue("manager-device", Map.put(@event, "type", "manual.triggered"))

    receipt = %{
      "status" => "deferred",
      "chat_id" => chat,
      "id" => notice,
      "message_id" => input.id
    }

    {:ok, _} = Coordination.update(entry["id"], &{:ok, Map.put(&1, "notification", receipt)})
    {:ok, view, _} = live(conn, ~p"/samgita")
    assert has_element?(view, "#samgita-coordination", "Queued in chat")
    turn = %{id: input.id, role: "assistant", parts: [%{type: "text", text: "Verified"}]}
    assert {:ok, 0, _} = PendingInputStore.complete_assistant(chat, input.id, turn)

    Phoenix.PubSub.broadcast(
      Synapsis.PubSub,
      "session:#{chat}",
      {"done", %{automation_result: input.id}}
    )

    assert has_element?(view, "#samgita-coordination", "Last chat update · Delivered")
    refute has_element?(view, "#samgita-coordination", "Queued in chat")
  end

  test "an ordered plan shows the current step, upcoming worker and a reason to intervene",
       %{conn: conn} do
    alias Synapsis.Samgita.Coordination
    on_exit(fn -> Synapsis.DataCase.clear_coord("coord/samgita/coordination/") end)
    event = Map.merge(@event, %{"type" => "manual.triggered", "event_id" => "ordered-ui"})
    {:ok, :new, entry} = Coordination.enqueue("manager-device", event)

    tasks = [
      %{"title" => "Build", "assignee_agent_id" => "builder"},
      %{"title" => "Verify results", "assignee_agent_id" => "verifier"}
    ]

    child = %{
      "task_id" => "step-one",
      "title" => "Build",
      "task_state" => "open",
      "assignee_agent_id" => "builder",
      "stalled" => true
    }

    {:ok, _} =
      Coordination.update(entry["id"], fn current ->
        {:ok,
         Map.merge(current, %{
           "step" => 1,
           "phase" => "needs_attention",
           "plan" => %{"title" => "Delivery", "tasks" => tasks},
           "children" => %{"child-1" => child}
         })}
      end)

    {:ok, view, _} = live(conn, ~p"/samgita")
    assert has_element?(view, "[data-role=coordination-steps]", "Step 1 of 2")
    assert has_element?(view, "[data-role=coordination-steps]", "No progress for 15 minutes")
    assert has_element?(view, "[data-role=coordination-steps] summary", "Verify results")
    assert has_element?(view, "[data-role=coordination-steps] li", "verifier")
    assert has_element?(view, "[data-coordination-task=step-one]", "No recent progress")
    refute has_element?(view, "[phx-click=refresh_coordination]")
  end

  test "only the selected responsible manager can save remote workers and an active chat",
       %{conn: conn} do
    alias Synapsis.Session.Store
    alias SynapsisSamgita.{Events, Inbound}
    alias SynapsisSamgita.Test.SamgitaStub

    server = Gaoxy.Test.open()
    {:ok, manager} = Synapsis.AgentConfigs.create(%{name: "coordination-manager"})

    {:ok, device} =
      Devices.select("agent", manager.id, manager.name, "synapsis", Gaoxy.Test.url(server))

    id = device["id"]
    chat = Ecto.UUID.generate()
    foreign = Ecto.UUID.generate()

    for {session_id, name} <- [{chat, manager.name}, {foreign, "foreign"}] do
      assert :ok =
               Store.put_meta(session_id, %{
                 id: session_id,
                 agent: name,
                 title: "Updates for " <> name,
                 config: %{"interactive" => true}
               })
    end

    on_exit(fn ->
      Inbound.disconnect(id)
      Synapsis.AgentConfigs.delete(manager)
      for session <- [chat, foreign], do: Store.delete_session(session)
    end)

    Gaoxy.Test.expect_once(
      server,
      "GET",
      "/app-server",
      &Gaoxy.Test.WebSocket.upgrade(&1, echo: false)
    )

    Gaoxy.Test.stub(server, "GET", "/api/agent/projects", fn c ->
      SamgitaStub.json(c, 200, %{"data" => [%{"id" => "project-1", "name" => "Release"}]})
    end)

    Gaoxy.Test.stub(server, "GET", "/api/agent/projects/project-1/tasks", fn c ->
      SamgitaStub.json(c, 200, %{"data" => []})
    end)

    Gaoxy.Test.stub(server, "GET", "/api/agent/projects/project-1/context", fn c ->
      assert Plug.Conn.get_req_header(c, "x-agent-connection") == ["current"]

      SamgitaStub.json(c, 200, %{
        "data" => %{
          "memberships" => [
            %{"agent_id" => "agent-1", "enabled" => true, "roles" => ["manager"]},
            %{"agent_id" => "remote", "enabled" => true, "roles" => ["worker"]},
            %{"agent_id" => "disabled", "enabled" => false, "roles" => ["worker"]}
          ],
          "event_routing" => %{
            "purpose" => "responsible",
            "agent_id" => "agent-1",
            "enabled" => true,
            "types" => ["manual.triggered"]
          },
          "allowed_operations" => ["task.create"]
        }
      })
    end)

    Events.subscribe_devices()
    {:ok, _} = Inbound.connect(id)
    socket = confirm_recovery_device(server)
    assert_receive {:samgita_device_status, %{state: :connected, device_id: ^id}}, 3_000
    {:ok, view, _} = live(conn, ~p"/samgita")
    refute has_element?(view, "#samgita-project-settings")
    view |> element("#samgita-device-#{id} [phx-click='use_device']") |> render_click()
    render_async(view, 3_000)
    view |> element("[phx-click='manage_project']") |> render_click()
    render_async(view, 3_000)
    assert has_element?(view, "#samgita-manager-settings", "task.decision_recorded")
    assert has_element?(view, "#samgita-manager-settings input[value='remote']")
    refute has_element?(view, "#samgita-manager-settings input[value='disabled']")
    refute has_element?(view, "#samgita-manager-chat option[value='#{foreign}']")
    assert has_element?(view, "#samgita-dispatch-mode option[value=sequential]", "One at a time")

    for bad <- [
          %{"workers" => ["disabled"]},
          %{"dispatch_mode" => "auto-accept"},
          %{"chat_id" => foreign},
          %{"device_id" => "another"}
        ] do
      react_form_submit(view, "samgita-coordination-form", bad)
      render_async(view, 3_000)
      assert Devices.coordination(id, "project-1") == %{}
    end

    react_form_submit(view, "samgita-coordination-form", %{
      "workers" => ["", "remote"],
      "chat_id" => chat
    })

    render_async(view, 3_000)

    assert Devices.coordination(id, "project-1") == %{
             "remote_worker_ids" => ["remote"],
             "chat_id" => chat
           }

    assert has_element?(
             view,
             "#samgita-manager-settings a[href$='/#{chat}']",
             "Open progress chat"
           )

    react_form_submit(view, "samgita-coordination-form", %{
      "dispatch_mode" => "sequential",
      "workers" => ["remote"],
      "chat_id" => chat
    })

    render_async(view, 3_000)
    assert Devices.coordination(id, "project-1")["dispatch_mode"] == "sequential"

    assert :ok = Store.set_archived(chat, true)
    react_form_submit(view, "samgita-coordination-form", %{"workers" => [], "chat_id" => chat})
    render_async(view, 3_000)
    assert Devices.coordination(id, "project-1")["remote_worker_ids"] == ["remote"]

    react_form_submit(view, "samgita-coordination-form", %{
      "workers" => [""],
      "chat_id" => "",
      "dispatch_mode" => "parallel"
    })

    render_async(view, 3_000)
    assert Devices.coordination(id, "project-1") == %{"remote_worker_ids" => []}
    view |> element("[phx-click='use_device'][phx-value-id='']") |> render_click()
    render_async(view, 3_000)
    refute has_element?(view, "#samgita-manager-settings")
    Gaoxy.Test.WebSocket.close(socket, 1008, "test complete")
    assert_receive {:samgita_device_status, %{state: :error, device_id: ^id}}, 3_000
  end
end
