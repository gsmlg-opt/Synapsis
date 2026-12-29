defmodule SynapsisSamgita.Coordinator.Worker do
  @moduledoc false
  alias Synapsis.Samgita.{Coordination, Devices, Inbox}
  alias SynapsisSamgita.{API, Inbound}

  alias SynapsisSamgita.Coordinator.{
    Delivery,
    Issue,
    Notifications,
    Planner,
    Progress,
    Settings,
    Steps
  }

  @doc "Recheck one saved sequence. Only a complete, current tree can release the next assignment."
  def follow(entry, opts \\ []) do
    now = Keyword.get(opts, :now, System.system_time(:second))

    with true <- Steps.watch?(entry),
         :ok <- Steps.check_mode(entry),
         {:ok, device} <- Devices.get(entry["device_id"]),
         {:ok, conn} <- connection(entry, opts),
         {:ok, context} <- api(opts).project_context(conn, entry["project_id"]),
         :ok <- Settings.authorized(context, conn.agent_id),
         :ok <- Steps.check_manager(entry, device, context, conn),
         :ok <- Steps.check_parent(entry, conn, api(opts)),
         {:ok, tasks} <- Progress.read_children(entry, conn, api(opts)) do
      candidates = Settings.candidates(device, entry["project_id"], context)

      with {:ok, %{"phase" => "ready_for_next_step"} = current} <-
             Progress.checked(entry, tasks, now, candidates) do
        advance(current, opts)
      end
    else
      false -> :ok
      {:error, reason} -> Progress.blocked(entry, reason)
    end
  end

  defp advance(entry, opts) do
    token = Ecto.UUID.generate()

    with {:ok, claimed} <-
           Coordination.update(entry["id"], fn current ->
             if current["phase"] == "ready_for_next_step" and current["step"] == entry["step"] and
                  current["owner_token"] == entry["owner_token"] do
               {:ok, Map.merge(current, %{"phase" => "dispatching", "owner_token" => token})}
             else
               {:error, :ownership_lost}
             end
           end) do
      dispatch(claimed, opts)
    end
  end

  def run(entry, opts \\ []) do
    token = Ecto.UUID.generate()

    with {:ok, entry} <-
           Coordination.update(entry["id"], fn current ->
             if current["phase"] in ~w(queued pilot_waiting planning planned dispatching recovering reporting),
               do: {:ok, Map.put(current, "owner_token", token)},
               else: {:error, :already_processed}
           end),
         {:ok, device} <- Devices.get(entry["device_id"]),
         {:ok, conn} <- connection(entry, opts),
         {:ok, context} <- api(opts).project_context(conn, entry["project_id"]),
         :ok <- Settings.authorized(context, conn.agent_id) do
      case entry["event"]["type"] do
        "manual.triggered" -> decompose(entry, device, context, opts)
        "github.issues" -> pilot(entry, device, context, conn, opts)
        _ -> observe(entry, conn, opts)
      end
    else
      {:error, :already_processed} ->
        :ok

      {:error, reason} when is_map_key(entry, "step") ->
        interrupted(Map.put(entry, "owner_token", token), reason)

      {:error, reason} ->
        Coordination.owned(entry["id"], token, fn current ->
          fields =
            if current["event"]["type"] == "github.issues",
              do: pilot_failure(current, reason),
              else: failure(current, reason)

          {:ok, Map.merge(current, fields)}
        end)
    end
  end

  defp pilot(%{"phase" => "reporting"} = entry, _, _, conn, opts),
    do: report_dispatch(entry, conn, opts)

  defp pilot(%{"phase" => "planning"} = entry, _, _, _, _),
    do: put(entry, %{"phase" => "recovery_required", "last_error" => "planning_interrupted"})

  defp pilot(%{"phase" => phase} = entry, device, context, conn, opts)
       when phase in ["queued", "pilot_waiting"] do
    case Issue.prepare(entry, device, context, conn, api(opts)) do
      {:ok, request, candidates} ->
        plan(entry, device, request, candidates, opts)

      {:existing, task} ->
        # Redelivery to another manager can recover the existing Task. Only
        # the original journal may resume its outstanding mutation commands.
        with {:ok, entry} <- put(entry, %{"root_task_id" => task["id"]}),
             {:ok, entry} <-
               put_child(entry, "issue", %{
                 "task_id" => task["id"],
                 "title" => task["title"],
                 "task_version" => task["version"],
                 "task_state" => task["state"],
                 "assignee_agent_id" => task["assignee_agent_id"]
               }) do
          report_dispatch(entry, conn, opts)
        end

      {:error, reason} ->
        put(entry, pilot_failure(entry, reason))
    end
  end

  defp pilot(entry, _, _, _, opts), do: dispatch(entry, opts)

  defp pilot_failure(entry, reason) do
    retry = (entry["retry_count"] || 0) + 1
    capacity = match?(%{code: "capacity_exceeded"}, reason)

    temporary =
      case reason do
        %{status: status} -> status in [nil, 408, 429] or status in 500..599
        _ -> reason in [:timeout, :conflict]
      end

    phase = entry["phase"]

    cond do
      phase == "reporting" and retry <= 8 ->
        backoff("reporting", retry, reason)

      phase in ["queued", "pilot_waiting"] and
          (capacity or reason == :no_registered_sigma_worker or (temporary and retry <= 6)) ->
        backoff("pilot_waiting", retry, reason)

      phase in ["queued", "pilot_waiting"] ->
        %{"phase" => "blocked", "last_error" => reason_text(reason)}

      true ->
        %{"phase" => "recovery_required", "last_error" => reason_text(reason)}
    end
  end

  defp backoff(phase, retry, reason) do
    delay = 1_000 * Integer.pow(2, min(retry - 1, 5))

    %{
      "phase" => phase,
      "retry_count" => retry,
      "last_error" => reason_text(reason),
      "retry_at" => System.system_time(:millisecond) + delay
    }
  end

  defp decompose(%{"phase" => "planning"} = entry, _, _, _),
    do: put(entry, %{"phase" => "recovery_required", "last_error" => "planning_interrupted"})

  defp decompose(%{"phase" => "queued"} = entry, device, context, opts) do
    candidates = Settings.candidates(device, entry["project_id"], context)
    plan(entry, device, entry["event"], candidates, opts)
  end

  defp decompose(entry, _, _, opts), do: dispatch(entry, opts)

  defp plan(entry, device, request, candidates, opts) do
    planner = Keyword.get(opts, :planner, Planner)
    issue = entry["event"]["type"] == "github.issues"
    sequential = not issue and Steps.enabled?(entry)

    with true <- device["source_kind"] == "agent" and candidates != [],
         {:ok, entry} <-
           put(entry, %{
             "phase" => "planning",
             "retry_count" => 0,
             "retry_at" => 0,
             "last_error" => nil
           }),
         {:ok, plan} <-
           planner.plan(device, request, candidates,
             issue: issue,
             sequential: sequential,
             owner: opts[:owner],
             on_session: fn handle ->
               case put(entry, %{"planning_session" => handle}) do
                 {:ok, _} -> :ok
                 error -> error
               end
             end
           ),
         {:ok, plan} <- checked_plan(issue, plan, request, candidates),
         fields = %{"phase" => "planned", "plan" => plan},
         {:ok, entry} <- put(entry, if(sequential, do: Map.put(fields, "step", 0), else: fields)) do
      dispatch(entry, opts)
    else
      false ->
        put(entry, %{"phase" => "blocked", "last_error" => "no_registered_executor_or_planner"})

      {:error, reason} ->
        put(entry, %{"phase" => "blocked", "last_error" => reason_text(reason)})
    end
  end

  defp checked_plan(true, plan, request, candidates),
    do: Issue.validate(plan, request, candidates)

  defp checked_plan(false, plan, _, candidates) do
    with :ok <- validate_plan(plan, candidates), do: {:ok, plan}
  end

  def validate_plan(%{"title" => title, "tasks" => tasks}, candidates)
      when is_binary(title) and is_list(tasks) and length(tasks) in 1..10 do
    if text?(title, 200) and
         Enum.all?(tasks, fn
           %{
             "title" => title,
             "description" => description,
             "assignee_agent_id" => assignee,
             "required_capabilities" => capabilities
           }
           when is_list(capabilities) ->
             text?(title, 200) and text?(description, 20_000) and assignee in candidates and
               Enum.all?(capabilities, &(&1 == "project_events.v1"))

           _ ->
             false
         end),
       do: :ok,
       else: {:error, :invalid_plan}
  end

  def validate_plan(_, _), do: {:error, :invalid_plan}

  defp text?(value, max),
    do: is_binary(value) and String.trim(value) != "" and byte_size(value) <= max

  # One Task is both the source's root and the only implementation. Store
  # one local progress slot for it without creating a placeholder parent.
  defp dispatch(%{"event" => %{"type" => "github.issues"}} = entry, opts) do
    [task] = entry["plan"]["tasks"]
    workers = [task["assignee_agent_id"]]
    source = Issue.source(entry)

    attrs =
      task
      |> Map.take(~w(title description required_capabilities))
      |> Map.put("pilot_source_id", source["source_id"])

    with {:ok, entry} <- put(entry, %{"phase" => "dispatching"}),
         {:ok, created, entry} <- command(entry, "issue:create", "create", attrs, workers, opts),
         true <- Issue.same_source?(source, created["pilot"]),
         true <-
           created["project_id"] == entry["project_id"] and is_nil(created["parent_task_id"]),
         true <-
           is_nil(created["assignee_agent_id"]) or
             get_in(entry, ["commands", "issue:assign", "status"]) in ["requested", "confirmed"],
         {:ok, entry} <- put(entry, %{"root_task_id" => created["id"]}),
         {:ok, entry} <-
           put_child(entry, "issue", %{
             "task_id" => created["id"],
             "title" => task["title"],
             "assignee_agent_id" => task["assignee_agent_id"]
           }),
         {:ok, assigned, entry} <-
           command(
             entry,
             "issue:assign",
             "assign",
             %{
               "task_id" => created["id"],
               "expected_version" => created["version"],
               "assignee_agent_id" => task["assignee_agent_id"]
             },
             workers,
             opts
           ),
         true <-
           assigned["id"] == created["id"] and
             assigned["assignee_agent_id"] == task["assignee_agent_id"],
         {:ok, entry} <-
           put_child(entry, "issue", %{
             "task_state" => assigned["state"],
             "task_version" => assigned["version"]
           }),
         {:ok, entry} <- put(entry, %{"phase" => "reporting"}),
         {:ok, conn} <- connection(entry, opts) do
      report_dispatch(entry, conn, opts)
    else
      false ->
        put(entry, %{"phase" => "recovery_required", "last_error" => "task_source_mismatch"})

      {:error, reason} ->
        put(entry, %{"phase" => "recovery_required", "last_error" => reason_text(reason)})
    end
  end

  defp dispatch(entry, opts) do
    with {:ok, entry} <- put(entry, %{"phase" => "dispatching"}),
         {:ok, root, entry} <- root(entry, opts),
         {:ok, entry} <- children(entry, root["id"], opts),
         {:ok, entry} <- finish_dispatch(entry) do
      if entry["step"] in [nil, 1] do
        Inbox.mark_processed(
          entry["event_id"],
          "Plan dispatched. Execution results require human review.",
          nil,
          entry["device_id"]
        )
      end

      {:ok, entry}
    else
      {:error, reason} ->
        interrupted(entry, reason)
    end
  end

  # A failed prerequisite read can be repeated. An interrupted mutation
  # needs its exact receipt and may never re-enter the periodic check.
  defp interrupted(entry, reason) do
    with {:ok, current} <- Coordination.get(entry["id"]),
         true <- is_integer(current["step"]),
         false <- Enum.any?(current["commands"], fn {_, c} -> c["status"] == "requested" end) do
      Progress.blocked(entry, reason)
    else
      _ -> put(entry, %{"phase" => "recovery_required", "last_error" => reason_text(reason)})
    end
  end

  defp report_dispatch(entry, conn, opts) do
    with {:ok, entry} <- put(entry, %{"phase" => "reporting"}),
         :ok <- Delivery.complete(entry, conn, api(opts)) do
      finish_dispatch(entry)
    else
      {:error, reason} -> put(entry, pilot_failure(Map.put(entry, "phase", "reporting"), reason))
    end
  end

  defp finish_dispatch(entry) do
    Coordination.owned(entry["id"], entry["owner_token"], fn current ->
      {:ok, Progress.finish(current)}
    end)
  end

  defp root(%{"step" => _, "root_task_id" => id} = entry, _) when is_binary(id),
    do: {:ok, %{"id" => id}, entry}

  defp root(entry, opts) do
    parent = entry["event"]["task_ref"] || get_in(entry, ["event", "payload", "data", "task_id"])

    if is_binary(parent) do
      with {:ok, conn} <- connection(entry, opts),
           {:ok, %{"id" => ^parent} = task} <-
             api(opts).get_task(conn, entry["project_id"], parent),
           {:ok, entry} <- put(entry, %{"root_task_id" => task["id"]}) do
        {:ok, task, entry}
      else
        {:ok, _} -> {:error, :parent_unavailable}
        error -> error
      end
    else
      workers = for {task, _} <- Steps.dispatch_batch(entry), do: task["assignee_agent_id"]

      with {:ok, task, entry} <-
             command(entry, "root", "create", %{"title" => entry["plan"]["title"]}, workers, opts),
           {:ok, entry} <- put(entry, %{"root_task_id" => task["id"]}),
           do: {:ok, task, entry}
    end
  end

  defp children(entry, parent, opts) do
    Steps.dispatch_batch(entry)
    |> Enum.reduce_while({:ok, entry}, fn {task, index}, {:ok, entry} ->
      key = "child-#{index}"
      workers = [task["assignee_agent_id"]]

      attrs =
        task
        |> Map.take(~w(title description required_capabilities))
        |> Map.put("parent_task_id", parent)

      with {:ok, created, entry} <-
             command(entry, key <> ":create", "create", attrs, workers, opts),
           {:ok, entry} <-
             put_child(entry, key, %{
               "task_id" => created["id"],
               "title" => task["title"],
               "assignee_agent_id" => task["assignee_agent_id"]
             }),
           {:ok, assigned, entry} <-
             command(
               entry,
               key <> ":assign",
               "assign",
               %{
                 "task_id" => created["id"],
                 "expected_version" => created["version"],
                 "assignee_agent_id" => task["assignee_agent_id"]
               },
               workers,
               opts
             ),
           {:ok, entry} <-
             put_child(entry, key, %{
               "task_state" => assigned["state"],
               "task_version" => assigned["version"]
             }) do
        {:cont, {:ok, entry}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp command(entry, name, operation, payload, workers, opts) do
    with {:ok, entry} <- reserve(entry, name, operation, payload) do
      command = entry["commands"][name]

      case command["status"] do
        "confirmed" ->
          {:ok, command["result"], entry}

        "requested" ->
          reconcile(entry, name, command, opts)

        "ready" ->
          with :ok <- current_source(entry, command, opts),
               {:ok, conn} <- current_authority(entry, workers, opts),
               {:ok, entry} <-
                 update_command(entry, name, %{
                   "status" => "requested",
                   "connection_id" => conn.connection_id
                 }) do
            case send_command(api(opts), conn, entry, command) do
              {:ok, result} -> confirm(entry, name, result)
              {:error, _} -> reconcile(entry, name, entry["commands"][name], opts)
            end
          end
      end
    end
  end

  # Recheck after the planning turn and after any interruption. An existing
  # binding may only be assigned by its saved Task ID, never by Issue text.
  defp current_source(%{"event" => %{"type" => "github.issues"}} = entry, command, opts) do
    source = Issue.source(entry)

    with {:ok, conn} <- connection(entry, opts),
         {:ok, current} <-
           api(opts).get_pilot_source(conn, entry["project_id"], source["source_id"]),
         true <-
           Issue.same_source?(source, current) and
             current["task_id"] == command["payload"]["task_id"] do
      :ok
    else
      false -> {:error, :pilot_binding_changed}
      error -> error
    end
  end

  defp current_source(_, _, _), do: :ok

  defp reserve(entry, name, operation, payload) do
    id = Ecto.UUID.generate()

    Coordination.owned(entry["id"], entry["owner_token"], fn current ->
      command = %{
        "command_id" => id,
        "operation" => operation,
        "payload" => payload,
        "status" => "ready"
      }

      {:ok, Map.update!(current, "commands", &Map.put_new(&1, name, command))}
    end)
  end

  defp send_command(api, conn, entry, %{"operation" => "create"} = command),
    do:
      api.create_task(conn, entry["project_id"], command["payload"],
        command_id: command["command_id"]
      )

  defp send_command(api, conn, entry, %{"operation" => "assign", "payload" => payload} = command),
    do:
      api.assign_task(
        conn,
        entry["project_id"],
        payload["task_id"],
        payload["expected_version"],
        payload["assignee_agent_id"],
        command_id: command["command_id"]
      )

  defp reconcile(entry, name, %{"operation" => "create"} = command, opts) do
    with {:ok, conn} <- connection(entry, opts),
         {:ok, %{"resource_id" => id} = event} <-
           receipt(api(opts), conn, entry["project_id"], command["command_id"], "task.created"),
         {:ok, %{"id" => ^id} = task} <- api(opts).get_task(conn, entry["project_id"], id),
         true <-
           is_integer(task["version"]) and
             task["version"] == get_in(event, ["after_state", "version"]) do
      confirm(entry, name, task)
    else
      _ -> {:error, :create_outcome_unconfirmed}
    end
  end

  defp reconcile(entry, name, %{"operation" => "assign", "payload" => payload} = command, opts) do
    with {:ok, conn} <- connection(entry, opts),
         {:ok, %{"resource_id" => id}} <-
           receipt(api(opts), conn, entry["project_id"], command["command_id"], "task.assigned"),
         true <- id == payload["task_id"],
         {:ok, %{"id" => ^id, "assignee_agent_id" => assignee} = task} <-
           api(opts).get_task(conn, entry["project_id"], payload["task_id"]),
         true <- assignee == payload["assignee_agent_id"] do
      confirm(entry, name, task)
    else
      _ -> {:error, :assignment_outcome_unconfirmed}
    end
  end

  defp receipt(api, conn, project_id, command_id, type) do
    SynapsisSamgita.Execution.Receipts.find(
      conn,
      project_id,
      &(&1["command_id"] == command_id and &1["type"] == type and
          &1["actor"] == "agent:" <> conn.agent_id and &1["project_id"] == project_id and
          &1["resource_type"] == "task"),
      api
    )
  end

  defp confirm(entry, name, result) do
    with :ok <- Steps.confirm(entry, name, result),
         {:ok, entry} <-
           update_command(entry, name, %{"status" => "confirmed", "result" => result}),
         do: {:ok, result, entry}
  end

  defp update_command(entry, name, fields),
    do:
      Coordination.owned(entry["id"], entry["owner_token"], fn current ->
        {:ok, update_in(current, ["commands", name], &Map.merge(&1, fields))}
      end)

  defp put_child(entry, name, fields) do
    Coordination.owned(entry["id"], entry["owner_token"], fn current ->
      child = current["children"][name] || %{}

      cond do
        is_integer(child["task_version"]) and is_integer(fields["task_version"]) and
            child["task_version"] >= fields["task_version"] ->
          {:ok, current}

        is_integer(current["step"]) and is_integer(fields["task_version"]) ->
          projected = Steps.progress(child, Map.merge(child, fields), System.system_time(:second))
          {:ok, put_in(current, ["children", name], projected)}

        true ->
          {:ok, put_in(current, ["children", name], Map.merge(child, fields))}
      end
    end)
  end

  defp put(%{"event" => %{"type" => type}} = entry, %{"phase" => phase} = fields)
       when type in ~w(manual.triggered github.issues) and phase in ~w(recovery_required blocked) do
    Coordination.owned(entry["id"], entry["owner_token"], fn current ->
      next = Map.merge(current, fields)
      {:ok, Notifications.stage(next, Progress.counts(next))}
    end)
  end

  defp put(entry, fields),
    do: Coordination.owned(entry["id"], entry["owner_token"], &{:ok, Map.merge(&1, fields)})

  defp current_authority(entry, workers, opts) do
    with true <- is_nil(opts[:owner]) or Process.alive?(opts[:owner]),
         {:ok, current} <- Coordination.get(entry["id"]),
         true <- current["owner_token"] == entry["owner_token"],
         {:ok, conn} <- connection(entry, opts),
         {:ok, context} <- api(opts).project_context(conn, entry["project_id"]),
         :ok <- Settings.authorized(context, conn.agent_id),
         {:ok, device} <- Devices.get(entry["device_id"]),
         :ok <- prerequisites(current, device, context, conn, opts),
         {:ok, candidates} <- current_candidates(current, device, context) do
      if Enum.all?(workers, &(&1 in candidates)),
        do: {:ok, conn},
        else: {:error, :assignee_unavailable}
    else
      {:error, _} = error -> error
      _ -> {:error, :ownership_lost}
    end
  end

  defp current_candidates(%{"event" => %{"type" => "github.issues"}} = entry, device, context) do
    with :ok <- Issue.active(entry, context),
         do: Issue.candidates(device, context, entry["project_id"], Issue.source(entry))
  end

  defp current_candidates(entry, device, context),
    do: {:ok, Settings.candidates(device, entry["project_id"], context)}

  defp prerequisites(%{"step" => _} = entry, device, context, conn, opts) do
    with :ok <- Steps.check_manager(entry, device, context, conn),
         :ok <- Steps.check_parent(entry, conn, api(opts)),
         {:ok, tasks} <- Progress.read_children(entry, conn, api(opts)),
         true <-
           Enum.all?(tasks, fn {_, task} ->
             task["state"] == "accepted" and task["execution_hold"] == false
           end),
         :ok <- Steps.check_mode(entry) do
      :ok
    else
      false -> {:error, :prerequisite_changed}
      error -> error
    end
  end

  defp prerequisites(_, _, _, _, _), do: :ok

  defp observe(entry, conn, opts) do
    case Progress.observe(entry, conn, api(opts)) do
      :ok ->
        with {:ok, updated} <- put(entry, %{"phase" => "completed", "last_error" => nil}) do
          Inbox.mark_processed(
            entry["event_id"],
            "Project progress observed.",
            nil,
            entry["device_id"]
          )

          {:ok, updated}
        end

      :untracked ->
        put(entry, %{"phase" => "completed"})

      {:error, reason} ->
        put(entry, failure(entry, reason))
    end
  end

  # Only a read can be retried without reconciling a command receipt.
  defp failure(entry, reason) do
    retryable =
      case reason do
        %{status: status} -> status in [nil, 408, 429] or status in 500..599
        _ -> reason in [:conflict, :timeout]
      end

    phase =
      if entry["event"]["type"] != "manual.triggered" and retryable,
        do: "recovering",
        else: "blocked"

    %{"phase" => phase, "last_error" => reason_text(reason)}
  end

  defp connection(entry, opts),
    do:
      if(is_function(opts[:connection], 0),
        do: opts[:connection].(),
        else: Inbound.api_conn(entry["device_id"])
      )

  defp api(opts), do: Keyword.get(opts, :api, API)
  defp reason_text(%{code: code}), do: code
  defp reason_text(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_text(_), do: "coordination_failed"
end
