defmodule SynapsisSamgita.Coordinator do
  @moduledoc """
  Coordinates manual project requests and eligible GitHub Issues for a responsible manager.
  Only queued requests may decompose. Durable commands are reconciled after
  interruption; unknown effects never authorize another task tree or execution.
  """
  use GenServer
  require Logger
  alias Synapsis.Samgita.{Coordination, Inbox}
  alias SynapsisSamgita.{Events, Inbound}
  alias SynapsisSamgita.Coordinator.{Notifications, Progress, Worker}

  @types Coordination.event_types()

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def event_types, do: @types

  def enqueue(device_id, %{"type" => type} = event)
      when is_binary(device_id) and type in @types do
    with true <- Coordination.tracked?(event),
         {:ok, _tag, entry} <- Coordination.enqueue(device_id, event) do
      GenServer.cast(__MODULE__, {:queued, entry})
      :ok
    else
      false -> :ok
      error -> error
    end
  end

  def enqueue(_, _), do: :ok

  def refresh(device_id, id) do
    with :ok <- Progress.refresh(device_id, id) do
      Events.broadcast_inbox_changed(id)
      :ok
    end
  end

  def list(device_id \\ nil) do
    case Coordination.list(device_id) do
      entries when is_list(entries) ->
        Enum.filter(entries, &Coordination.request?(&1["event"]))
        |> Notifications.with_receipts()
        |> Enum.map(fn entry ->
          entry |> Coordination.public() |> Map.put("counts", Progress.counts(entry))
        end)
        |> Enum.sort_by(& &1["updated_at"], :desc)

      error ->
        error
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    Events.subscribe_devices()
    {:ok, %{tasks: %{}, opts: opts, waiting: %{}, timer: nil}, {:continue, :restore}}
  end

  @impl true
  def handle_continue(:restore, state) do
    case Inbox.restore_coordination_reservations() do
      :ok -> :ok
      {:error, _} -> Process.send_after(self(), :restore_reservations, 5_000)
    end

    {:noreply, Enum.reduce(entries(nil), state, &launch/2)}
  end

  @impl true
  def handle_cast({:received, device_id, event}, state) do
    case Coordination.get_for_event(device_id, event) do
      {:ok, entry} ->
        {:noreply, launch(entry, state)}

      _ ->
        Process.send_after(self(), :restore_reservations, 5_000)
        {:noreply, state}
    end
  end

  def handle_cast({:queued, entry}, state), do: {:noreply, launch(entry, state)}
  def handle_cast({:notify, id}, state), do: {:noreply, notify(state, id, 0)}

  @impl true
  def handle_info(:restore_reservations, state), do: handle_continue(:restore, state)

  def handle_info(:wake_issues, state) do
    queued = state.waiting |> Map.values() |> Enum.sort_by(& &1["updated_at"])
    {:noreply, Enum.reduce(queued, %{state | waiting: %{}, timer: nil}, &launch/2)}
  end

  def handle_info({:samgita_device_status, %{state: :connected, device_id: id}}, state),
    do: {:noreply, Enum.reduce(entries(id), state, &launch/2)}

  def handle_info({:retry, id, attempt}, state), do: {:noreply, notify(state, id, attempt)}

  def handle_info({:retry_read, id, attempt}, state) do
    case Coordination.get(id) do
      {:ok, %{"phase" => "recovering", "event" => %{"type" => type}} = entry}
      when type != "manual.triggered" ->
        {:noreply, launch(entry, state, attempt)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({ref, result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, completed(state, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    if active = state.tasks[ref],
      do: Logger.warning("samgita_coordination_interrupted", event_id: active.entry["event_id"])

    {:noreply, completed(state, ref, :retry)}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp completed(state, ref, result) do
    {active, tasks} = Map.pop(state.tasks, ref)
    state = %{state | tasks: tasks}
    if active, do: Events.broadcast_inbox_changed(active.entry["event_id"])

    case active do
      %{notify: attempt, entry: %{"id" => id}} ->
        # A newer snapshot can supersede an in-flight notice.
        if result == :retry do
          if attempt < 3,
            do: Process.send_after(self(), {:retry, id, attempt + 1}, 2_000 * (attempt + 1))

          state
        else
          notify(state, id, 0, false)
        end

      %{entry: %{"event" => %{"type" => "github.issues"}} = entry} ->
        case result do
          {:ok, %{"phase" => phase} = updated} when phase in ~w(pilot_waiting reporting) ->
            wait_for_slot(updated, state)

          {:ok, updated} ->
            Notifications.schedule(updated)
            state

          _ ->
            # A supervised failure may have interrupted a request after its
            # command was journaled. Read the current phase before continuing.
            case Coordination.get(entry["id"]) do
              {:ok, current} -> wait_for_slot(current, state)
              _ -> state
            end
        end

      %{attempt: attempt} ->
        case result do
          {:ok, %{"phase" => "recovering", "id" => id}} when attempt < 3 ->
            Process.send_after(self(), {:retry_read, id, attempt + 1}, 500 * (attempt + 1))

          {:ok, entry} ->
            Notifications.schedule(entry)

          _ ->
            :ok
        end

        state

      nil ->
        state
    end
  end

  defp notify(state, id, attempt, resume_queue \\ true) do
    with false <- active?(state, id),
         {:ok, %{"notification" => %{"status" => status}} = entry} <- Coordination.get(id),
         true <- status == "pending" or (resume_queue and status == "deferred"),
         %{state: :connected} <- Inbound.status(entry["device_id"]) do
      task =
        Task.Supervisor.async_nolink(SynapsisSamgita.TaskSupervisor, fn ->
          Notifications.deliver(entry)
        end)

      %{
        state
        | tasks: Map.put(state.tasks, task.ref, %{entry: entry, pid: task.pid, notify: attempt})
      }
    else
      _ -> state
    end
  end

  defp active?(state, id),
    do: Enum.any?(state.tasks, fn {_, value} -> value.entry["id"] == id end)

  # Serialize local intake by project. The authority checks actual Task
  # capacity on source read and creation, including work from other managers.
  # Observations and notifications never need that slot.
  defp launch(entry, state, attempt \\ 0)

  defp launch(%{"event" => %{"type" => "github.issues"}} = entry, state, attempt) do
    id = entry["id"]

    cond do
      active?(state, id) ->
        state

      entry["phase"] not in ~w(queued pilot_waiting planning planned dispatching reporting) ->
        Notifications.schedule(entry)
        state

      (entry["retry_at"] || 0) > System.system_time(:millisecond) ->
        wait_for_slot(entry, state)

      Enum.any?(state.tasks, fn {_, task} ->
        task.entry["project_id"] == entry["project_id"] and
          task.entry["event"]["type"] == "github.issues" and !Map.has_key?(task, :notify)
      end) ->
        wait_for_slot(entry, state)

      true ->
        start_worker(entry, %{state | waiting: Map.delete(state.waiting, id)}, attempt)
    end
  end

  defp launch(entry, state, attempt), do: start_worker(entry, state, attempt)

  defp wait_for_slot(entry, state) do
    timer = state.timer || Process.send_after(self(), :wake_issues, 1_000)
    %{state | waiting: Map.put(state.waiting, entry["id"], entry), timer: timer}
  end

  defp start_worker(entry, state, attempt) do
    Notifications.schedule(entry)
    phase = entry["phase"]

    if !active?(state, entry["id"]) and
         phase in ~w(queued pilot_waiting planning planned dispatching recovering reporting) and
         match?(%{state: :connected}, Inbound.status(entry["device_id"])) do
      owner = self()

      task =
        Task.Supervisor.async_nolink(SynapsisSamgita.TaskSupervisor, fn ->
          Worker.run(entry, Keyword.put(state.opts, :owner, owner))
        end)

      active = %{entry: entry, pid: task.pid, attempt: attempt}
      %{state | tasks: Map.put(state.tasks, task.ref, active)}
    else
      state
    end
  end

  defp entries(device_id) do
    case Coordination.list(device_id) do
      entries when is_list(entries) ->
        entries

      {:error, reason} ->
        Logger.warning("samgita_coordination_unavailable", reason: inspect(reason))
        []
    end
  end

  @impl true
  def terminate(_reason, state) do
    for {ref, active} <- state.tasks do
      Task.Supervisor.terminate_child(SynapsisSamgita.TaskSupervisor, active.pid)
      Process.demonitor(ref, [:flush])
    end

    :ok
  end
end
