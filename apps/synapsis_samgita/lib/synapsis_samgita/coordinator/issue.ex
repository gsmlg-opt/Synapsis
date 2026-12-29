defmodule SynapsisSamgita.Coordinator.Issue do
  @moduledoc """
  Prepare one explicitly admitted GitHub Issue for a manager. The model sees
  bounded requirement text and an eligible worker ID. Source identity, workspace,
  branch, permissions and task relationships stay outside its control.
  """
  alias Synapsis.Samgita.{Coordination, Devices}
  alias SynapsisSamgita.Coordinator.Settings

  @binding ~w(source_id mapping_id repository_id repository issue_id issue_number base_ref base_sha workflow_id)

  def source(entry), do: get_in(entry, ["event", "payload", "data", "pilot"])

  def same_source?(expected, actual) when is_map(expected) and is_map(actual) do
    Enum.all?(@binding, fn key ->
      left = expected[key]
      right = actual[key]

      not is_nil(left) and
        (left == right or
           (key == "issue_number" and is_integer(left) and to_string(left) == right) or
           (key == "issue_number" and is_integer(right) and to_string(right) == left))
    end)
  end

  def same_source?(_, _), do: false

  def prepare(entry, device, context, conn, api) do
    project = entry["project_id"]
    source = source(entry)
    data = entry["event"]["payload"]["data"]

    with :ok <- active(entry, context),
         true <- Coordination.request?(entry["event"]) and device["source_kind"] == "agent",
         true <- data["host"] == "github.com" and valid_binding?(source),
         true <- valid_id?(data["untrusted_input_ref"]),
         {:ok, current} <- api.get_pilot_source(conn, project, source["source_id"]),
         true <- same_source?(source, current) do
      if is_binary(current["task_id"]) do
        existing(entry, current, conn, api)
      else
        with {:ok, candidates} <- candidates(device, context, project, source),
             {:ok, mapping} <- api.github_mapping(conn, project, source["mapping_id"]),
             true <- valid_mapping?(mapping, project, data, source),
             {:ok, delivery} <-
               api.github_delivery(
                 conn,
                 project,
                 source["mapping_id"],
                 data["untrusted_input_ref"]
               ),
             {:ok, request} <- requirements(delivery, data, source) do
          {:ok, request, candidates}
        else
          false -> {:error, :repository_mapping_mismatch}
          error -> error
        end
      end
    else
      false -> {:error, :invalid_pilot_source}
      error -> error
    end
  end

  def active(entry, %{"project" => %{"state" => "active", "id" => project}}) do
    if entry["project_id"] == project, do: :ok, else: {:error, :project_mismatch}
  end

  def active(_, _), do: {:error, :inactive_pilot_project}

  defp valid_id?(id) when is_binary(id),
    do: match?({:ok, _}, Ecto.UUID.cast(id)) and byte_size(id) == 36

  defp valid_id?(_), do: false

  defp valid_binding?(source) do
    valid_id?(source["source_id"]) and valid_id?(source["mapping_id"]) and
      Enum.all?(~w(repository_id issue_id workflow_id), fn key ->
        is_binary(source[key]) and String.match?(source[key], ~r/^[1-9][0-9]*$/)
      end) and is_binary(source["repository"]) and is_binary(source["base_sha"]) and
      String.match?(source["base_sha"], ~r/\A[0-9a-f]{40}\z/) and
      is_binary(source["base_ref"]) and
      (is_binary(source["issue_number"]) or is_integer(source["issue_number"]))
  end

  defp valid_mapping?(mapping, project, data, source) do
    repo = mapping["repository"] || %{}

    mapping["project_id"] == project and mapping["enabled"] == true and
      mapping["id"] == source["mapping_id"] and repo["state"] == "verified" and
      repo["id"] == data["github_repository_id"] and
      repo["repository_id"] == data["repository_id"] and
      repo["external_id"] == source["repository_id"] and repo["full_name"] == source["repository"]
  end

  defp existing(entry, current, conn, api) do
    id = current["task_id"]

    with {:ok, task} <- api.get_task(conn, entry["project_id"], id),
         true <-
           task["id"] == id and task["project_id"] == entry["project_id"] and
             same_source?(current, task["pilot"]) and is_binary(task["assignee_agent_id"]) do
      {:existing, task}
    else
      _ -> {:error, :existing_pilot_task_requires_reconciliation}
    end
  end

  def candidates(device, context, project, source) do
    workspaces = Application.get_env(:synapsis_samgita, :issue_workspaces, %{})

    with %{"source_id" => id} when is_binary(id) and id != "" <- workspaces[source["repository"]],
         eligible = Settings.candidates(device, project, context),
         [worker] <-
           for(
             local <- Devices.list(),
             local["source_kind"] == "local_agent",
             local["implementation"] == "sigma",
             local["enabled"] == true and local["forgotten"] == false,
             local["base_url"] == device["base_url"],
             local["source_id"] == id,
             local["agent_id"] != device["agent_id"] and local["agent_id"] in eligible,
             do: local["agent_id"]
           ) do
      {:ok, [worker]}
    else
      _ -> {:error, :no_registered_sigma_worker}
    end
  end

  defp requirements(delivery, data, source) do
    with %{
           "id" => receipt,
           "action" => "labeled",
           "event_name" => "issues",
           "repository_external_id" => repo,
           "input_trust" => "untrusted",
           "payload" => %{
             "facts" => facts,
             "untrusted_input" => %{
               "title" => title,
               "body" => body,
               "truncated" => %{"title" => false, "body" => false}
             }
           }
         } <- delivery,
         true <- receipt == data["untrusted_input_ref"] and repo == source["repository_id"],
         true <- facts == data["facts"] and facts["kind"] == "issue" and facts["state"] == "open",
         true <-
           facts["external_id"] == source["issue_id"] and
             facts["number"] == to_string(source["issue_number"]),
         true <- text?(title, 1_000) and text?(body, 16_000) do
      {:ok, %{"title" => title, "body" => body}}
    else
      _ -> {:error, :missing_or_unverified_issue_requirements}
    end
  end

  defp text?(text, max),
    do:
      is_binary(text) and byte_size(text) <= max and
        String.valid?(text) and String.trim(text) != "" and not String.contains?(text, <<0>>)

  # Require an exact, non-empty quote from the Issue. Out-of-scope requests
  # and ambiguous criteria go back to the operator with no command issued.
  def validate(%{"tasks" => [%{"acceptance" => criterion} = task]} = plan, request, candidates) do
    with :ok <- SynapsisSamgita.Coordinator.Worker.validate_plan(plan, candidates),
         true <- text?(criterion, 4_000) and String.contains?(request["body"], criterion) do
      selected =
        task
        |> Map.take(~w(title description assignee_agent_id required_capabilities))
        |> Map.update!(
          "description",
          &(&1 <> "\n\nAcceptance criterion from the Issue:\n" <> criterion)
        )

      {:ok, %{"title" => plan["title"], "tasks" => [selected]}}
    else
      _ -> {:error, :invalid_issue_plan}
    end
  end

  def validate(_, _, _), do: {:error, :invalid_issue_plan}
end
