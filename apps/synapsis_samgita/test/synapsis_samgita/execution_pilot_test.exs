defmodule SynapsisSamgita.ExecutionPilotTest do
  use ExUnit.Case, async: false
  alias Synapsis.Samgita.Executions
  alias SynapsisSamgita.Execution.{Pilot, Runtime, Worker}
  alias SynapsisSamgita.Execution.Pilot.Command

  # These adapters never connect to GitHub, a provider or a running Sigma.
  # Git, the checkout, regression process and Concord journal are real.
  defmodule GitHub do
    def repository(_), do: :ok
    def head(%{"base_ref" => branch} = source, branch), do: {:ok, source["base_sha"]}
    def head(_, _), do: {:ok, Process.get(:head)}

    def push(_, _, branch, previous, sha) do
      assert previous == Process.get(:head)
      assert branch == "agent/" <> Process.get(:task)["id"]

      assert {:ok, %{"phase" => "push_requested", "head_sha" => ^sha}} =
               Executions.get(Process.get(:id))

      Process.put(:head, sha)
      if Process.get(:revoke_after_push), do: Process.put(:revoked, true)
      Process.put(:push_count, Process.get(:push_count, 0) + 1)
      {:error, :lost_push_reply}
    end

    def pulls(source, branch) do
      repo = %{"id" => 123, "full_name" => source["repository"]}

      pr = %{
        "number" => 42,
        "state" => "open",
        "head" => %{"ref" => branch, "sha" => Process.get(:head), "repo" => repo},
        "base" => %{"ref" => source["base_ref"], "sha" => source["base_sha"], "repo" => repo}
      }

      {:ok, List.duplicate(pr, Process.get(:pulls, 0))}
    end

    def open(_, _) do
      assert {:ok, %{"phase" => "pr_requested"}} = Executions.get(Process.get(:id))
      Process.put(:open_count, Process.get(:open_count, 0) + 1)
      Process.put(:pulls, Process.get(:after_open, 1))
      {:error, :lost_open_reply}
    end
  end

  defmodule API do
    def get_task(_, _, _), do: {:ok, Process.get(:task)}

    def get_pilot_source(_, _, _) do
      task = Process.get(:task)

      if Process.get(:revoked),
        do: {:error, :forbidden},
        else: {:ok, Map.put(task["pilot"], "task_id", task["id"])}
    end

    def create_session(_, _, external_id, _) do
      refute Process.get(:previous_session) == external_id
      Process.put(:previous_session, external_id)
      {:ok, %{"id" => Ecto.UUID.generate()}}
    end

    def proof(_, _, _), do: {:ok, "sensitive-owner-proof"}
    def claim(_, _, _, _, _, _), do: {:ok, %{"id" => Ecto.UUID.generate(), "version" => 1}}

    def start(_, _, id, _, _, _) do
      Process.put(:task, Map.put(Process.get(:task), "state", "in_progress"))
      {:ok, %{"id" => id, "version" => 2}}
    end

    def progress(_, _, id, _, _, _, _), do: {:ok, %{"id" => id, "version" => 3}}
    def renew(_, _, id, version, _, _), do: {:ok, %{"id" => id, "version" => version + 1}}

    def add_artifact(_, _, _, attrs, opts) do
      assert {:ok, %{"phase" => "artifact_requested", "artifact_command_id" => cmd}} =
               Executions.get(Process.get(:id))

      assert cmd == opts[:command_id]
      task = Process.get(:task)
      assert attrs["expected_version"] == task["version"]
      ref = Map.merge(attrs, %{"id" => Ecto.UUID.generate(), "created_by_agent_id" => "agent"})

      Process.put(
        :task,
        Map.merge(task, %{"version" => task["version"] + 1, "artifact_references" => [ref]})
      )

      {:error, :lost_artifact_reply}
    end

    def report(_, _, _, version, _, outcome, _, _, _) do
      Process.put(:report_count, Process.get(:report_count, 0) + 1)

      if Process.get(:lost_report),
        do: {:error, :lost_report},
        else: {:ok, %{"version" => version + 1, "state" => outcome}}
    end

    def list_events(_, project, 0) do
      {:ok, entry} = Executions.get(Process.get(:id))

      event = %{
        "type" => "attempt.reported",
        "project_id" => project,
        "actor" => "agent:agent",
        "command_id" => entry["commands"]["report"],
        "resource_type" => "attempt",
        "resource_id" => if(Process.get(:receipt), do: entry["attempt_id"], else: "other"),
        "data" => %{"task_id" => entry["task_id"], "state" => entry["outcome"]}
      }

      {:ok, [event]}
    end
  end

  defmodule Sigma do
    def prepare(_, %{pilot_checkout: path}) do
      assert path == Process.get(:path)
      {:ok, %{"kind" => "local_agent", "thread_id" => Ecto.UUID.generate()}}
    end

    def start(handle, _) do
      Process.put(:turn_count, Process.get(:turn_count, 0) + 1)

      case Process.get(:change) do
        :none ->
          :ok

        :bad ->
          File.write!(Path.join(Process.get(:path), "lib/example.ex"), "unfixed\n")

        :ci ->
          File.write!(Path.join(Process.get(:path), ".github.yml"), "change\n")

        :revoke ->
          Process.put(:revoked, true)
          File.write!(Path.join(Process.get(:path), "lib/example.ex"), "fixed\n")

        _ ->
          File.write!(
            Path.join(Process.get(:path), "lib/example.ex"),
            "fixed #{Process.get(:turn_count)}\n"
          )
      end

      send(self(), :turn_completed)

      if Process.get(:lost_turn),
        do: {:error, :timeout},
        else: {:ok, Map.put(handle, "turn_id", Ecto.UUID.generate())}
    end

    def observe(_, :turn_completed),
      do: {:done, "succeeded", true, %{"summary" => "fake PR with secret output"}}

    def observe(_, _), do: :pending
    def cancel(_), do: :ok
  end

  setup %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "repo")
    File.mkdir_p!(Path.join(path, "lib"))
    File.write!(Path.join(path, "lib/example.ex"), "broken\n")
    git!(path, ["init", "-b", "main"])
    git!(path, ["add", "."])

    git!(path, [
      "-c",
      "user.name=Pilot",
      "-c",
      "user.email=pilot@localhost",
      "commit",
      "-m",
      "baseline"
    ])

    git!(path, ["remote", "add", "origin", "https://github.com/pilot/example.git"])

    source = %{
      "source_id" => Ecto.UUID.generate(),
      "mapping_id" => Ecto.UUID.generate(),
      "repository" => "pilot/example",
      "repository_id" => "123",
      "workflow_id" => "45",
      "issue_id" => "234",
      "issue_number" => 12,
      "base_ref" => "main",
      "base_sha" => git!(path, ["rev-parse", "HEAD"])
    }

    task = %{
      "pilot" => source,
      "id" => Ecto.UUID.generate(),
      "project_id" => Ecto.UUID.generate(),
      "version" => 2,
      "state" => "open",
      "execution_hold" => false,
      "assignee_agent_id" => "agent"
    }

    Process.put(:path, path)
    Process.put(:task, task)

    device = %{
      "id" => Ecto.UUID.generate(),
      "source_kind" => "local_agent",
      "source_id" => "sigma-id",
      "implementation" => "sigma"
    }

    cfg = %{
      "path" => path,
      "source_id" => "sigma-id",
      "regression" => [System.find_executable("grep"), "^fixed ", "lib/example.ex"],
      "test" => [System.find_executable("test"), "-s", "lib/example.ex"]
    }

    opts = [
      workspaces: %{source["repository"] => cfg},
      api: API,
      github: GitHub,
      runtime: Sigma,
      connection: {:ok, %{connection_id: "conn", agent_id: "agent"}}
    ]

    event = %{
      "type" => "task.assigned",
      "event_id" => Ecto.UUID.generate(),
      "task_ref" => task["id"],
      "project_ref" => task["project_id"],
      "payload" => %{"data" => %{"pilot_source_id" => source["source_id"], "task_version" => 2}}
    }

    {:ok, :new, entry} = Executions.enqueue(device["id"], event)
    Process.put(:id, entry["id"])

    on_exit(fn ->
      key = "coord/samgita/executions/" <> Base.url_encode64(device["id"], padding: false) <> "/"
      Concord.Turso.replace_prefix(key, [], timeout: 5_000)
    end)

    %{entry: entry, event: event, device: device, opts: opts}
  end

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  defp git!(path, args) do
    assert {:ok, 0, output} = Command.run(path, ["git" | args], 20_000)
    String.trim(output)
  end

  defp run(ctx), do: Worker.run(ctx.entry, ctx.device, ctx.opts)

  test "read back dropped push, pull and artifact responses, then repair the same PR on a new assignment",
       ctx do
    assert {:ok, %{"phase" => "completed", "outcome" => "succeeded"} = first} = run(ctx)
    result = first["report"]["result"]
    assert result["pilot"]["tests"]["baseline"]["exit_code"] == 1
    assert result["pilot"]["tests"]["suite"]["exit_code"] == 0
    assert result["reference"] == "https://github.com/pilot/example/pull/42"
    assert result["artifact_id"] == first["artifact_id"]
    assert first["task_version"] == 3
    assert first["head_sha"] == git!(Process.get(:path), ["rev-parse", "HEAD"])
    assert %{status: :observed, pr_number: 42} = Pilot.observe(first, GitHub)
    refute inspect(first) =~ "sensitive-owner-proof"
    refute inspect(first) =~ "fake PR"
    assert :ok = run(ctx)
    assert {:ok, :existing, _} = Executions.enqueue(ctx.device["id"], ctx.event)

    Process.put(:task, Map.merge(Process.get(:task), %{"version" => 9, "state" => "open"}))

    event =
      put_in(ctx.event, ["payload", "data", "task_version"], 9)
      |> Map.put("event_id", Ecto.UUID.generate())

    assert {:ok, :new, second} = Executions.enqueue(ctx.device["id"], event)
    assert {:ok, %{"outcome" => "succeeded"} = repaired} = run(%{ctx | entry: second})
    refute repaired["head_sha"] == first["head_sha"]
    refute repaired["attempt_id"] == first["attempt_id"]
    assert hd(repaired["prior_attempts"])["attempt_id"] == first["attempt_id"]
    assert Process.get(:turn_count) == 2
    assert Process.get(:push_count) == 2
    assert Process.get(:open_count) == 1
    assert {:ok, :existing, ^repaired} = Executions.enqueue(ctx.device["id"], ctx.event)
  end

  for change <- [:none, :bad, :ci, :revoke] do
    test "rejects #{change} despite a successful terminal event", ctx do
      Process.put(:change, unquote(change))
      assert {:ok, %{"outcome" => "failed", "effects_resolved" => true}} = run(ctx)
      refute Process.get(:push_count)
      refute Process.get(:open_count)
    end
  end

  test "dirty checkout is left untouched before Sigma starts", ctx do
    file = Path.join(Process.get(:path), "lib/example.ex")
    File.write!(file, "unsaved")
    assert {:ok, %{"outcome" => "failed"}} = run(ctx)
    assert File.read!(file) == "unsaved"
    refute Process.get(:turn_count)
  end

  test "the server binding cannot fall back to a manual task when workspace configuration is absent",
       ctx do
    opts = Keyword.put(ctx.opts, :workspaces, %{})

    assert {:ok, %{"phase" => "recovery_required", "last_error" => "pilot_unavailable"}} =
             run(%{ctx | opts: opts})

    refute Process.get(:previous_session)
    refute Process.get(:turn_count)
  end

  test "revocation between push and PR creation fences the next write", ctx do
    Process.put(:revoke_after_push, true)
    assert {:ok, %{"phase" => "recovery_required", "effects_resolved" => false}} = run(ctx)
    assert Process.get(:push_count) == 1
    refute Process.get(:open_count)
    assert :ok = run(ctx)
  end

  test "a lost open response without an observable PR remains blocked", ctx do
    Process.put(:after_open, 0)
    assert {:ok, %{"phase" => "recovery_required", "effects_resolved" => false}} = run(ctx)
    assert Process.get(:open_count) == 1
    assert :ok = run(ctx)
  end

  test "a report response can be settled from its own receipt without any second write", ctx do
    Process.put(:lost_report, true)
    Process.put(:receipt, true)
    assert {:ok, %{"phase" => "completed", "server_state" => "succeeded"}} = run(ctx)
    assert :ok = run(ctx)
    assert Process.get(:report_count) == 1
    assert Process.get(:open_count) == 1
  end

  test "different Sigma repository or ambiguous PR is not evidence", ctx do
    path = Process.get(:path)
    thread = Base.url_encode64(path, padding: false) <> ".session"
    assert Runtime.repository_thread?(thread, path)
    refute Runtime.repository_thread?(thread, path <> "-other")
    Process.put(:after_open, 2)

    assert {:ok,
            %{"phase" => "recovery_required", "outcome" => "failed", "effects_resolved" => false} =
              entry} = run(ctx)

    assert %{status: :unconfirmed} = Pilot.observe(entry, GitHub)
    assert :ok = run(ctx)
    assert Process.get(:open_count) == 1
  end

  for failure <- [:lost_turn, :lost_report] do
    test "no duplicate effects on #{failure}", ctx do
      Process.put(unquote(failure), true)
      assert {:ok, %{"phase" => "recovery_required"}} = run(ctx)
      assert :ok = run(ctx)
      assert Process.get(:turn_count) == 1
      assert Process.get(:report_count) == 1
      assert Process.get(:open_count, 0) == if(unquote(failure) == :lost_turn, do: 0, else: 1)
    end
  end
end
