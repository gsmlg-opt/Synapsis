defmodule SynapsisSamgita.Coordinator.Progress do
  @moduledoc """
  Project current Samgita Tasks onto an existing manager tree. Events are hints
  to read, never commands to plan, assign, execute or accept work.
  """
  alias Synapsis.Samgita.{Coordination, Devices, Executions}
  alias SynapsisSamgita.Coordinator.{Notifications, Settings}
  alias SynapsisSamgita.{API, Inbound}

  @tracked ~w(awaiting_results awaiting_human_review needs_attention children_accepted)
  @terminal ~w(awaiting_review accepted failed blocked)
  @observations ~w(attempt_id attempt_state progress result artifact_references evidence_scope)

  def tracked?(entry), do: entry["phase"] in @tracked

  def counts(entry) do
    children = Map.values(entry["children"])

    %{
      total: length(get_in(entry, ["plan", "tasks"]) || children),
      running: Enum.count(children, &(&1["task_state"] == "in_progress")),
      review: Enum.count(children, &(&1["task_state"] == "awaiting_review")),
      accepted: Enum.count(children, &(&1["task_state"] == "accepted")),
      attention: Enum.count(children, &attention?/1)
    }
  end

  defp attention?(child) do
    child["task_state"] in ~w(blocked failed cancelled) or child["execution_hold"] == true or
      child["reopened"] == true
  end

  def finish(entry) do
    entry
    |> Map.put("last_error", nil)
    |> summarize(entry)
  end

  defp summarize(updated, previous) do
    counts = counts(updated)

    phase =
      cond do
        counts.attention > 0 -> "needs_attention"
        counts.accepted == counts.total -> "children_accepted"
        counts.review + counts.accepted == counts.total -> "awaiting_human_review"
        true -> "awaiting_results"
      end

    updated = Map.put(updated, "phase", phase)

    if phase != previous["phase"] or milestones(previous) != milestones(updated) do
      Notifications.stage(updated, counts)
    else
      updated
    end
  end

  defp milestones(entry) do
    for {key, child} <- entry["children"],
        child["task_state"] in @terminal or attention?(child),
        into: %{},
        do: {key, {child["task_state"], child["attempt_id"], child["execution_hold"]}}
  end

  def observe(entry, conn, api) do
    event = entry["event"]
    task_id = event["task_ref"]

    with :ok <- validate_event(event),
         entries when is_list(entries) <-
           Coordination.list(entry["device_id"], entry["project_id"]) do
      targets =
        for parent <- entries,
            parent["project_id"] == entry["project_id"],
            {key, child} <- parent["children"],
            child["task_id"] == task_id,
            do: {parent, key}

      case targets do
        [] ->
          :untracked

        _ ->
          with {:ok, task} <- api.get_task(conn, entry["project_id"], task_id),
               :ok <- validate_task(task, entry["project_id"], task_id),
               {:ok, task} <- verified_task(task, targets, event, conn, api) do
            each(targets, fn {parent, key} -> update(parent, [{key, task}], event) end)
          else
            :superseded -> :ok
            error -> error
          end
      end
    end
  end

  defp validate_event(%{
         "type" => "attempt." <> _,
         "task_ref" => id,
         "payload" => %{
           "resource_type" => "attempt",
           "resource_id" => attempt,
           "data" => %{"task_id" => id}
         }
       })
       when is_binary(id) and is_binary(attempt),
       do: :ok

  defp validate_event(%{
         "type" => "task." <> _,
         "task_ref" => id,
         "payload" => %{"resource_type" => "task", "resource_id" => id}
       })
       when is_binary(id),
       do: :ok

  defp validate_event(_), do: {:error, :invalid_observation}

  defp validate_task(%{"id" => id, "state" => state, "version" => version} = task, project_id, id)
       when is_binary(state) and is_integer(version) do
    if task["project_id"] in [nil, project_id], do: :ok, else: {:error, :task_mismatch}
  end

  defp validate_task(_, _, _), do: {:error, :task_mismatch}

  # The latest submission can change before a delayed event is processed.
  # Use it as an identity check only. A local transcript is not PR evidence.
  defp verified_task(task, targets, event, conn, api) do
    pilots =
      for {parent, _} <- targets,
          parent["event"]["type"] == "github.issues",
          do: SynapsisSamgita.Coordinator.Issue.source(parent)

    current = get_in(task, ["latest_report", "attempt_id"])

    id =
      if event["type"] in ~w(attempt.reported attempt.effects_resolved),
        do: get_in(event, ["payload", "resource_id"]),
        else: current

    cond do
      pilots == [] ->
        {:ok, task}

      !Enum.all?(pilots, &SynapsisSamgita.Coordinator.Issue.same_source?(&1, task["pilot"])) ->
        {:error, :task_source_mismatch}

      is_binary(current) and id != current ->
        :superseded

      task["state"] not in @terminal or not is_binary(id) ->
        {:ok, Map.delete(task, "latest_report")}

      true ->
        with {:ok, report} <- api.get_attempt_report(conn, task["project_id"], id),
             true <-
               report["attempt_id"] == id and report["task_id"] == task["id"] and
                 report["agent_id"] == task["assignee_agent_id"] do
          {:ok, Map.put(task, "latest_report", report)}
        else
          false -> {:error, :attempt_report_mismatch}
          error -> error
        end
    end
  end

  @doc "Re-read only this tree, with the selected device's current authority."
  def refresh(device_id, id) do
    with {:ok, %{"device_id" => ^device_id} = parent} <- Coordination.get(id),
         true <- tracked?(parent),
         {:ok, conn} <- Inbound.api_conn(device_id),
         {:ok, context} <- API.project_context(conn, parent["project_id"]),
         :ok <- Settings.authorized(context, conn.agent_id),
         {:ok, tasks} <- read_children(parent, conn) do
      update(parent, tasks, %{})
    else
      {:error, _} = error -> error
      _ -> {:error, :coordination_unavailable}
    end
  end

  # A refresh publishes one complete snapshot. A failed sibling read must
  # not generate an announcement based on a partially refreshed tree.
  defp read_children(parent, conn) do
    Enum.reduce_while(parent["children"], {:ok, []}, fn {key, child}, {:ok, tasks} ->
      with {:ok, task} <- API.get_task(conn, parent["project_id"], child["task_id"]),
           :ok <- validate_task(task, parent["project_id"], child["task_id"]),
           {:ok, task} <- verified_task(task, [{parent, key}], %{}, conn, API) do
        {:cont, {:ok, [{key, task} | tasks]}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp update(parent, tasks, event) do
    sequence = get_in(event, ["payload", "sequence"])
    observations = for {key, task} <- tasks, do: {key, task, evidence(parent, task, event)}

    result =
      Coordination.update(parent["id"], fn current ->
        if Enum.all?(observations, fn {key, task, _} ->
             current["children"][key]["task_id"] == task["id"]
           end) do
          updated =
            Enum.reduce(observations, current, fn {key, task, fields}, tree ->
              old = tree["children"][key]

              older_task =
                is_integer(old["task_version"]) and task["version"] < old["task_version"]

              older_event =
                event != %{} and is_integer(old["report_sequence"]) and
                  (!is_integer(sequence) or sequence <= old["report_sequence"])

              if older_task or older_event,
                do: tree,
                else: put_in(tree, ["children", key], project(old, task, fields, sequence))
            end)

          # A report can arrive while later siblings are still being assigned.
          {:ok, if(tracked?(current), do: summarize(updated, current), else: updated)}
        else
          {:error, :task_mismatch}
        end
      end)

    case result do
      {:ok, updated} ->
        Notifications.schedule(updated)
        :ok

      error ->
        error
    end
  end

  defp project(old, task, fields, sequence) do
    reopened =
      task["state"] == "open" and
        (old["task_state"] not in [nil, "open"] or old["reopened"] == true or
           is_map(task["latest_report"]))

    child =
      old
      |> Map.merge(%{
        "task_version" => task["version"],
        "task_state" => task["state"],
        "assignee_agent_id" => Map.get(task, "assignee_agent_id", old["assignee_agent_id"]),
        "execution_hold" => task["execution_hold"] == true,
        "reopened" => reopened,
        "report_sequence" => sequence || old["report_sequence"]
      })

    cond do
      fields != %{} ->
        child |> Map.drop(@observations) |> Map.merge(fields)

      task["state"] == old["task_state"] and task["version"] == old["task_version"] and
          child["assignee_agent_id"] == old["assignee_agent_id"] ->
        child

      true ->
        Map.drop(child, @observations)
    end
  end

  defp evidence(parent, task, event) do
    payload = event["payload"] || %{}
    data = payload["data"] || %{}
    id = payload["resource_id"]
    report = task["latest_report"]

    cond do
      task["state"] == "in_progress" and event["type"] in ~w(attempt.started attempt.progress) ->
        %{
          "attempt_id" => id,
          "attempt_state" => "running",
          "progress" => field(data["summary"], 4_000)
        }

      event["type"] == "attempt.expired" and task["state"] == "blocked" ->
        %{"attempt_id" => id, "attempt_state" => "expired"}

      # latest_report can still refer to a previous submission when the
      # current Attempt expired or a manager blocked the Task.
      task["state"] == "blocked" and
          event["type"] not in ~w(attempt.reported attempt.effects_resolved) ->
        %{}

      task["state"] not in @terminal ->
        %{}

      is_map(report) and report["task_id"] == task["id"] and is_binary(report["attempt_id"]) and
        (event["type"] not in ~w(attempt.reported attempt.effects_resolved) or
           report["attempt_id"] == id) and
        is_binary(task["assignee_agent_id"]) and report["agent_id"] == task["assignee_agent_id"] and
        valid_outcome?(task["state"], report["state"]) and
          get_in(report, ["outcome", "status"]) == report["state"] ->
        terminal(parent, task, report["attempt_id"], report["state"], remote_result(report))

      event["type"] == "attempt.reported" and is_nil(report) and
          valid_outcome?(task["state"], data["state"]) ->
        terminal(parent, task, id, data["state"], nil)

      true ->
        %{}
    end
  end

  defp valid_outcome?(state, "succeeded"), do: state in ~w(awaiting_review accepted blocked)
  defp valid_outcome?(state, "failed"), do: state in ~w(failed blocked)
  defp valid_outcome?(_, _), do: false

  defp remote_result(%{"outcome" => %{"result" => result}}) when is_map(result) do
    result =
      result
      |> Map.take(~w(summary status reference))
      |> Map.filter(fn {_, value} -> !is_nil(field(value, 2_000)) end)

    if map_size(result) > 0, do: result
  end

  defp remote_result(_), do: nil

  defp field(value, limit) when is_binary(value) and byte_size(value) <= limit do
    if String.valid?(value) and not String.contains?(value, <<0>>), do: value
  end

  defp field(_, _), do: nil

  defp terminal(parent, task, id, state, remote) do
    local = if parent["event"]["type"] != "github.issues", do: local_result(parent, task, id)

    refs =
      Enum.filter(
        task["artifact_references"] || [],
        &(&1["attempt_id"] == id and &1["task_id"] in [nil, task["id"]])
      )

    scope =
      cond do
        local -> "local_execution_report"
        remote -> "samgita_execution_report"
        refs != [] -> "task_artifact_references"
        true -> "event_and_task_state_only"
      end

    %{
      "attempt_id" => id,
      "attempt_state" => state,
      "artifact_references" => refs,
      "result" => local || remote,
      "evidence_scope" => scope
    }
  end

  defp local_result(parent, task, attempt_id) do
    with {:ok, manager} <- Devices.get(parent["device_id"]) do
      Enum.find_value(Devices.list(), fn device ->
        with true <-
               device["base_url"] == manager["base_url"] and
                 is_binary(device["agent_id"]) and device["agent_id"] == task["assignee_agent_id"],
             {:ok, execution} <-
               Executions.get(Enum.join([device["id"], parent["project_id"], task["id"]], "/")),
             true <- execution["attempt_id"] == attempt_id do
          get_in(execution, ["report", "result"])
        else
          _ -> nil
        end
      end)
    else
      _ -> nil
    end
  end
end
