defmodule SynapsisSamgita.Coordinator.Worker do
  @moduledoc false
  alias Synapsis.Samgita.{Coordination, Devices, Inbox}
  alias SynapsisSamgita.{API, Inbound}
  alias SynapsisSamgita.Coordinator.{Notifications, Planner, Progress, Settings}

  def run(entry, opts \\ []) do
    token = Ecto.UUID.generate()

    with {:ok, entry} <-
           Coordination.update(entry["id"], fn current ->
             if current["phase"] in ~w(queued planning planned dispatching recovering),
               do: {:ok, Map.put(current, "owner_token", token)},
               else: {:error, :already_processed}
           end),
         {:ok, device} <- Devices.get(entry["device_id"]),
         {:ok, conn} <- connection(entry, opts),
         {:ok, context} <- api(opts).project_context(conn, entry["project_id"]),
         :ok <- Settings.authorized(context, conn.agent_id) do
      case entry["event"]["type"] do
        "manual.triggered" -> decompose(entry, device, context, opts)
        _ -> observe(entry, conn, opts)
      end
    else
      {:error, :already_processed} ->
        :ok

      {:error, reason} ->
        Coordination.owned(entry["id"], token, fn current ->
          {:ok, Map.merge(current, failure(current, reason))}
        end)
    end
  end

  defp decompose(%{"phase" => "planning"} = entry, _, _, _),
    do: put(entry, %{"phase" => "recovery_required", "last_error" => "planning_interrupted"})

  defp decompose(%{"phase" => "queued"} = entry, device, context, opts) do
    candidates = Settings.candidates(device, entry["project_id"], context)
    planner = Keyword.get(opts, :planner, Planner)

    with true <- device["source_kind"] == "agent" and candidates != [],
         {:ok, entry} <- put(entry, %{"phase" => "planning"}),
         {:ok, plan} <-
           planner.plan(device, entry["event"], candidates,
             owner: opts[:owner],
             on_session: fn handle ->
               case put(entry, %{"planning_session" => handle}) do
                 {:ok, _} -> :ok
                 error -> error
               end
             end
           ),
         :ok <- validate_plan(plan, candidates),
         {:ok, entry} <- put(entry, %{"phase" => "planned", "plan" => plan}) do
      dispatch(entry, opts)
    else
      false ->
        put(entry, %{"phase" => "blocked", "last_error" => "no_registered_executor_or_planner"})

      {:error, reason} ->
        put(entry, %{"phase" => "blocked", "last_error" => reason_text(reason)})
    end
  end

  defp decompose(entry, _, _, opts), do: dispatch(entry, opts)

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

  defp dispatch(entry, opts) do
    with {:ok, entry} <- put(entry, %{"phase" => "dispatching"}),
         {:ok, root, entry} <- root(entry, opts),
         {:ok, entry} <- children(entry, root["id"], opts),
         {:ok, entry} <- finish_dispatch(entry) do
      Inbox.mark_processed(
        entry["event_id"],
        "Task tree assigned; execution results require human review.",
        nil,
        entry["device_id"]
      )

      {:ok, entry}
    else
      {:error, reason} ->
        put(entry, %{"phase" => "recovery_required", "last_error" => reason_text(reason)})
    end
  end

  defp finish_dispatch(entry) do
    Coordination.owned(entry["id"], entry["owner_token"], fn current ->
      {:ok, Progress.finish(current)}
    end)
  end

  defp root(entry, opts) do
    parent = entry["event"]["task_ref"] || get_in(entry, ["event", "payload", "data", "task_id"])

    if is_binary(parent) do
      with {:ok, conn} <- connection(entry, opts),
           {:ok, task} <- api(opts).get_task(conn, entry["project_id"], parent),
           {:ok, entry} <- put(entry, %{"root_task_id" => task["id"]}),
           do: {:ok, task, entry}
    else
      workers = Enum.map(entry["plan"]["tasks"], & &1["assignee_agent_id"])

      with {:ok, task, entry} <-
             command(entry, "root", "create", %{"title" => entry["plan"]["title"]}, workers, opts),
           {:ok, entry} <- put(entry, %{"root_task_id" => task["id"]}),
           do: {:ok, task, entry}
    end
  end

  defp children(entry, parent, opts) do
    entry["plan"]["tasks"]
    |> Enum.with_index(1)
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
          with {:ok, conn} <- current_authority(entry, workers, opts),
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
         {:ok, %{"resource_id" => id}} <-
           receipt(api(opts), conn, entry["project_id"], command["command_id"], "task.created"),
         {:ok, task} <- api(opts).get_task(conn, entry["project_id"], id) do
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
         {:ok, %{"assignee_agent_id" => assignee} = task} <-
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
      &(&1["command_id"] == command_id and &1["type"] == type),
      api
    )
  end

  defp confirm(entry, name, result) do
    with {:ok, entry} <-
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

      if is_integer(child["task_version"]) and is_integer(fields["task_version"]) and
           child["task_version"] > fields["task_version"],
         do: {:ok, current},
         else: {:ok, put_in(current, ["children", name], Map.merge(child, fields))}
    end)
  end

  defp put(%{"event" => %{"type" => "manual.triggered"}} = entry, %{"phase" => phase} = fields)
       when phase in ~w(recovery_required blocked) do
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
         candidates = Settings.candidates(device, entry["project_id"], context) do
      if Enum.all?(workers, &(&1 in candidates)),
        do: {:ok, conn},
        else: {:error, :assignee_unavailable}
    else
      {:error, _} = error -> error
      _ -> {:error, :ownership_lost}
    end
  end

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
