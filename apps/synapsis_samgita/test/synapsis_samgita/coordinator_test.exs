defmodule SynapsisSamgita.CoordinatorTest do
  use ExUnit.Case, async: false
  alias Synapsis.Samgita.{Coordination, Devices, Executions, Inbox}
  alias SynapsisSamgita.{Coordinator, Inbound}
  alias SynapsisSamgita.Coordinator.Worker
  alias SynapsisSamgita.Test.SamgitaStub, as: Stub

  @manager "10000000-0000-4000-8000-000000000001"
  @worker "10000000-0000-4000-8000-000000000002"
  @root "20000000-0000-4000-8000-000000000001"
  @one "20000000-0000-4000-8000-000000000002"
  @two "20000000-0000-4000-8000-000000000003"

  defmodule Planner do
    def plan(_, _, candidates, _) do
      Process.put(:plans, Process.get(:plans, 0) + 1)
      {:ok, SynapsisSamgita.CoordinatorTest.plan(hd(candidates))}
    end
  end

  defmodule Host do
    def init(opts), do: opts

    def call(%{request_path: "/app-server"} = conn, opts),
      do: SynapsisSamgita.Test.IngressHost.call(conn, opts)

    def call(conn, opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      response =
        HTTP.fetch(opts[:http_url] <> conn.request_path,
          method: conn.method,
          headers: conn.req_headers,
          body: body,
          retry: false,
          timeout: 5_000
        )
        |> HTTP.Promise.await()

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(response.status, HTTP.Response.read_all(response))
    end
  end

  setup do
    for device <- Devices.list(), do: Inbound.disconnect(device["id"])
    Synapsis.DataCase.clear_config_store(:samgita)
    clear!()
    server = Gaoxy.Test.open()

    {:ok, state} =
      Agent.start_link(fn -> %{writes: [], tasks: %{}, events: [], roles: ["manager"]} end)

    owner = self()
    install_execution_callbacks(server, state, owner)

    Gaoxy.Test.stub(server, "GET", "/api/agent/projects/project-1/context", fn conn ->
      read_response(conn, state, :context, fn current ->
        put_in(
          context(current.roles),
          ["project", "state"],
          Map.get(current, :project_state, "active")
        )
      end)
    end)

    Gaoxy.Test.stub(server, "GET", "/api/agent/projects/project-1/events", fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      after_sequence = String.to_integer(conn.query_params["after"] || "0")
      send(owner, {:event_page, after_sequence})

      events =
        Agent.get(state, & &1.events)
        |> Enum.filter(&((&1["sequence"] || 1) > after_sequence))
        |> Enum.sort_by(&(&1["sequence"] || 1))
        |> Enum.take(100)

      Stub.json(conn, 200, %{"data" => events})
    end)

    Gaoxy.Test.stub(server, "POST", "/api/agent/projects/project-1/tasks", fn conn ->
      {body, conn} = Stub.body(conn)
      assert_reserved!(body)

      task =
        Agent.get_and_update(state, fn current ->
          id = Enum.at([@root, @one, @two], map_size(current.tasks))

          task =
            body
            |> Map.drop(["command_id"])
            |> Map.merge(%{
              "id" => id,
              "project_id" => "project-1",
              "adopted" => true,
              "execution_hold" => false,
              "version" => 1,
              "state" => "open",
              "artifact_references" => []
            })

          event = %{
            "type" => "task.created",
            "actor" => "agent:" <> @manager,
            "project_id" => "project-1",
            "resource_type" => "task",
            "after_state" => %{"version" => 1},
            "resource_id" => id,
            "command_id" => body["command_id"]
          }

          {task,
           %{
             current
             | tasks: Map.put(current.tasks, id, task),
               writes: current.writes ++ [{:create, body}],
               events: [event | current.events]
           }}
        end)

      if callback = Agent.get_and_update(state, &Map.pop(&1, :after_create)), do: callback.()
      send(owner, {:created, task})
      Stub.json(conn, 201, %{"data" => task})
    end)

    for id <- [@root, @one, @two] do
      Gaoxy.Test.stub(server, "GET", "/api/agent/projects/project-1/tasks/#{id}", fn conn ->
        read_response(conn, state, id, &Map.fetch!(&1.tasks, id))
      end)

      Gaoxy.Test.stub(
        server,
        "POST",
        "/api/agent/projects/project-1/tasks/#{id}/assign",
        fn conn ->
          {body, conn} = Stub.body(conn)
          assert_reserved!(body)

          task =
            Agent.get_and_update(state, fn current ->
              task = current.tasks[id]
              assert task["version"] == body["expected_version"]

              task =
                Map.merge(task, %{
                  "version" => task["version"] + 1,
                  "assignee_agent_id" => body["assignee_agent_id"]
                })

              event = %{
                "type" => "task.assigned",
                "actor" => "agent:" <> @manager,
                "project_id" => "project-1",
                "resource_type" => "task",
                "resource_id" => id,
                "command_id" => body["command_id"]
              }

              {task,
               %{
                 current
                 | tasks: Map.put(current.tasks, id, task),
                   writes: current.writes ++ [{:assign, body}],
                   events: [event | current.events]
               }}
            end)

          send(owner, {:assigned, task})
          Stub.json(conn, 200, %{"data" => task})
        end
      )
    end

    on_exit(fn ->
      for entry <- Coordinator.list() do
        if id = get_in(entry, ["planning_session", "session_id"]) do
          Synapsis.Session.DynamicSupervisor.stop_session(id)
          Synapsis.Sessions.delete(id)
        end
      end

      for execution <- Executions.list(), id = get_in(execution, ["runtime", "session_id"]) do
        Synapsis.Session.DynamicSupervisor.stop_session(id)
        Synapsis.Sessions.delete(id)
      end

      for device <- Devices.list(), do: Inbound.disconnect(device["id"])
      Synapsis.DataCase.clear_config_store(:samgita)
      clear!()
      if Process.alive?(state), do: Agent.stop(state)
    end)

    %{server: server, state: state, url: Gaoxy.Test.url(server) |> String.trim_trailing("/")}
  end

  defp read_response(conn, state, key, fetch) do
    case Agent.get_and_update(state, &Map.pop(&1, {:fail_once, key})) do
      nil ->
        Stub.json(conn, 200, %{"data" => Agent.get(state, fetch)})

      {owner, status} ->
        send(owner, {:read_failed, key})
        Stub.json(conn, status, %{"errors" => %{"code" => "unavailable"}})
    end
  end

  defp clear! do
    for prefix <- [
          "coord/samgita/coordination/",
          "coord/samgita/inbox/",
          "coord/samgita/executions/"
        ] do
      assert {:ok, %{succeeded: true}} = Concord.Turso.replace_prefix(prefix, [], timeout: 5_000)
    end
  end

  def context(roles \\ ["manager"]) do
    %{
      "project" => %{"id" => "project-1", "state" => "active"},
      "memberships" => [
        %{"agent_id" => @manager, "roles" => roles, "enabled" => true},
        %{"agent_id" => @worker, "roles" => ["worker"], "enabled" => true}
      ],
      "event_routing" => %{"agent_id" => @manager, "purpose" => "responsible", "enabled" => true},
      "allowed_operations" => ["task.create"]
    }
  end

  def plan(assignee),
    do: %{
      "title" => "Prepare delivery",
      "tasks" =>
        Enum.map(
          ["Implement", "Verify"],
          &%{
            "title" => &1,
            "description" => "Complete the explicit request: " <> &1,
            "assignee_agent_id" => assignee,
            "required_capabilities" => []
          }
        )
    }

  defp event(id \\ "manual-1"),
    do: %{
      "schema_version" => "1.0",
      "event_id" => id,
      "delivery_attempt_id" => "delivery-1",
      "created_at" => "2026-11-20T00:00:00Z",
      "correlation_id" => "correlation-1",
      "project_ref" => "project-1",
      "type" => "manual.triggered",
      "payload" => %{"data" => %{"summary" => "Prepare the requested delivery"}}
    }

  defp devices(url, source_id \\ "planner", worker_source_id \\ nil) do
    {:ok, manager} = Devices.select("agent", source_id, "Manager", "synapsis", url)

    {:ok, manager} =
      Devices.record_connection(manager["id"], %{
        "id" => "connection-1",
        "agent_id" => @manager,
        "generation" => 1
      })

    {:ok, executor} =
      if worker_source_id,
        do: Devices.select("agent", worker_source_id, "Executor", "synapsis", url),
        else: Devices.select("local_agent", "fixture-executor", "Executor", "codex", url)

    {:ok, _} =
      Devices.record_connection(executor["id"], %{
        "id" => "worker-connection",
        "agent_id" => @worker,
        "generation" => 1
      })

    manager
  end

  defp opts(device),
    do: [
      planner: Planner,
      connection: fn ->
        {:ok,
         %{
           base_url: device["base_url"],
           credential: "fixture-token",
           agent_id: @manager,
           connection_id: "connection-1"
         }}
      end
    ]

  defp sequence(url, options \\ []) do
    {:ok, manager} =
      Synapsis.AgentConfigs.create(%{name: "ordered-#{System.unique_integer([:positive])}"})

    on_exit(fn -> Synapsis.AgentConfigs.delete(manager) end)

    device =
      if options[:socket],
        do: manager_fixture(url, manager.id, nil),
        else: devices(url, manager.id)

    {:ok, _} =
      Devices.put_coordination(device["id"], "project-1", [], options[:chat], "sequential")

    {:ok, :new, request} = Coordination.enqueue(device["id"], event())

    assert {:ok, %{"step" => 1, "phase" => "awaiting_results"} = first} =
             Worker.run(request, opts(device))

    assert map_size(first["children"]) == 1
    assert map_size(first["commands"]) == 3
    {device, first}
  end

  defp check(device, entry, overrides \\ []) do
    assert {:ok, current} = Coordination.get(entry["id"])
    assert {:ok, updated} = Worker.follow(current, Keyword.merge(opts(device), overrides))
    updated
  end

  defp install_execution_callbacks(server, state, owner) do
    Gaoxy.Test.stub(server, "POST", "/api/agent/projects/project-1/sessions", fn conn ->
      {body, conn} = Stub.body(conn)
      assert is_binary(body["command_id"])
      Stub.json(conn, 201, %{"data" => %{"id" => Ecto.UUID.generate()}})
    end)

    for task_id <- [@one, @two] do
      attempt_id = "attempt-#{task_id}"

      Gaoxy.Test.stub(
        server,
        "POST",
        "/api/agent/projects/project-1/tasks/#{task_id}/claim",
        fn conn ->
          {body, conn} = Stub.body(conn)
          assert body["expected_version"] == 2
          Agent.update(state, &put_in(&1, [:tasks, task_id, "state"], "in_progress"))

          Stub.json(conn, 201, %{
            "data" => %{"id" => attempt_id, "version" => 1, "state" => "leased"}
          })
        end
      )

      Gaoxy.Test.stub(
        server,
        "GET",
        "/api/agent/projects/project-1/attempts/#{attempt_id}/proof",
        fn conn ->
          Stub.json(conn, 200, %{"data" => %{"proof" => "fixture-owner-proof"}})
        end
      )

      for {action, version} <- [{"start", 2}, {"progress", 3}] do
        Gaoxy.Test.stub(
          server,
          "POST",
          "/api/agent/projects/project-1/attempts/#{attempt_id}/#{action}",
          fn conn ->
            {body, conn} = Stub.body(conn)
            assert body["proof"] == "fixture-owner-proof"
            assert body["expected_version"] == version - 1

            Stub.json(conn, 200, %{
              "data" => %{"id" => attempt_id, "version" => version, "state" => "running"}
            })
          end
        )
      end

      Gaoxy.Test.stub(
        server,
        "POST",
        "/api/agent/projects/project-1/attempts/#{attempt_id}/report",
        fn conn ->
          {body, conn} = Stub.body(conn)
          assert body["expected_version"] == 3
          assert body["outcome"] == "succeeded"
          assert body["effects_resolved"] == true
          assert body["result"]["summary"] == "Executed and verified the requested task"

          artifact = %{
            "id" => "artifact-#{attempt_id}",
            "task_id" => task_id,
            "attempt_id" => attempt_id,
            "kind" => "file",
            "locator" => "evidence/#{task_id}.txt",
            "digest" => "sha256:fixture"
          }

          Agent.update(state, fn current ->
            put_in(
              current,
              [:tasks, task_id],
              Map.merge(current.tasks[task_id], %{
                "state" => "awaiting_review",
                "version" => 4,
                "artifact_references" => [
                  artifact,
                  Map.put(artifact, "attempt_id", "other-attempt")
                ]
              })
            )
          end)

          reported =
            event("reported-#{attempt_id}")
            |> Map.merge(%{
              "type" => "attempt.reported",
              "task_ref" => task_id,
              "payload" => %{
                "resource_type" => "attempt",
                "resource_id" => attempt_id,
                "data" => %{
                  "task_id" => task_id,
                  "state" => "succeeded",
                  "task_after" => %{"state" => "awaiting_review", "version" => 4}
                }
              }
            })

          send(owner, {:attempt_reported, reported})

          Stub.json(conn, 200, %{
            "data" => %{"id" => attempt_id, "state" => "succeeded", "version" => 4}
          })
        end
      )
    end
  end

  defp assert_reserved!(body) do
    entries = Coordination.list()

    assert Enum.any?(entries, fn entry ->
             Enum.any?(entry["commands"], fn {_, command} ->
               command["command_id"] == body["command_id"] && command["status"] == "requested"
             end)
           end)
  end

  test "durable commands create one tree and duplicate inputs cannot replan", %{
    url: url,
    state: state
  } do
    device = devices(url)
    {:ok, :new, entry} = Coordination.enqueue(device["id"], event())

    assert {:ok, %{"phase" => "awaiting_results", "children" => children}} =
             Worker.run(entry, opts(device))

    assert map_size(children) == 2
    assert Enum.all?(Map.values(children), &(&1["assignee_agent_id"] == @worker))

    assert [
             {:create, _},
             {:create, %{"parent_task_id" => @root}},
             {:assign, _},
             {:create, %{"parent_task_id" => @root}},
             {:assign, _}
           ] = Agent.get(state, & &1.writes)

    {:ok, :existing, repeated} = Coordination.enqueue(device["id"], event())
    assert :ok = Worker.run(repeated, opts(device))
    assert Process.get(:plans) == 1
    assert length(Agent.get(state, & &1.writes)) == 5
  end

  test "ordered work waits for acceptance, continues from missed events and ends at the parent",
       %{url: url, state: state} do
    {device, first} = sequence(url, chat: "project-chat")
    assert first["notification"]["text"] =~ "Step 1 of 2"
    assert first["notification"]["text"] =~ "Next · `Verify`"
    assert length(Agent.get(state, & &1.writes)) == 3

    update_task(state, @one, "awaiting_review", 4, report(@one))
    submitted = check(device, first)
    assert submitted["phase"] == "awaiting_human_review"
    assert submitted["notification"]["text"] =~ "Review and accept this step"
    update_task(state, @one, "awaiting_review", 5, report(@one))
    reviewed = check(device, submitted, now: System.system_time(:second) + 10_000)
    assert reviewed["notification"] == submitted["notification"]
    assert length(Agent.get(state, & &1.writes)) == 3

    update_task(state, @one, "accepted", 6, report(@one))
    second = check(device, reviewed)
    assert second["step"] == 2
    assert second["children"]["child-1"]["task_state"] == "accepted"
    assert second["children"]["child-1"]["result"]["summary"] == "Verified remote output"
    assert second["children"]["child-2"]["task_id"] == @two
    assert second["notification"]["text"] =~ "Step 2 of 2"
    assert second["notification"]["text"] =~ "1 accepted"
    assert Map.take(second["commands"], Map.keys(first["commands"])) == first["commands"]
    assert {:error, _} = Worker.follow(first, opts(device))
    assert :ok = Worker.run(first, opts(device))
    update_task(state, @two, "accepted", 7, report(@two))
    done = check(device, second)
    assert done["phase"] == "children_accepted"
    assert done["notification"]["text"] =~ "Review the parent task separately"
    assert :ok = Worker.follow(done, opts(device))
    assert Agent.get(state, & &1.tasks[@root]["state"]) == "open"
    assert length(Agent.get(state, & &1.writes)) == 5
    assert Process.get(:plans) == 1
  end

  test "the last acceptance cannot hide a missed reopening of an earlier step",
       %{url: url, state: state} do
    {device, first} = sequence(url, chat: "project-chat")
    update_task(state, @one, "accepted", 6, report(@one))
    second = check(device, first)
    update_task(state, @one, "open", 7, report(@one))
    update_task(state, @two, "accepted", 6, report(@two))
    pending = observe(device, @two, "task.decision_recorded", 32)
    assert pending["phase"] == "ready_for_next_step"
    refute pending["notification"]
    blocked = check(device, second)
    assert blocked["phase"] == "needs_attention"
    assert blocked["children"]["child-1"]["reopened"]
    refute blocked["notification"]["text"] =~ "All subtasks accepted"
    update_task(state, @one, "accepted", 9, report(@one))
    assert check(device, first)["phase"] == "children_accepted"
    assert length(Agent.get(state, & &1.writes)) == 5
  end

  test "only new worker progress resets the quiet period and identical checks stay silent",
       %{url: url, state: state} do
    {device, first} = sequence(url, chat: "project-chat")
    started = first["children"]["child-1"]["last_progress_at"]
    before = check(device, first, now: started + 899)
    assert before["notification"] == first["notification"]
    stalled = check(device, first, now: started + 900)
    assert stalled["phase"] == "needs_attention"
    assert stalled["children"]["child-1"]["stalled"]
    assert stalled["notification"]["text"] =~ "No progress for 15 minutes"
    assert check(device, first, now: started + 1_800) == stalled

    update_task(state, @one, "in_progress", 3)
    progress = observe(device, @one, "attempt.progress", 10, %{"summary" => "Building"})
    assert progress["phase"] == "awaiting_results"
    refute progress["children"]["child-1"]["stalled"]
    refute progress["notification"] == stalled["notification"]
    last = progress["children"]["child-1"]["last_progress_at"]

    assert {:ok, _} =
             Coordination.update(first["id"], fn entry ->
               {:ok, put_in(entry, ["children", "child-1", "last_progress_at"], last - 900)}
             end)

    repeated = observe(device, @one, "attempt.progress", 11, %{"summary" => "Building"})
    assert repeated["children"]["child-1"]["stalled"]
    resumed = observe(device, @one, "attempt.progress", 12, %{"summary" => "Testing"})
    assert resumed["phase"] == "awaiting_results"
    assert resumed["children"]["child-1"]["progress"] == "Testing"
    assert length(Agent.get(state, & &1.writes)) == 3
  end

  test "a hold, rejection, altered tree or lost eligibility prevents any later assignment",
       %{url: url, state: state} do
    {device, first} = sequence(url, chat: "project-chat")
    id = device["id"]
    update_task(state, @one, "open", 4, report(@one))
    rejected = check(device, first)
    assert rejected["phase"] == "needs_attention"
    assert rejected["children"]["child-1"]["reopened"]
    update_task(state, @one, "accepted", 6, report(@one))

    for {task_id, field, value, reason} <- [
          {@root, "state", "cancelled", "parent_unavailable"},
          {@root, "execution_hold", true, "parent_unavailable"},
          {@one, "parent_task_id", @two, "tree_changed"},
          {@one, "assignee_agent_id", @manager, "assignment_changed"},
          {@one, "execution_hold", true, nil}
        ] do
      old = Agent.get(state, & &1.tasks[task_id][field])
      Agent.update(state, &put_in(&1, [:tasks, task_id, field], value))
      blocked = check(device, first)
      assert blocked["phase"] == "needs_attention"
      assert blocked["step_blocker"] == reason
      assert check(device, first)["notification"] == blocked["notification"]
      Agent.update(state, &put_in(&1, [:tasks, task_id, field], old))
    end

    Agent.update(state, &Map.put(&1, :project_state, "paused"))
    assert check(device, first)["step_blocker"] == "project_inactive"
    Agent.update(state, &Map.merge(&1, %{project_state: "active", roles: ["worker"]}))
    assert check(device, first)["step_blocker"] == "responsible_manager_required"
    Agent.update(state, &%{&1 | roles: ["manager"]})
    owner = self()
    Agent.update(state, &Map.put(&1, {:fail_once, :context}, {owner, 403}))
    assert check(device, first)["step_blocker"] == "responsible_manager_required"
    assert_receive {:read_failed, :context}
    assert {:ok, _} = Devices.put_coordination(id, "project-1", [], "project-chat", "parallel")
    assert check(device, first)["step_blocker"] == "sequence_paused"

    worker = Enum.find(Devices.list(), &(&1["agent_id"] == @worker))
    assert {:ok, _} = Devices.disable(worker["id"])
    assert {:ok, _} = Devices.put_coordination(id, "project-1", [], "project-chat", "sequential")
    blocked = check(device, first)
    assert blocked["step_blocker"] == "assignee_unavailable"
    assert check(device, first)["notification"] == blocked["notification"]
    assert length(Agent.get(state, & &1.writes)) == 3
    assert {:ok, _} = Devices.enable(worker["id"])
    assert check(device, first)["step"] == 2
    assert length(Agent.get(state, & &1.writes)) == 5
  end

  test "an incomplete read never advances and only persistent failures raise a single alert",
       %{url: url, state: state} do
    {device, first} = sequence(url, chat: "project-chat")
    update_task(state, @one, "accepted", 5, report(@one))
    owner = self()

    [one, two, three, four] =
      for _ <- 1..4 do
        Agent.update(state, &Map.put(&1, {:fail_once, @one}, {owner, 503}))
        entry = check(device, first)
        assert_receive {:read_failed, @one}
        assert entry["children"] == first["children"]
        entry
      end

    assert one["notification"] == first["notification"]
    assert two["notification"] == first["notification"]
    assert three["phase"] == "needs_attention"
    assert three["step_blocker"] == "progress_unavailable"
    assert three == four
    assert length(Agent.get(state, & &1.writes)) == 3
    assert check(device, first)["step"] == 2
  end

  test "pausing between child creation and assignment preserves the unsent command",
       %{url: url, state: state} do
    {device, first} = sequence(url)
    id = device["id"]
    update_task(state, @one, "accepted", 6, report(@one))

    Agent.update(
      state,
      &Map.put(&1, :after_create, fn ->
        {:ok, _} = Devices.put_coordination(id, "project-1", [], nil, "parallel")
      end)
    )

    paused = check(device, first)
    assert paused["phase"] == "needs_attention"
    assert paused["step_blocker"] == "sequence_paused"
    assert paused["step"] == 1
    assert paused["commands"]["child-2:create"]["status"] == "confirmed"
    assert %{"status" => "ready", "command_id" => original} = paused["commands"]["child-2:assign"]
    assert check(device, first) == paused
    assert length(Agent.get(state, & &1.writes)) == 4

    assert {:ok, _} = Devices.put_coordination(id, "project-1", [], nil, "sequential")
    resumed = check(device, first)
    assert resumed["step"] == 2
    assert resumed["commands"]["child-2:assign"]["command_id"] == original
    assert {:assign, %{"command_id" => ^original}} = Agent.get(state, &List.last(&1.writes))
    assert length(Agent.get(state, & &1.writes)) == 5
  end

  test "an interrupted continuation only accepts the original manager's receipt and never repeats work",
       %{url: url, state: state} do
    {device, first} = sequence(url)
    update_task(state, @one, "accepted", 6, report(@one))
    second = check(device, first)
    command_id = second["commands"]["child-2:assign"]["command_id"]

    interrupt = fn ->
      {:ok, interrupted} =
        Coordination.update(first["id"], fn entry ->
          {:ok,
           entry
           |> Map.merge(%{"step" => 1, "phase" => "dispatching"})
           |> put_in(["commands", "child-2:assign", "status"], "requested")}
        end)

      interrupted
    end

    assert {:ok, %{"step" => 2, "phase" => "awaiting_results"}} =
             Worker.run(interrupt.(), opts(device))

    Agent.update(state, fn s ->
      %{
        s
        | events:
            Enum.map(s.events, fn e ->
              if e["command_id"] == command_id,
                do: Map.put(e, "actor", "agent:" <> @worker),
                else: e
            end)
      }
    end)

    assert {:ok,
            %{"phase" => "recovery_required", "last_error" => "assignment_outcome_unconfirmed"} =
              stopped} =
             Worker.run(interrupt.(), opts(device))

    assert :ok = Worker.follow(stopped, opts(device))
    assert :ok = Worker.run(stopped, opts(device))
    assert length(Agent.get(state, & &1.writes)) == 5
    assert Process.get(:plans) == 1
  end

  test "an exit after the next create is recovered by its exact receipt on the same socket",
       %{url: url, state: state} do
    {device, first} = sequence(url, socket: true)
    socket = connect_manager(device)

    await(fn ->
      {:ok, entry} = Coordination.get(first["id"])
      Map.has_key?(entry["children"]["child-1"], "execution_hold")
    end)

    owner = self()

    Agent.update(
      state,
      &Map.put(&1, :after_create, fn ->
        active = :sys.get_state(Coordinator).tasks

        [pid] =
          for {_, task} <- active, task[:check], task.entry["id"] == first["id"], do: task.pid

        Process.exit(pid, :kill)
        send(owner, :interrupted)
      end)
    )

    update_task(state, @one, "accepted", 6, report(@one))
    input = observation(@one, "task.decision_recorded", 34, %{})
    send(socket, {:request, "project/event.receive", %{"event" => input}, "advance"})
    assert_receive {:host_response, ^socket, "project/event.receive", {:ok, _}, _}, 3_000
    assert_receive :interrupted, 3_000
    assert_receive {:event_page, 0}, 3_000
    await(fn -> match?({:ok, %{"step" => 2}}, Coordination.get(first["id"])) end)
    assert length(Agent.get(state, & &1.writes)) == 5
    assert Process.get(:plans) == 1
  end

  test "the manager follows a saved sequence after reconnect without a chat or open page",
       %{url: url, state: state} do
    {device, first} = sequence(url, socket: true)
    update_task(state, @one, "accepted", 5, report(@one))
    socket = connect_manager(device)
    await(fn -> match?({:ok, %{"step" => 2}}, Coordination.get(first["id"])) end)
    input = observation(@one, "task.decision_recorded", 33, %{})

    for n <- 1..2 do
      send(socket, {:request, "project/event.receive", %{"event" => input}, "replay-#{n}"})
      assert_receive {:host_response, ^socket, "project/event.receive", {:ok, _}, _}, 3_000
    end

    await(fn ->
      match?(
        {:ok, %{"processing_status" => "completed"}},
        Inbox.get(input["event_id"], device["id"])
      )
    end)

    assert length(Agent.get(state, & &1.writes)) == 5
    assert [%{"step" => 2, "counts" => %{accepted: 1}}] = Coordinator.list(device["id"])
  end

  test "non-manager and invalid assignees make no management writes", %{url: url, state: state} do
    device = devices(url)
    Agent.update(state, &%{&1 | roles: ["worker"]})
    {:ok, :new, entry} = Coordination.enqueue(device["id"], event())

    assert {:ok, %{"phase" => "blocked", "last_error" => "responsible_manager_required"}} =
             Worker.run(entry, opts(device))

    assert Agent.get(state, & &1.writes) == []
    assert {:error, :invalid_plan} = Worker.validate_plan(plan("outside-project"), [@worker])

    assert {:error, :invalid_plan} =
             Worker.validate_plan(
               put_in(plan(@worker), ["tasks", Access.at(0), "required_capabilities"], ["unknown"]),
               [@worker]
             )
  end

  test "a saved plan cannot create a root after its remote worker is deselected",
       %{url: url, state: state} do
    {:ok, device} = Devices.select("agent", "manager", "Manager", "synapsis", url)
    {:ok, :new, request} = Coordination.enqueue(device["id"], event())

    {:ok, planned} =
      Coordination.update(request["id"], fn current ->
        {:ok, Map.merge(current, %{"phase" => "planned", "plan" => plan(@worker)})}
      end)

    assert {:ok, %{"last_error" => "assignee_unavailable"}} = Worker.run(planned, opts(device))
    assert Agent.get(state, & &1.writes) == []
    refute Process.get(:plans)
  end

  test "another host's worker requires explicit selection for this manager and project",
       %{url: url, state: state} do
    alias SynapsisSamgita.Coordinator.Settings
    {:ok, device} = Devices.select("agent", "manager", "Manager", "synapsis", url)

    {:ok, device} =
      Devices.record_connection(device["id"], %{
        "id" => "connection-1",
        "agent_id" => @manager,
        "generation" => 1
      })

    {:ok, _} = Devices.put_coordination(device["id"], "other-project", [@worker], nil)

    {:ok, :new, request} = Coordination.enqueue(device["id"], event("no-grant"))
    assert {:ok, %{"phase" => "blocked"}} = Worker.run(request, opts(device))
    refute Process.get(:plans)
    assert Agent.get(state, & &1.writes) == []

    {:ok, _} =
      Devices.put_coordination(device["id"], "project-1", [@manager, @worker, "foreign"], nil)

    assert Settings.candidates(device, "project-1", context()) == [@worker]
    disabled = put_in(context(), ["memberships", Access.at(1), "enabled"], false)
    assert Settings.candidates(device, "project-1", disabled) == []
    {:ok, :new, request} = Coordination.enqueue(device["id"], event("selected"))
    assert {:ok, %{"phase" => "awaiting_results"} = parent} = Worker.run(request, opts(device))
    refute parent["notification"]
    assert length(Agent.get(state, & &1.writes)) == 5

    devices(url)
    local = Enum.find(Devices.list(), &(&1["agent_id"] == @worker))
    {:ok, _} = Devices.disable(local["id"])
    assert Settings.candidates(device, "project-1", context()) == []
  end

  test "project milestones follow the authoritative Task through review, rejection and acceptance",
       %{url: url, state: state} do
    device = devices(url)
    {:ok, _} = Devices.put_coordination(device["id"], "project-1", [], "configured-chat")
    {:ok, :new, parent} = Coordination.enqueue(device["id"], event())
    assert {:ok, assigned} = Worker.run(parent, opts(device))
    assert %{"status" => "pending", "chat_id" => "configured-chat"} = assigned["notification"]

    update_task(state, @one, "in_progress", 3)
    started = observe(device, @one, "attempt.started", 11)
    assert started["counts"].running == 1
    progress = observe(device, @one, "attempt.progress", 12, %{"summary" => "Running tests"})
    assert progress["children"]["child-1"]["progress"] == "Running tests"
    assert progress["notification"] == assigned["notification"]

    update_task(state, @one, "awaiting_review", 4, report(@one))
    partial = observe(device, @one, "attempt.reported", 13)
    assert partial["phase"] == "awaiting_results"
    assert partial["counts"].review == 1
    assert partial["notification"]["id"] != assigned["notification"]["id"]
    assert partial["notification"]["text"] =~ "Verified remote output"
    refute partial["notification"]["text"] =~ "hidden"
    child = partial["children"]["child-1"]
    assert child["evidence_scope"] == "samgita_execution_report"
    assert child["result"] == %{"summary" => "Verified remote output", "reference" => "ref"}
    refute child["progress"]

    update_task(state, @two, "awaiting_review", 5, report(@two))
    ready = observe(device, @two, "attempt.reported", 15)
    assert ready["phase"] == "awaiting_human_review"
    assert ready["counts"].review == 2
    # A review by itself is not acceptance and must not produce another announcement.
    update_task(state, @two, "awaiting_review", 6, report(@two))
    reviewed = observe(device, @two, "task.decision_recorded", 16)
    assert reviewed["notification"] == ready["notification"]
    update_task(state, @two, "accepted", 7, report(@two))
    partial = observe(device, @two, "task.decision_recorded", 17)
    assert partial["phase"] == "awaiting_human_review"
    assert %{review: 1, accepted: 1} = partial["counts"]

    update_task(state, @one, "open", 5, report(@one))
    rejected = observe(device, @one, "task.decision_recorded", 18, %{"verdict" => "reject"})
    assert rejected["phase"] == "needs_attention"
    assert rejected["counts"].attention == 1
    assert rejected["children"]["child-1"]["reopened"]
    refute rejected["children"]["child-1"]["attempt_id"]
    refute rejected["children"]["child-1"]["result"]

    update_task(state, @one, "in_progress", 6)
    assert observe(device, @one, "attempt.started", 19)["phase"] == "awaiting_results"
    update_task(state, @one, "accepted", 8, report(@one))
    done = observe(device, @one, "task.decision_recorded", 22)
    assert done["phase"] == "children_accepted"
    assert done["counts"].accepted == 2
    assert done["notification"]["text"] =~ "All subtasks accepted"

    # Neither a lower sequence nor a regressed Task version may undo acceptance.
    update_task(state, @one, "blocked", 8)
    assert observe(device, @one, "task.transitioned", 21)["notification"] == done["notification"]
    update_task(state, @one, "in_progress", 7)
    assert observe(device, @one, "attempt.started", 23)["phase"] == "children_accepted"
    update_task(state, @one, "blocked", 9)
    blocked = observe(device, @one, "attempt.expired", 24)
    assert blocked["phase"] == "needs_attention"
    assert blocked["children"]["child-1"]["attempt_state"] == "expired"
    assert Process.get(:plans) == 1
    assert length(Agent.get(state, & &1.writes)) == 5
  end

  test "foreign or mismatched evidence never enters this tree's result or chat",
       %{url: url, state: state} do
    device = devices(url)
    {:ok, _} = Devices.put_coordination(device["id"], "project-1", [], "configured-chat")
    {:ok, :new, request} = Coordination.enqueue(device["id"], event())
    {:ok, _} = Worker.run(request, opts(device))

    for {wrong, seq} <-
          Enum.with_index(
            [
              report(@two),
              Map.put(report(@one), "agent_id", @manager),
              Map.put(report(@one), "attempt_id", "other")
            ],
            30
          ) do
      update_task(state, @one, "awaiting_review", seq, wrong)
      parent = observe(device, @one, "attempt.reported", seq)
      refute parent["children"]["child-1"]["result"]
      refute parent["notification"]["text"] =~ "Verified remote output"
    end

    update_task(state, @one, "failed", 42, report(@one, "failed"))
    failed = observe(device, @one, "attempt.reported", 42, %{"state" => "failed"})
    assert failed["phase"] == "needs_attention"
    assert failed["children"]["child-1"]["attempt_state"] == "failed"
    assert failed["children"]["child-1"]["result"]["summary"] == "Verified remote output"
    assert failed["notification"]["chat_id"] == "configured-chat"
  end

  defp update_task(state, task_id, status, version, report \\ nil) do
    Agent.update(state, fn current ->
      update_in(
        current,
        [:tasks, task_id],
        &Map.merge(&1, %{"state" => status, "version" => version, "latest_report" => report})
      )
    end)
  end

  defp report(id, status \\ "succeeded") do
    %{
      "task_id" => id,
      "attempt_id" => "attempt-#{id}",
      "agent_id" => @worker,
      "state" => status,
      "outcome" => %{
        "status" => status,
        "result" => %{
          "summary" => "Verified remote output",
          "reference" => "ref",
          "status" => String.duplicate("汉", 667),
          "runtime" => %{"session_id" => "hidden"}
        }
      }
    }
  end

  defp observe(device, task_id, type, seq, data \\ %{}) do
    input = observation(task_id, type, seq, data)
    {:ok, :new, entry} = Coordination.enqueue(device["id"], input)
    assert {:ok, %{"phase" => "completed"}} = Worker.run(entry, opts(device))
    assert :ok = Worker.run(entry, opts(device))
    [parent] = Coordinator.list(device["id"])
    parent
  end

  defp observation(task_id, type, seq, data) do
    resource = if String.starts_with?(type, "task."), do: "task", else: "attempt"
    id = if resource == "task", do: task_id, else: "attempt-#{task_id}"

    Map.merge(event("update-#{seq}"), %{
      "type" => type,
      "task_ref" => task_id,
      "payload" => %{
        "sequence" => seq,
        "resource_type" => resource,
        "resource_id" => id,
        "data" =>
          Map.merge(
            %{"task_id" => task_id, "state" => "succeeded", "chat_id" => "forged"},
            data
          )
      }
    })
  end

  test "interrupted create reconciles the stored command receipt without replay or decomposition",
       %{url: url, state: state} do
    device = devices(url)
    {:ok, :new, entry} = Coordination.enqueue(device["id"], event())
    command_id = Ecto.UUID.generate()
    root = %{"id" => @root, "version" => 1, "state" => "open"}

    Agent.update(
      state,
      &%{
        &1
        | tasks: %{@root => root},
          events:
            Enum.map(
              1..100,
              fn sequence ->
                %{
                  "type" => "task.updated",
                  "sequence" => sequence,
                  "command_id" => "other-#{sequence}"
                }
              end
            ) ++
              [
                %{
                  "type" => "task.created",
                  "actor" => "agent:" <> @manager,
                  "project_id" => "project-1",
                  "resource_type" => "task",
                  "after_state" => %{"version" => 1},
                  "resource_id" => @root,
                  "command_id" => command_id,
                  "sequence" => 101
                }
              ]
      }
    )

    {:ok, entry} =
      Coordination.update(
        entry["id"],
        &{:ok,
         Map.merge(&1, %{
           "phase" => "dispatching",
           "plan" => plan(@worker),
           "commands" => %{
             "root" => %{
               "command_id" => command_id,
               "status" => "requested",
               "operation" => "create",
               "payload" => %{"title" => "Prepare delivery"}
             }
           }
         })}
      )

    assert {:ok, %{"phase" => "awaiting_results"}} = Worker.run(entry, opts(device))
    refute Process.get(:plans)
    assert_receive {:event_page, 0}
    assert_receive {:event_page, 100}

    assert [{:create, _}, {:assign, _}, {:create, _}, {:assign, _}] =
             Agent.get(state, & &1.writes)

    assert {:ok, stored} = Coordination.get(entry["id"])
    assert stored["commands"]["root"]["command_id"] == command_id
  end

  test "uncertain assignment cannot use coincidental assignee state as its receipt", %{
    url: url,
    state: state
  } do
    device = devices(url)
    {:ok, :new, entry} = Coordination.enqueue(device["id"], event())
    assert {:ok, done} = Worker.run(entry, opts(device))
    first = done["commands"]["child-1:assign"]

    Agent.update(
      state,
      &%{
        &1
        | events:
            Enum.reject(&1.events, fn event -> event["command_id"] == first["command_id"] end)
      }
    )

    {:ok, interrupted} =
      Coordination.update(entry["id"], fn current ->
        {:ok,
         current
         |> Map.put("phase", "dispatching")
         |> put_in(["commands", "child-1:assign", "status"], "requested")}
      end)

    assert {:ok,
            %{"phase" => "recovery_required", "last_error" => "assignment_outcome_unconfirmed"}} =
             Worker.run(interrupted, opts(device))

    assert length(Agent.get(state, & &1.writes)) == 5
    assert Process.get(:plans) == 1
  end

  test "an older report cannot replace a newer attempt when both reads see the same Task version",
       %{url: url, state: state} do
    device = devices(url)
    {:ok, :new, parent} = Coordination.enqueue(device["id"], event())
    assert {:ok, _} = Worker.run(parent, opts(device))
    artifact = %{"attempt_id" => "new-attempt", "kind" => "file", "locator" => "verified/new.txt"}

    Agent.update(state, fn current ->
      put_in(
        current,
        [:tasks, @one],
        Map.merge(current.tasks[@one], %{
          "state" => "awaiting_review",
          "version" => 8,
          "artifact_references" => [artifact]
        })
      )
    end)

    for {attempt, sequence} <- [{"new-attempt", 20}, {"old-attempt", 19}] do
      report =
        event("event-#{attempt}")
        |> Map.merge(%{
          "type" => "attempt.reported",
          "task_ref" => @one,
          "payload" => %{
            "sequence" => sequence,
            "resource_type" => "attempt",
            "resource_id" => attempt,
            "data" => %{"task_id" => @one, "state" => "succeeded"}
          }
        })

      {:ok, :new, entry} = Coordination.enqueue(device["id"], report)
      assert {:ok, %{"phase" => "completed"}} = Worker.run(entry, opts(device))
    end

    {:ok, stored} = Coordination.get(parent["id"])

    assert %{
             "attempt_id" => "new-attempt",
             "report_sequence" => 20,
             "artifact_references" => [^artifact]
           } = stored["children"]["child-1"]
  end

  test "journal history continues past a bounded Concord page" do
    assert {:ok, :new, _} = Coordination.enqueue("a-device", event("outside-low"))
    assert {:ok, :new, _} = Coordination.enqueue("z-device", event("outside-high"))

    for index <- 1..101 do
      assert {:ok, :new, _} = Coordination.enqueue("paged-device", event("page-#{index}"))
    end

    entries = Coordination.list("paged-device")

    assert length(entries) == 101

    assert MapSet.new(entries, &{&1["device_id"], &1["event_id"]}) ==
             MapSet.new(1..101, &{"paged-device", "page-#{&1}"})
  end

  defp manager_fixture(http_url, source_id, worker_id) do
    listener =
      start_supervised!(
        {Gaoxy.HTTP,
         id: :coordinator_fixture,
         plug: {Host, [test: self(), http_url: http_url]},
         ip: {127, 0, 0, 1},
         port: 0}
      )

    %{local: {:ok, {_, port}}} = Gaoxy.info(listener, :coordinator_fixture)
    devices("http://127.0.0.1:#{port}", source_id, worker_id)
  end

  defp connect_manager(device) do
    id = device["id"]
    SynapsisSamgita.Events.subscribe_devices()
    # This device has a confirmed registration; native bootstrap establishes a new generation.
    assert {:ok, _} = Inbound.connect(id)
    assert_receive {:bootstrap, socket, _}, 3_000

    send(
      socket,
      {:approve,
       %{
         "id" => "connection-2",
         "agent_id" => @manager,
         "generation" => 2,
         "expires_at" => "2099-01-01T00:00:00Z"
       }}
    )

    assert_receive {:native_ready, ^socket}, 3_000
    assert_receive {:samgita_device_status, %{state: :connected, device_id: ^id}}, 3_000
    socket
  end

  test "transient reads recover on the same socket without planning or dispatching twice",
       %{url: url, state: state} do
    device = manager_fixture(url, "planner", nil)
    id = device["id"]
    {:ok, :new, request} = Coordination.enqueue(id, event())
    assert {:ok, _} = Worker.run(request, opts(device))
    socket = connect_manager(device)
    update_task(state, @one, "awaiting_review", 4, report(@one))
    owner = self()

    Agent.update(
      state,
      &Map.merge(&1, %{
        {:fail_once, :context} => {owner, 503},
        {:fail_once, @one} => {owner, 503}
      })
    )

    input = observation(@one, "attempt.reported", 45, %{})
    send(socket, {:request, "project/event.receive", %{"event" => input}, "observe"})
    assert_receive {:host_response, ^socket, "project/event.receive", {:ok, _}, _}, 3_000
    assert_receive {:read_failed, :context}, 3_000
    assert_receive {:read_failed, @one}, 3_000

    await(
      fn ->
        match?({:ok, %{"processing_status" => "completed"}}, Inbox.get(input["event_id"], id))
      end,
      250
    )

    assert [%{"counts" => %{review: 1}}] = Coordinator.list(id)

    Agent.update(state, &Map.put(&1, {:fail_once, :context}, {owner, 403}))
    {:ok, :new, denied} = Coordination.enqueue(id, observation(@one, "attempt.reported", 46, %{}))
    assert {:ok, %{"phase" => "blocked"}} = Worker.run(denied, opts(device))
    assert :ok = Worker.run(denied, opts(device))
    assert Process.get(:plans) == 1
    assert length(Agent.get(state, & &1.writes)) == 5
  end

  @tag :functional
  @tag :tmp_dir
  test "a lost chat receipt survives restart and stale chat destinations are skipped",
       %{url: url, tmp_dir: dir} do
    alias Synapsis.Agent.TestSupport.SessionHarness
    alias Synapsis.Session.Store
    alias SynapsisSamgita.Coordinator.{Notifications, Settings}

    harness =
      SessionHarness.setup_session!(
        tmp_dir: dir,
        session_config: %{"interactive" => true},
        install_provider?: false
      )

    on_exit(fn -> SessionHarness.cleanup!(harness) end)
    device = manager_fixture(url, harness.agent_config.id, nil)
    chat = harness.session.id
    id = device["id"]
    assert {:ok, _} = Devices.put_coordination(id, "project-1", [], chat)
    {:ok, :new, request} = Coordination.enqueue(id, event())
    {:ok, assigned} = Worker.run(request, opts(device))
    pending = assigned["notification"]
    assert pending["status"] == "pending"
    connect_manager(device)
    await(fn -> notification_status(request) == "delivered" end, 250)
    assert {:ok, [%{id: message_id, role: "assistant"}]} = Store.list_turns(chat)

    # The chat committed but the manager crashed before persisting the receipt.
    assert :ok = Supervisor.terminate_child(SynapsisSamgita.Supervisor, Coordinator)

    assert {:ok, _} =
             Coordination.update(request["id"], &{:ok, Map.put(&1, "notification", pending)})

    assert {:ok, _} = Supervisor.restart_child(SynapsisSamgita.Supervisor, Coordinator)
    await(fn -> notification_status(request) == "delivered" end, 250)

    assert {:ok, %{"notification" => %{"message_id" => ^message_id}}} =
             Coordination.get(request["id"])

    for action <- [:disabled, :archived] do
      if action == :disabled do
        assert {:ok, _} = Settings.save(id, "project-1", [], nil)
      else
        assert {:ok, _} = Settings.save(id, "project-1", [], chat)
        assert :ok = Store.set_archived(chat, true)
      end

      notice = Map.put(pending, "id", Ecto.UUID.generate())

      {:ok, entry} =
        Coordination.update(request["id"], &{:ok, Map.put(&1, "notification", notice)})

      Notifications.schedule(entry)
      await(fn -> notification_status(request) == "skipped" end, 250)
    end

    assert {:ok, [%{id: ^message_id}]} = Store.list_turns(chat)
    assert %{entries: [], dropped: 0} = Gaoxy.Test.requests(harness.provider.fixture)
  end

  test "refresh keeps the last snapshot on a failed read and cannot reuse an expired attempt's old report",
       %{url: url, state: state} do
    device = manager_fixture(url, "planner", nil)
    id = device["id"]
    {:ok, :new, parent} = Coordination.enqueue(id, event())
    {:ok, _} = Worker.run(parent, opts(device))
    update_task(state, @one, "awaiting_review", 4, report(@one))
    update_task(state, @two, "blocked", 8, Map.put(report(@two), "attempt_id", "prior-attempt"))
    expired = observe(device, @two, "attempt.expired", 61)
    assert expired["children"]["child-2"]["attempt_state"] == "expired"

    connect_manager(device)
    owner = self()
    Agent.update(state, &Map.put(&1, {:fail_once, @two}, {owner, 503}))
    assert {:error, %{status: 503}} = Coordinator.refresh(id, parent["id"])
    assert [^expired] = Coordinator.list(id)
    assert :ok = Coordinator.refresh(id, parent["id"])
    assert [current] = Coordinator.list(id)
    assert current["children"]["child-1"]["result"]["summary"] == "Verified remote output"
    assert current["children"]["child-2"]["attempt_state"] == "expired"
    refute current["children"]["child-2"]["result"]
    assert current["phase"] == "needs_attention"
    assert current["counts"].review == 1
    assert length(Agent.get(state, & &1.writes)) == 5
    assert Process.get(:plans) == 1
  end

  defp notification_status(entry) do
    {:ok, stored} = Coordination.get(entry["id"])
    stored["notification"]["status"]
  end

  @tag :functional
  @tag :tmp_dir
  test "reconnecting resumes the chat queue without submitting a second copy",
       %{url: url, tmp_dir: dir} do
    alias Synapsis.Agent.TestSupport.SessionHarness
    alias Synapsis.Session.{DynamicSupervisor, PendingInputStore, Store}

    harness =
      SessionHarness.setup_session!(
        tmp_dir: dir,
        session_config: %{"interactive" => true},
        install_provider?: false
      )

    on_exit(fn -> SessionHarness.cleanup!(harness) end)
    device = manager_fixture(url, harness.agent_config.id, nil)
    chat = harness.session.id
    id = device["id"]
    assert {:ok, _} = Devices.put_coordination(id, "project-1", [], chat)
    {:ok, :new, request} = Coordination.enqueue(id, event())
    {:ok, assigned} = Worker.run(request, opts(device))
    notice = assigned["notification"]
    :ok = DynamicSupervisor.stop_session(chat)

    {:ok, queued} =
      PendingInputStore.append_assistant(chat, notice["text"], "#{chat}/#{notice["id"]}/announce")

    receipt =
      notice
      |> Map.delete("text")
      |> Map.merge(%{"status" => "deferred", "message_id" => queued.id})

    {:ok, _} = Coordination.update(request["id"], &{:ok, Map.put(&1, "notification", receipt)})
    assert [%{"notification" => %{"status" => "deferred"}}] = Coordinator.list(id)
    connect_manager(device)

    await(
      fn -> match?([%{"notification" => %{"status" => "delivered"}}], Coordinator.list(id)) end,
      250
    )

    assert {:ok, [turn]} = Store.list_turns(chat)
    assert turn.id == queued.id
    assert [%{status: "consumed"}] = PendingInputStore.list(chat)
    assert %{entries: [], dropped: 0} = Gaoxy.Test.requests(harness.provider.fixture)
  end

  @tag :functional
  @tag :tmp_dir
  test "native WebSocket manual event plans through the real provider and exposes server report evidence",
       %{url: http_url, server: _server, state: state, tmp_dir: dir} do
    alias Synapsis.Agent.TestSupport.{DeterministicProvider, SessionHarness}
    harness = SessionHarness.setup_session!(tmp_dir: dir, install_provider?: false)
    on_exit(fn -> SessionHarness.cleanup!(harness) end)

    assert {:ok, _} =
             Synapsis.AgentConfigs.update(harness.agent_config, %{
               tools: ["memory::search"],
               config: %{
                 "workspace_path" => dir,
                 "mcp_selection" => %{"default" => "all", "sources" => %{}}
               }
             })

    owner = self()

    Gaoxy.Test.stub(harness.provider.fixture, "POST", "/v1/responses", fn conn ->
      {request, conn} = Stub.body(conn)
      planner? = JSON.encode!(request) =~ "Decompose this explicit Samgita project request"
      assert Map.get(request, "tools", []) == []
      Agent.update(state, &Map.update(&1, :provider_calls, 1, fn count -> count + 1 end))
      send(owner, if(planner?, do: :planner_requested, else: :executor_requested))

      text =
        if planner?,
          do: JSON.encode!(plan(@worker)),
          else: "Executed and verified the requested task"

      DeterministicProvider.send_sse(conn, [
        DeterministicProvider.text_chunk(text),
        DeterministicProvider.finish_chunk("stop")
      ])
    end)

    {:ok, executor_config} =
      Synapsis.AgentConfigs.create(%{
        name: "coordinator-executor-#{System.unique_integer([:positive])}",
        provider: harness.provider.name,
        model: "characterization-model",
        tools: [],
        tool_contract_version: 1,
        config: %{"workspace_path" => dir}
      })

    on_exit(fn -> Synapsis.AgentConfigs.delete(executor_config) end)

    device = manager_fixture(http_url, harness.agent_config.id, executor_config.id)
    socket = connect_manager(device)
    executor = Enum.find(Devices.list(), &(&1["agent_id"] == @worker))
    assert {:ok, _} = Inbound.connect(executor["id"])
    assert_receive {:bootstrap, worker_socket, _}, 3_000

    send(
      worker_socket,
      {:approve,
       %{
         "id" => "worker-connection-2",
         "agent_id" => @worker,
         "generation" => 2,
         "expires_at" => "2099-01-01T00:00:00Z"
       }}
    )

    assert_receive {:native_ready, ^worker_socket}, 3_000
    send(socket, {:request, "project/event.receive", %{"event" => event()}, "native-manual"})

    assert_receive {:host_response, ^socket, "project/event.receive",
                    {:ok, %{"acceptance" => "durable"}}, _},
                   3_000

    assert_receive :planner_requested, 10_000

    for task_id <- [@one, @two] do
      assert_receive {:assigned, %{"id" => ^task_id, "assignee_agent_id" => @worker}}, 20_000

      assigned =
        event("assigned-#{task_id}")
        |> Map.merge(%{"type" => "task.assigned", "task_ref" => task_id})

      send(
        worker_socket,
        {:request, "project/event.receive", %{"event" => assigned}, "execute-#{task_id}"}
      )

      assert_receive {:host_response, ^worker_socket, "project/event.receive",
                      {:ok, %{"acceptance" => "durable"}}, _},
                     3_000
    end

    await(fn -> match?([%{"phase" => "awaiting_results"}], Coordinator.list(device["id"])) end)
    assert :ok = Supervisor.terminate_child(SynapsisSamgita.Supervisor, Coordinator)
    assert {:ok, _} = Supervisor.restart_child(SynapsisSamgita.Supervisor, Coordinator)
    send(socket, {:request, "project/event.receive", %{"event" => event()}, "native-duplicate"})
    assert_receive {:host_response, ^socket, "project/event.receive", {:ok, _}, _}, 3_000

    for task_id <- [@one, @two] do
      assert_receive {:attempt_reported, %{"task_ref" => ^task_id} = reported}, 20_000

      send(
        socket,
        {:request, "project/event.receive", %{"event" => reported}, "reported-#{task_id}"}
      )

      assert_receive {:host_response, ^socket, "project/event.receive", {:ok, _}, _}, 3_000
    end

    await(fn ->
      match?([%{"phase" => "awaiting_human_review"}], Coordinator.list(device["id"]))
    end)

    [entry] = Coordinator.list(device["id"])

    for {_, child} <- entry["children"] do
      assert child["task_state"] == "awaiting_review"
      assert child["attempt_state"] == "succeeded"
      assert [%{"attempt_id" => id}] = child["artifact_references"]
      assert id == child["attempt_id"]
      assert child["evidence_scope"] == "local_execution_report"
      assert child["result"]["summary"] == "Executed and verified the requested task"
      assert is_binary(child["result"]["runtime"]["session_id"])
    end

    assert length(Agent.get(state, & &1.writes)) == 5
    assert Agent.get(state, & &1.provider_calls) == 3
    refute_receive :planner_requested, 100
    assert {:ok, %{"processing_status" => "completed"}} = Inbox.get("manual-1", device["id"])
  end

  defp await(fun, count \\ 100)
  defp await(fun, 0), do: assert(fun.())

  defp await(fun, count) do
    if fun.(),
      do: :ok,
      else:
        (
          Process.sleep(20)
          await(fun, count - 1)
        )
  end
end
