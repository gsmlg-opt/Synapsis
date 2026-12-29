defmodule SynapsisSamgita.Execution.Pilot do
  @moduledoc """
  Worker-side pilot checks and publication. A terminal Sigma event is only
  permission to start independent verification. GitHub and Samgita are always
  read back after a write, even when a transport acknowledgement was lost.
  """
  alias SynapsisSamgita.Execution.Pilot.{GitHub, Workspace}
  alias SynapsisSamgita.Execution.Runtime

  @fields ~w(source_id mapping_id repository_id repository issue_id issue_number base_ref base_sha workflow_id)

  def select(entry, task, device, conn, api, opts) do
    cond do
      is_nil(task["pilot"]) and is_nil(entry["pilot_source_id"]) ->
        {:ok, nil}

      valid?(entry, task, device) ->
        source = Map.take(task["pilot"], @fields)
        cfg = config(source, opts)
        branch = "agent/" <> entry["task_id"]

        previous =
          Enum.find_value(Map.get(entry, "prior_attempts", []), fn prior ->
            get_in(prior, ["report", "result", "pilot"])
          end)

        with true <- Workspace.valid?(cfg) and cfg["source_id"] == device["source_id"],
             :ok <- current(api, conn, entry, source),
             true <- :global.set_lock({{__MODULE__, cfg["path"]}, self()}, [node()], 0) do
          {:ok,
           %{
             cfg: cfg,
             source: source,
             branch: branch,
             previous: previous,
             github: Keyword.get(opts, :github, GitHub),
             api: api,
             conn: conn,
             parent: (previous && previous["head_sha"]) || source["base_sha"]
           }}
        else
          _ -> {:error, :pilot_unavailable}
        end

      true ->
        {:error, :invalid_pilot_assignment}
    end
  end

  def release(nil), do: :ok
  def release(ctx), do: :global.del_lock({{__MODULE__, ctx.cfg["path"]}, self()}, [node()])

  defp config(source, opts) do
    workspaces =
      Keyword.get_lazy(opts, :workspaces, fn ->
        Application.get_env(:synapsis_samgita, :issue_workspaces, %{})
      end)

    workspaces[source["repository"]]
  end

  defp valid?(entry, task, device) do
    source = task["pilot"]

    is_map(source) and device["implementation"] == "sigma" and
      device["source_kind"] == "local_agent" and
      is_binary(device["source_id"]) and device["source_id"] != "" and
      task["project_id"] == entry["project_id"] and task["id"] == entry["task_id"] and
      task["state"] == "open" and task["execution_hold"] == false and
      task["version"] == entry["assignment_version"] and
      entry["pilot_source_id"] == source["source_id"] and
      Enum.all?(
        [entry["task_id"], source["source_id"], source["mapping_id"]],
        fn id -> is_binary(id) and byte_size(id) == 36 and Ecto.UUID.cast(id) == {:ok, id} end
      ) and
      Enum.all?(~w(repository_id workflow_id issue_id), &positive?(source[&1])) and
      positive?(source["issue_number"]) and
      is_binary(source["repository"]) and
      Regex.match?(~r/\A[\w-]+\/[\w-][\w.-]*\z/, source["repository"]) and
      is_binary(source["base_ref"]) and
      Regex.match?(~r/\A[\w-]+(?:[.\/][\w-]+)*\z/, source["base_ref"]) and
      not String.starts_with?(source["base_ref"], "agent/") and
      is_binary(source["base_sha"]) and Regex.match?(~r/\A[0-9a-f]{40}\z/, source["base_sha"])
  end

  defp positive?(id) when is_integer(id), do: id > 0
  defp positive?(id), do: is_binary(id) and Regex.match?(~r/\A[1-9][0-9]*\z/, id)

  defp current(api, conn, entry, source) do
    with {:ok, %{"task_id" => id} = latest} <-
           api.get_pilot_source(conn, entry["project_id"], source["source_id"]),
         true <- id == entry["task_id"] and Map.take(latest, @fields) == source do
      :ok
    else
      _ -> {:error, :source_revoked}
    end
  end

  defp authorized(ctx, entry) do
    with {:ok, %{"state" => "in_progress", "execution_hold" => false} = task} <-
           ctx.api.get_task(ctx.conn, entry["project_id"], entry["task_id"]),
         true <-
           task["assignee_agent_id"] == entry["agent_id"] and task["id"] == entry["task_id"] and
             task["project_id"] == entry["project_id"] and is_map(task["pilot"]) and
             Map.take(task["pilot"], @fields) == ctx.source,
         :ok <- current(ctx.api, ctx.conn, entry, ctx.source),
         {:ok, proof} when is_binary(proof) and proof != "" <-
           ctx.api.proof(ctx.conn, entry["project_id"], entry["attempt_id"]) do
      {:ok, task}
    else
      _ -> {:error, :authority_lost}
    end
  end

  defp repository(ctx, expected_head) do
    base = ctx.source["base_sha"]

    with :ok <- ctx.github.repository(ctx.source),
         {:ok, ^base} <- ctx.github.head(ctx.source, ctx.source["base_ref"]),
         {:ok, ^expected_head} <- ctx.github.head(ctx.source, ctx.branch) do
      :ok
    else
      _ -> {:error, :repository_changed}
    end
  end

  def prepare(nil, entry, task, _save), do: {:ok, entry, task}

  def prepare(ctx, entry, task, save) do
    previous = ctx.previous && ctx.previous["head_sha"]

    with :ok <- repository(ctx, previous),
         :ok <- association(ctx, previous),
         {:ok, _} <- authorized(ctx, entry),
         {:ok, baseline} <- Workspace.prepare(ctx.cfg, ctx.source, ctx.branch, ctx.previous),
         {:ok, _} <- authorized(ctx, entry),
         {:ok, entry} <-
           save.("runtime_preparing", %{
             "pilot" => ctx.source,
             "branch" => ctx.branch,
             "baseline" => baseline
           }) do
      {:ok, entry, Map.put(task, :pilot_checkout, ctx.cfg["path"])}
    else
      {:error, reason} when is_atom(reason) -> {:error, {:pilot, reason}}
      _ -> {:error, {:pilot, :preparation_failed}}
    end
  end

  def before_turn(nil, _), do: :ok

  def before_turn(ctx, entry) do
    with :ok <- Workspace.checkout(ctx.cfg["path"], ctx.source, ctx.branch, ctx.parent),
         {:ok, _} <- authorized(ctx, entry) do
      :ok
    else
      _ -> {:error, {:pilot, :authority_lost}}
    end
  end

  defp association(ctx, nil) do
    case ctx.github.pulls(ctx.source, ctx.branch) do
      {:ok, []} -> :ok
      _ -> {:error, :branch_occupied}
    end
  end

  defp association(ctx, sha) do
    with {:ok, _} <- pull(ctx, sha, ctx.previous["pr_number"]), do: :ok
  end

  defp pull(ctx, sha, expected_number) do
    source = ctx.source

    with {:ok, [%{"number" => number, "state" => "open", "head" => head, "base" => base}]} <-
           ctx.github.pulls(source, ctx.branch),
         true <- is_integer(number) and number > 0 and expected_number in [nil, number],
         true <-
           is_map(head) and is_map(base) and head["ref"] == ctx.branch and head["sha"] == sha,
         true <- base["ref"] == source["base_ref"] and base["sha"] == source["base_sha"],
         true <-
           Enum.all?([head, base], fn side ->
             is_map(side["repo"]) and to_string(side["repo"]["id"]) == source["repository_id"] and
               side["repo"]["full_name"] == source["repository"]
           end) do
      {:ok, number}
    else
      _ -> {:error, :pull_unconfirmed}
    end
  end

  def publish(ctx, save, renew) do
    path = ctx.cfg["path"]
    previous = ctx.previous && ctx.previous["head_sha"]

    with {:ok, _} <- renew.(),
         {:ok, entry} <- save.("verifying", %{}),
         {:ok, _} <- authorized(ctx, entry),
         {:ok, sha, tests} <-
           Workspace.verify(ctx.cfg, ctx.source, ctx.branch, ctx.parent, entry["baseline"]),
         {:ok, entry} <- renew.(),
         :ok <- repository(ctx, previous),
         :ok <- association(ctx, previous),
         :ok <- Workspace.checkout(path, ctx.source, ctx.branch, sha),
         {:ok, _} <- authorized(ctx, entry),
         {:ok, _} <- save.("push_requested", %{"head_sha" => sha, "tests" => tests}),
         _ <- ctx.github.push(ctx.source, path, ctx.branch, previous, sha),
         :ok <- pushed(ctx, sha),
         {:ok, number} <- ensure_pull(ctx, entry, sha, save),
         {:ok, entry} <- renew.(),
         {:ok, result} <- artifact(ctx, entry, number, sha, tests, save) do
      {:ok, result}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :delivery_unconfirmed}
    end
  end

  defp pushed(ctx, sha) do
    case ctx.github.head(ctx.source, ctx.branch) do
      {:ok, ^sha} -> :ok
      _ -> {:error, :push_unconfirmed}
    end
  end

  defp ensure_pull(%{previous: %{"pr_number" => number}} = ctx, _, sha, _) do
    pull(ctx, sha, number)
  end

  defp ensure_pull(ctx, entry, sha, save) do
    with :ok <- repository(ctx, sha),
         :ok <- association(ctx, nil),
         {:ok, _} <- authorized(ctx, entry),
         {:ok, _} <- save.("pr_requested", %{}) do
      # Even a successful acknowledgement is not evidence of uniqueness.
      number =
        case ctx.github.open(ctx.source, ctx.branch) do
          {:ok, %{"number" => n}} -> n
          _ -> nil
        end

      pull(ctx, sha, number)
    end
  end

  defp artifact(ctx, entry, number, sha, tests, save) do
    url = "https://github.com/#{ctx.source["repository"]}/pull/#{number}"

    evidence = %{
      "pr_number" => number,
      "head_sha" => sha,
      "branch" => ctx.branch,
      "base_sha" => ctx.source["base_sha"],
      "tests" => tests
    }

    attrs = %{
      "attempt_id" => entry["attempt_id"],
      "kind" => "github_pull_request",
      "locator" => url,
      "digest" => sha,
      "metadata" => evidence
    }

    command_id = Ecto.UUID.generate()

    with :ok <- repository(ctx, sha),
         {:ok, ^number} <- pull(ctx, sha, number),
         {:ok, task} <- authorized(ctx, entry),
         attrs = Map.put(attrs, "expected_version", task["version"]),
         {:ok, _} <-
           save.("artifact_requested", %{"artifact" => attrs, "artifact_command_id" => command_id}),
         _ <-
           ctx.api.add_artifact(ctx.conn, entry["project_id"], entry["task_id"], attrs,
             command_id: command_id
           ),
         {:ok, updated} <- authorized(ctx, entry),
         true <- updated["version"] == task["version"] + 1,
         [%{"id" => id}] <-
           Enum.filter(updated["artifact_references"] || [], fn ref ->
             ref["created_by_agent_id"] == entry["agent_id"] and
               Map.take(ref, ~w(attempt_id kind locator digest metadata)) ==
                 Map.delete(attrs, "expected_version")
           end),
         {:ok, ^number} <- pull(ctx, sha, number),
         {:ok, _} <-
           save.("verified", %{"artifact_id" => id, "task_version" => updated["version"]}) do
      result =
        Runtime.result(
          entry["runtime"],
          "completed",
          "Verified regression and suite at #{sha}. PR ##{number} awaits human review."
        )

      {:ok, Map.merge(result, %{"reference" => url, "pilot" => evidence, "artifact_id" => id})}
    else
      _ -> {:error, :artifact_unconfirmed}
    end
  end

  # Operator reconciliation observes only. It cannot dispatch, push or open.
  def observe(
        %{"pilot" => source, "head_sha" => sha, "branch" => branch} = entry,
        github \\ GitHub
      ) do
    ctx = %{github: github, source: source, branch: branch}
    expected = get_in(entry, ["artifact", "metadata", "pr_number"])

    status =
      with :ok <- repository(ctx, sha),
           {:ok, number} <- pull(ctx, sha, expected) do
        %{status: :observed, pr_number: number, head_sha: sha}
      else
        _ -> %{status: :unconfirmed}
      end

    Map.merge(status, %{operation: "pilot_publication", attempt_id: entry["attempt_id"]})
  end
end
