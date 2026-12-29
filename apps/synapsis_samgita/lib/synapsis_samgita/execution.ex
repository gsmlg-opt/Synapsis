defmodule SynapsisSamgita.Execution do
  @moduledoc """
  Routes assigned Tasks to their selected execution identity, journaling before
  dispatch. Restart observes interrupted executions; it never repeats them.
  """
  use GenServer
  require Logger
  alias Synapsis.Samgita.{Devices, Executions, Inbox}
  alias SynapsisSamgita.{API, Events, Inbound}
  alias SynapsisSamgita.Execution.{Pilot, Rebind, Receipts, Worker}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def enqueue(device_id, %{"type" => "task.assigned"} = event) do
    with {:ok, _tag, entry} <- Executions.enqueue(device_id, event) do
      GenServer.cast(__MODULE__, {:queued, entry})
      :ok
    end
  end

  def enqueue(_, _), do: :ok

  def list(device_id) do
    case Executions.list(device_id) do
      list when is_list(list) -> Enum.map(list, &Executions.public/1)
      {:error, _} = error -> error
    end
  end

  def active?(device_id), do: Executions.active?(device_id)

  defdelegate rebindable?(entry, status), to: Rebind, as: :eligible?

  @doc "Explicitly bind an interrupted Attempt to its remembered device's current connection."
  def rebind(device_id, project_id, task_id) do
    with {:ok, entry} <- scoped_entry(device_id, project_id, task_id),
         {:ok, conn} <- Inbound.api_conn(device_id) do
      Rebind.run(entry, conn)
    else
      _ -> {:error, :rebind_unavailable}
    end
  end

  @doc "Read the Task and observe a recorded operation without replaying a remote write."
  def reconcile(device_id, project_id, task_id) do
    with {:ok, entry} <- scoped_entry(device_id, project_id, task_id),
         {:ok, conn} <- Inbound.api_conn(device_id),
         {:ok, task} <- API.get_task(conn, project_id, task_id) do
      {entry, operation} =
        cond do
          entry["rebind"] -> {Rebind.observe(entry, conn), nil}
          entry["phase"] == "recovery_required" -> {entry, Receipts.observe(conn, entry)}
          true -> {entry, nil}
        end

      result = %{execution: Executions.public(entry), task: task, operation: operation}

      case entry do
        %{"phase" => "recovery_required", "pilot" => %{}, "head_sha" => _} ->
          publication = Pilot.observe(entry)

          {:ok,
           Map.merge(result, %{publication: publication, operation: operation || publication})}

        _ ->
          {:ok, result}
      end
    end
  end

  defp scoped_entry(device_id, project_id, task_id)
       when is_binary(device_id) and is_binary(project_id) and is_binary(task_id) do
    case Executions.get(device_id <> "/" <> project_id <> "/" <> task_id) do
      {:ok, %{"device_id" => ^device_id, "project_id" => ^project_id, "task_id" => ^task_id}} =
          result ->
        result

      _ ->
        {:error, :not_found}
    end
  end

  defp scoped_entry(_, _, _), do: {:error, :not_found}

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    Events.subscribe_devices()
    {:ok, %{}, {:continue, :restore}}
  end

  @impl true
  def handle_continue(:restore, state) do
    restore_assignments()

    restored =
      Enum.reduce(entries(nil), state, fn entry, state ->
        if entry["phase"] == "queued" do
          launch(entry, state)
        else
          Executions.revoke(entry["id"], "execution_interrupted")
          state
        end
      end)

    {:noreply, restored}
  end

  @impl true
  def handle_cast({:queued, entry}, state), do: {:noreply, launch(entry, state)}

  @impl true
  def handle_info({:samgita_device_status, %{state: :connected, device_id: id}}, state) do
    restore_assignments()
    next = Enum.reduce(entries(id), state, &launch/2)
    {:noreply, next}
  end

  def handle_info({ref, _result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {active, rest} = Map.pop(state, ref)

    case active do
      %{pending: entry} -> {:noreply, launch(entry, rest)}
      _ -> {:noreply, rest}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    if active = state[ref],
      do: Executions.revoke(active.entry["id"], "execution_process_lost")

    {:noreply, Map.delete(state, ref)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp launch(%{"phase" => "queued"} = entry, state) do
    device_id = entry["device_id"]

    cond do
      existing = Enum.find(state, fn {_ref, active} -> active.entry["id"] == entry["id"] end) ->
        {ref, active} = existing

        if entry["pilot_source_id"] &&
             entry["assignment_version"] > active.entry["assignment_version"],
           do: Map.put(state, ref, Map.put(active, :pending, entry)),
           else: state

      not match?(%{state: :connected}, Inbound.status(device_id)) ->
        state

      true ->
        owner = self()

        task =
          Task.Supervisor.async_nolink(SynapsisSamgita.TaskSupervisor, fn ->
            with {:ok, device} <- Devices.get(device_id),
                 do: Worker.run(entry, device, owner: owner)
          end)

        Map.put(state, task.ref, %{entry: entry, pid: task.pid})
    end
  end

  defp launch(_, state), do: state

  defp restore_assignments do
    case Inbox.restore_assignment_reservations() do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("samgita_assignment_restore_failed", reason: inspect(reason))
    end
  end

  defp entries(device_id) do
    case Executions.recoverable(device_id) do
      list when is_list(list) ->
        list

      {:error, reason} ->
        Logger.warning("samgita_execution_journal_unavailable", reason: inspect(reason))
        []
    end
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state, fn {ref, active} ->
      Executions.revoke(active.entry["id"], "execution_interrupted")
      Task.Supervisor.terminate_child(SynapsisSamgita.TaskSupervisor, active.pid)
      Process.demonitor(ref, [:flush])
    end)

    :ok
  end
end
