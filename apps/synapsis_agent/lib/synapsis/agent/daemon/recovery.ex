defmodule Synapsis.Agent.Daemon.Recovery do
  @moduledoc false

  alias Synapsis.Agent.Automation.Execution, as: AutomationExecution
  alias Synapsis.Agent.Daemon.Execution

  def run(deps, capacity, task_supervisor, event_timeout, observed \\ fn _runs -> :ok end) do
    {running, running_errors} = load_status(deps.runs, "running")
    {waiting, waiting_errors} = load_status(deps.runs, "waiting_approval")
    {queued, queued_errors} = load_status(deps.runs, "queued")
    scan_errors = running_errors ++ waiting_errors ++ queued_errors
    observed.(running ++ waiting ++ queued)

    {interrupt_errors, event_errors, _interrupted} =
      interrupt(deps, task_supervisor, event_timeout, running ++ waiting)

    errors = scan_errors ++ interrupt_errors

    if errors == [] do
      warnings = resume_notifications(deps, task_supervisor)
      {selected, backlog} = select(queued, MapSet.new(), capacity)
      {:ok, selected, backlog, event_errors ++ warnings}
    else
      {:retry, errors}
    end
  end

  defp resume_notifications(%{runs: Synapsis.Agent.Runs, sessions: sessions}, supervisor) do
    case Task.Supervisor.start_child(supervisor, fn ->
           AutomationExecution.recover_notifications(sessions)
         end) do
      {:ok, _pid} -> []
      {:error, reason} -> [{:automation_notification_recovery_unavailable, reason}]
    end
  end

  defp resume_notifications(_deps, _supervisor), do: []

  def refill(deps, excluded_ids, limit, observed \\ fn _runs -> :ok end) do
    case deps.runs.list_by_status_result("queued", limit: :all) do
      {:ok, queued} ->
        observed.(queued)
        {selected, backlog} = select(queued, excluded_ids, limit)
        {:ok, selected, backlog}

      {:error, reason} ->
        {:retry, [{"queued", reason}]}
    end
  end

  defp interrupt(deps, task_supervisor, event_timeout, runs) do
    Enum.reduce(runs, {[], [], []}, fn run, {errors, event_errors, interrupted} ->
      attrs =
        if AutomationExecution.webhook?(run) do
          recovered = AutomationExecution.interrupted_webhook(run)

          %{
            error: "daemon_restarted",
            metadata: Map.put(recovered.metadata, "interruption_reason", "daemon_restarted")
          }
        else
          "daemon_restarted"
        end

      case deps.runs.mark_interrupted(run, attrs) do
        {:ok, terminal} ->
          warnings =
            Execution.emit_run_event(
              task_supervisor,
              event_timeout,
              deps,
              :interrupted,
              terminal,
              %{reason: "daemon_restarted"}
            )

          {errors, event_errors ++ warnings, [terminal | interrupted]}

        {:error, reason} ->
          {[{run.id, reason} | errors], event_errors, interrupted}
      end
    end)
  end

  defp select(queued, excluded_ids, limit) do
    available =
      queued
      |> Enum.reject(&MapSet.member?(excluded_ids, &1.id))
      |> Enum.sort_by(& &1.inserted_at, {:asc, DateTime})

    {selected, backlog} = Enum.split(available, limit)
    {selected, length(backlog)}
  end

  defp load_status(runs, status) do
    case runs.list_by_status_result(status, limit: :all) do
      {:ok, found} -> {found, []}
      {:error, reason} -> {[], [{status, reason}]}
    end
  end
end
