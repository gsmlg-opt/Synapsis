defmodule SynapsisSamgita.Coordinator.Steps do
  @moduledoc """
  A sequential tree is one saved plan. Its step counts confirmed assignments.
  Changing the project setting never converts an existing parallel tree.
  """
  alias Synapsis.Samgita.Devices
  alias SynapsisSamgita.Coordinator.Settings

  # Samgita v0.6.5 gives an Attempt 900 seconds to execute. Silence is a
  # reason to ask the operator to inspect it, never proof of failure.
  @quiet_seconds 15 * 60
  @hints %{
    "sequence_paused" => "Choose One at a time in project settings to resume this plan.",
    "manager_unavailable" => "Check that the original manager is enabled and connected.",
    "responsible_manager_required" =>
      "Restore the responsible manager role and route in Samgita.",
    "project_inactive" => "Check that this Samgita project is active.",
    "parent_unavailable" =>
      "Check the parent task in Samgita. It must be open and free of holds.",
    "assignee_unavailable" => "Check the next worker’s project membership and selection.",
    "assignment_changed" => "Check the changed assignment in Samgita before continuing.",
    "tree_changed" => "Check that the tasks still belong to the original project and parent.",
    "prerequisite_changed" => "Recheck the earlier steps and their acceptance in Samgita.",
    "progress_unavailable" =>
      "Progress could not be verified. Check the connection and project access."
  }

  def enabled?(entry) do
    Devices.coordination(entry["device_id"], entry["project_id"])["dispatch_mode"] == "sequential"
  end

  def check_mode(entry), do: if(enabled?(entry), do: :ok, else: {:error, :sequence_paused})

  def next(entry), do: Enum.at(entry["plan"]["tasks"], entry["step"])

  def label(%{"step" => 0}), do: "Waiting to start"
  def label(entry), do: "Step #{entry["step"]} of #{length(entry["plan"]["tasks"])}"

  def ordered_children(entry),
    do: Enum.sort_by(entry["children"], fn {key, _} -> {byte_size(key), key} end)

  def dispatch_batch(entry) do
    steps = Enum.with_index(entry["plan"]["tasks"], 1)
    if is_integer(entry["step"]), do: Enum.slice(steps, entry["step"], 1), else: steps
  end

  def watch?(%{"step" => step, "phase" => phase}) when is_integer(step),
    do: phase in ~w(awaiting_results awaiting_human_review ready_for_next_step needs_attention)

  def watch?(_), do: false

  def check_manager(entry, device, context, conn) do
    project_id = entry["project_id"]

    cond do
      device["agent_id"] != conn.agent_id or !match?({:ok, _}, Settings.manager_name(device)) ->
        {:error, :manager_unavailable}

      !match?(%{"id" => ^project_id, "state" => "active"}, context["project"]) ->
        {:error, :project_inactive}

      true ->
        :ok
    end
  end

  def check_parent(%{"root_task_id" => id} = entry, conn, api) when is_binary(id) do
    project = entry["project_id"]

    case api.get_task(conn, project, id) do
      {:ok,
       %{
         "id" => ^id,
         "project_id" => ^project,
         "state" => "open",
         "adopted" => true,
         "execution_hold" => false
       }} ->
        :ok

      {:ok, _} ->
        {:error, :parent_unavailable}

      error ->
        error
    end
  end

  # The first command may still have to create the parent.
  def check_parent(%{"step" => 0}, _, _), do: :ok
  def check_parent(_, _, _), do: {:error, :parent_unavailable}

  # A receipt identifies the mutation. The returned Task must also match
  # the project, parent and requested operation before it can feed a new one.
  def confirm(%{"step" => _} = entry, name, task) do
    command = entry["commands"][name]
    payload = command["payload"]
    parent = if name != "root", do: entry["root_task_id"]

    valid =
      is_binary(task["id"]) and is_integer(task["version"]) and
        task["project_id"] == entry["project_id"] and task["parent_task_id"] == parent and
        task["adopted"] == true and
        case command["operation"] do
          "create" ->
            task["state"] == "open" and task["execution_hold"] == false and
              is_nil(task["assignee_agent_id"])

          "assign" ->
            task["id"] == payload["task_id"] and task["version"] > payload["expected_version"] and
              task["assignee_agent_id"] == payload["assignee_agent_id"]
        end

    if valid, do: :ok, else: {:error, :unexpected_task_response}
  end

  def confirm(_, _, _), do: :ok

  # Use the saved assignment command, not the mutable projection.
  def check_child(%{"step" => step} = entry, key, task) when is_integer(step) do
    receipt = entry["commands"][key <> ":assign"]
    expected = get_in(receipt, ["payload", "assignee_agent_id"])

    cond do
      task["project_id"] != entry["project_id"] or task["parent_task_id"] != entry["root_task_id"] or
        task["adopted"] != true or !is_boolean(task["execution_hold"]) ->
        {:error, :tree_changed}

      receipt["status"] != "confirmed" or receipt["payload"]["task_id"] != task["id"] or
        !is_binary(expected) or task["assignee_agent_id"] != expected ->
        {:error, :assignment_changed}

      is_integer(entry["children"][key]["task_version"]) and
          task["version"] < entry["children"][key]["task_version"] ->
        {:error, :stale_snapshot}

      true ->
        :ok
    end
  end

  def check_child(_, _, _), do: :ok

  def progress(old, child, now) do
    last = if activity(old) != activity(child), do: now, else: old["last_progress_at"] || now

    stalled =
      child["task_state"] in ~w(open in_progress) and child["reopened"] != true and
        child["execution_hold"] != true and now - last >= @quiet_seconds

    Map.merge(child, %{"last_progress_at" => last, "stalled" => stalled})
  end

  # The first authoritative read fills in optional false flags. It is not
  # evidence that the worker has acted since assignment.
  defp activity(child) do
    {child["task_state"], child["attempt_id"], child["progress"], child["execution_hold"] == true,
     child["reopened"] == true}
  end

  def blocked(tree, %{status: status}) when status in [401, 403],
    do: blocked(tree, :responsible_manager_required)

  def blocked(tree, reason) do
    key = if is_atom(reason), do: Atom.to_string(reason)

    if Map.has_key?(@hints, key) do
      tree |> Map.delete("read_failures") |> Map.put("step_blocker", key)
    else
      failures = min((tree["read_failures"] || 0) + 1, 3)
      tree = Map.put(tree, "read_failures", failures)
      if failures == 3, do: Map.put(tree, "step_blocker", "progress_unavailable"), else: tree
    end
  end

  def hint(%{"step_blocker" => reason}) when is_binary(reason), do: @hints[reason]

  def hint(%{"phase" => "needs_attention"} = entry) do
    if Enum.any?(entry["children"], fn {_, child} -> child["stalled"] end),
      do: "No progress for 15 minutes. Check the worker and its task in Samgita.",
      else: "Resolve the affected task in Samgita before continuing."
  end

  def hint(%{"phase" => "awaiting_human_review"}), do: "Review and accept this step in Samgita."
  def hint(%{"phase" => "children_accepted"}), do: "Review the parent task separately in Samgita."
  def hint(%{"phase" => "ready_for_next_step"}), do: "Verifying all steps in Samgita."
  def hint(_), do: nil
end
