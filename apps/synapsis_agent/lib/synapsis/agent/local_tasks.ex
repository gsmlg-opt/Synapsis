defmodule Synapsis.Agent.LocalTasks do
  @moduledoc """
  Direct development tasks in a new thread on an already running local agent.

  A supervised observer outlives the initiating tool call and owns one receipt.
  A replacement can resume the saved turn but never submit work. Only an exact
  event or client record confirms an outcome. The original session serializes
  announcements with its normal turns.
  """

  require Logger

  alias Synapsis.{AutomationDelivery, LocalAgentConfigs, Sessions}
  alias Synapsis.Session.LocalTaskStore, as: Store
  alias SynapsisLocalAgents, as: Local
  alias SynapsisLocalAgents.Event

  @registry Synapsis.Agent.RunRegistry
  @active ~w(starting running recovery_required)
  @terminal ~w(completed interrupted failed)
  @start_wait_ms 2_000
  @recovery_wait_ms 45_000
  @observation_ms :timer.hours(1)
  @summary_bytes 4_096

  def agents do
    agents =
      LocalAgentConfigs.list()
      |> Stream.filter(&match?({:ok, _}, Local.pin(&1.id)))
      |> Enum.take(51)

    {:ok,
     %{
       "agents" =>
         for(
           a <- Enum.take(agents, 50),
           do: %{"agent_id" => a.id, "name" => a.name, "kind" => a.kind}
         ),
       "truncated" => length(agents) > 50
     }}
  end

  def start(session, agent_id, prompt, invocation) do
    id = task_id(session, invocation)

    case existing_task(session, id, agent_id) do
      {:error, :not_found} -> submit(session, id, agent_id, prompt)
      result -> result
    end
  end

  def status(session, id) do
    with {:ok, task} <- Store.fetch(session, id), do: {:ok, detail(session, task)}
  end

  def recent(session) do
    with {:ok, tasks, more} <- Store.recent(session, 10) do
      entries =
        Enum.map(tasks, fn task ->
          observed(session, task) |> public() |> Map.delete("summary")
        end)

      {:ok, %{"tasks" => entries, "truncated" => more}}
    end
  end

  @doc "Read a page of conversation tasks and their delivery receipts without contacting a client."
  def history(session, before \\ nil) do
    with {:ok, entries, next, _} <- history_page(session, before, nil), do: {:ok, entries, next}
  end

  # Keep a single receipt snapshot for a scan, even across many history pages.
  # Reconciliation reads a fresh receipt before attempting any write.
  defp history_page(session, before, reader) do
    with {:ok, tasks, next} <- Store.page(session, 10, before),
         {:ok, reader} <- delivery_reader(session, tasks, reader) do
      entries = Enum.map(tasks, &history_entry(session, &1, reader))
      {:ok, entries, next, reader}
    end
  end

  defp delivery_reader(session, tasks, reader) do
    if is_nil(reader) and Enum.any?(tasks, &(&1["status"] not in @active)),
      do: AutomationDelivery.announcement_reader(session),
      else: {:ok, reader}
  end

  defp history_entry(session, %{"status" => state} = task, _) when state in @active,
    do: observed(session, task, true) |> public()

  defp history_entry(_, task, read) do
    case read.(Store.announcement_id(task)) do
      {:ok, receipt} -> Map.put(public(task), "delivery", receipt)
      :not_found -> Map.put(public(task), "delivery", %{"status" => "missing"})
    end
  end

  @doc "Check one conversation when reopened or refreshed, including receipts predating the index."
  def recover_session(session, agent_id \\ nil) do
    recover_page(session, agent_id, nil, nil)
  end

  defp recover_page(session, agent_id, cursor, reader) do
    with {:ok, entries, next, reader} <- history_page(session, cursor, reader) do
      ids =
        for task <- entries,
            is_nil(agent_id) or task["agent_id"] == agent_id,
            recoverable?(task),
            do: task["task_id"]

      if ids != [] do
        Synapsis.Tool.TaskSupervisor
        |> Task.Supervisor.async_stream_nolink(
          ids,
          &recover(session, &1),
          max_concurrency: 3,
          timeout: @recovery_wait_ms + 5_000,
          on_timeout: :kill_task
        )
        |> Enum.each(fn
          {:exit, _} -> Logger.warning("local_task_recovery_stopped", session_id: session)
          _ -> :ok
        end)
      end

      if next, do: recover_page(session, agent_id, next, reader), else: :ok
    end
  end

  defp recoverable?(%{"status" => "unknown_outcome", "thread_id" => th, "turn_id" => tu}),
    do: is_binary(th) and th != "" and is_binary(tu) and tu != ""

  defp recoverable?(%{"status" => status, "delivery" => %{"status" => delivery}}),
    do: status in @terminal and delivery in ["missing", "deferred"]

  defp recoverable?(_), do: false

  @doc "Reconcile one saved task. Only a new invocation of start/4 can dispatch work."
  def recover(session, id) do
    # A reservation may be visible just before its original observer starts.
    # A recovery check must never take that observer's registry slot.
    with {:ok, task} <- Store.fetch(session, id) do
      if task["status"] == "starting" or owner(session, id) != [] do
        {:ok, detail(session, task)}
      else
        # Enroll older turns before probing so an agent reconnecting during
        # the check can already find the receipt in the pending index.
        if Store.track_pending(session, task) == {:error, :unknown_outcome} do
          Logger.warning("local_task_tracking_unconfirmed", session_id: session, task_id: id)
        end

        case check(session, id) do
          {:error, :checking} -> status(session, id)
          result -> result
        end
      end
    end
  end

  @doc "Check an indexed task without disturbing its live observer."
  def recover_pending(session, id) do
    case owner(session, id) do
      [] ->
        check(session, id)

      [{_, %{target: {_, adapter}}}] ->
        # A replacement may become ready before the old observer handles DOWN.
        if Process.alive?(adapter), do: :ok, else: {:error, :checking}

      [{_, :checking}] ->
        {:error, :checking}
    end
  end

  defp check(session, id) do
    with {:ok, pid, reply_to} <-
           start_observer(fn reply_to -> recover_owned(session, id, reply_to) end) do
      await_receipt(session, id, pid, reply_to, @recovery_wait_ms)
    end
  end

  defp recover_owned(session, id, reply_to) do
    key = {__MODULE__, session, id}

    case Registry.register(@registry, key, :checking) do
      {:ok, _} ->
        # A page or another check may predate a just-committed result.
        result = with {:ok, task} <- Store.fetch(session, id), do: reconcile(session, task)

        case result do
          {:observe, task, target, monitor, output} ->
            Registry.update_value(@registry, key, fn _ -> %{target: target, progress: nil} end)
            changed(session)
            watch(session, task, monitor, output, reply_to)

          result ->
            Registry.unregister(@registry, key)
            send(reply_to, {reply_to, result})
        end

      {:error, {:already_registered, _}} ->
        send(reply_to, {reply_to, {:error, :checking}})
    end
  end

  defp reconcile(session, %{"status" => state} = task) when state in @terminal do
    case AutomationDelivery.announcement(session, Store.announcement_id(task)) do
      :not_found -> announce(session, task)
      {:ok, %{"status" => "deferred"}} -> Sessions.ensure_running(session)
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
    |> case do
      :ok -> status(session, task["task_id"])
      {:error, _} = error -> error
    end
  end

  defp reconcile(session, %{"thread_id" => thread, "turn_id" => turn, "kind" => kind} = task)
       when is_binary(thread) and thread != "" and is_binary(turn) and turn != "" do
    agent = task["agent_id"]

    with {:ok, {_, adapter} = target, identity} <- Local.task_target(agent),
         true <- identity.kind == kind and task["backend"] in [nil, identity.backend],
         monitor = Process.monitor(adapter),
         :ok <- Local.subscribe(agent),
         {:ok, %{status: state, text: text}} <- Local.recover_turn(target, thread, turn) do
      output = if is_binary(text) and text != "", do: bounded(text)

      case state do
        "running" ->
          with {:ok, active} <-
                 save(session, task, %{"status" => "running", "backend" => identity.backend}) do
            {:observe, active, target, monitor, output}
          end

        terminal when terminal in @terminal ->
          finish(session, task, terminal, nil, output)
      end
    else
      false -> {:error, :target_changed}
      {:error, reason} = error when reason in [:not_running, :busy] -> error
      _ -> {:error, :unconfirmed}
    end
  end

  defp reconcile(_session, _task), do: {:error, :unconfirmed}

  def interrupt(session, id) do
    with {:ok, task} <- status(session, id) do
      case task do
        %{"status" => state, "thread_id" => thread, "turn_id" => turn}
        when state in ["running", "recovery_required"] ->
          with [{pid, %{target: target}}] <- owner(session, id),
               :ok <- Local.interrupt_turn(target, thread, turn) do
            send(pid, :interrupt_requested)
            {:ok, Map.put(task, "interrupt_requested", true)}
          else
            _ -> {:error, :unknown_outcome}
          end

        _ ->
          {:ok, Map.put(task, "interrupt_requested", false)}
      end
    end
  end

  defp existing_task(session, id, agent_id) do
    case Store.fetch(session, id) do
      {:ok, %{"agent_id" => ^agent_id} = task} -> {:ok, detail(session, task)}
      {:ok, _} -> {:error, :conflict}
      error -> error
    end
  end

  defp submit(session, id, agent_id, prompt) do
    with %{} <- LocalAgentConfigs.get(agent_id),
         {:ok, target, identity} <- Local.task_target(agent_id) do
      task = %{
        "task_id" => id,
        "agent_id" => agent_id,
        "agent_name" => identity.name,
        "kind" => identity.kind,
        "backend" => identity.backend,
        "status" => "starting",
        "created_at" => DateTime.utc_now() |> DateTime.to_iso8601()
      }

      case Store.reserve(session, task) do
        :ok -> launch(session, task, target, prompt)
        {:error, :conflict} -> existing_task(session, id, agent_id)
        error -> error
      end
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp launch(session, task, target, prompt) do
    case start_observer(fn reply_to -> run(session, task, target, prompt, reply_to) end) do
      {:ok, pid, reply_to} ->
        await_receipt(session, task["task_id"], pid, reply_to, @start_wait_ms)

      {:error, _} ->
        finish(session, task, "failed", "observer_unavailable")
    end
  end

  defp start_observer(fun) do
    # A late reply must not land in the caller's mailbox after it got a receipt.
    reply_to = Process.alias()

    case Task.Supervisor.start_child(Synapsis.Tool.TaskSupervisor, fn -> fun.(reply_to) end) do
      {:ok, pid} ->
        {:ok, pid, reply_to}

      {:error, _} = error ->
        Process.unalias(reply_to)
        error
    end
  end

  defp await_receipt(session, id, pid, reply_to, timeout) do
    monitor = Process.monitor(pid)

    result =
      receive do
        {^reply_to, result} -> result
        {:DOWN, ^monitor, :process, ^pid, _} -> :check_receipt
      after
        timeout -> :check_receipt
      end

    Process.unalias(reply_to)
    Process.demonitor(monitor, [:flush])
    if result == :check_receipt, do: status(session, id), else: result
  end

  defp run(session, task, {agent_id, adapter} = target, prompt, reply_to) do
    {:ok, _} =
      Registry.register(@registry, {__MODULE__, session, task["task_id"]}, %{
        target: target,
        progress: nil
      })

    changed(session)
    monitor = Process.monitor(adapter)
    :ok = Local.subscribe(agent_id)

    with {:ok, %{id: thread}} when is_binary(thread) and thread != "" <-
           Local.start_thread(target),
         {:ok, prepared} <- save(session, task, %{"thread_id" => thread}) do
      case Local.start_turn(target, thread, prompt) do
        {:ok, %{turn_id: turn}} when is_binary(turn) and turn != "" ->
          case save(session, prepared, %{"status" => "running", "turn_id" => turn}) do
            {:ok, active} ->
              watch(session, active, monitor, nil, reply_to)

            {:error, _} ->
              send(reply_to, {reply_to, {:error, :unknown_outcome}})
          end

        _ ->
          send(
            reply_to,
            {reply_to, finish(session, prepared, "unknown_outcome", "turn_unconfirmed")}
          )
      end
    else
      _ -> send(reply_to, {reply_to, finish(session, task, "failed", "thread_unavailable")})
    end
  end

  defp watch(session, task, monitor, output, reply_to) do
    send(reply_to, {reply_to, {:ok, public(task)}})
    Process.send_after(self(), :observation_expired, @observation_ms)
    observe(session, task, monitor, output)
  end

  defp observe(session, task, monitor, output) do
    %{"agent_id" => agent, "thread_id" => thread, "turn_id" => turn} = task

    receive do
      {:local_agent_event, %Event{agent_id: ^agent, thread_id: ^thread, turn_id: ^turn} = event} ->
        case event do
          %Event{type: :item_started, data: %{item: %{type: type}}} ->
            progress(session, task, if(type == "agentMessage", do: :writing, else: :working))
            observe(session, task, monitor, output)

          %Event{type: :item_completed, data: %{item: %{type: "agentMessage", text: text} = item}}
          when is_binary(text) and text != "" and
                 (not is_map_key(item, :phase) or item.phase in [nil, "final_answer"]) ->
            observe(session, task, monitor, bounded(text))

          %Event{type: :turn_completed, data: %{status: status}} when status in @terminal ->
            finish(session, task, status, nil, output)

          %Event{type: :turn_recovery_required} ->
            with {:ok, pending} <- save(session, task, %{"status" => "recovery_required"}) do
              observe(session, pending, monitor, nil)
            end

          _ ->
            observe(session, task, monitor, output)
        end

      {:DOWN, ^monitor, :process, _, _} ->
        finish(session, task, "unknown_outcome", "adapter_stopped")

      :observation_expired ->
        finish(session, task, "unknown_outcome", "observation_timeout")

      :interrupt_requested ->
        progress(session, task, :cancelling)
        observe(session, task, monitor, output)

      {:local_agent_event, _} ->
        observe(session, task, monitor, output)
    end
  end

  # Keep transient activity out of the durable receipt. Do not expose streamed
  # text, tool arguments or commentary to the parent conversation.
  defp progress(session, task, stage) do
    key = {__MODULE__, session, task["task_id"]}

    {next, previous} =
      Registry.update_value(@registry, key, fn
        %{progress: :cancelling} = state -> state
        state -> %{state | progress: stage}
      end)

    if next != previous, do: changed(session)
  end

  defp finish(session, task, status, reason, output \\ nil) do
    result = %{"status" => status}
    result = if reason, do: Map.put(result, "reason", reason), else: result
    result = if output && status == "completed", do: Map.merge(result, output), else: result

    with {:ok, final} <- save(session, task, result) do
      announce(session, final)
      {:ok, public(final)}
    end
  end

  defp announce(session, task) do
    heading = "#{task["agent_name"]} · local task #{task["task_id"]} · #{task["status"]}"
    summary = if task["truncated"], do: task["summary"] <> "…", else: task["summary"]
    text = Enum.join(Enum.reject([heading, summary || task["reason"]], &is_nil/1), "\n\n")

    case Sessions.append_automation_result(session, text,
           run_id: Store.announcement_id(task),
           timeout: 5_000
         ) do
      {:ok, _} ->
        changed(session)

      {:error, _} ->
        Logger.warning("local_task_announcement_unconfirmed",
          session_id: session,
          task_id: task["task_id"]
        )
    end
  end

  defp save(session, task, attrs) do
    next = task |> Map.delete("reason") |> Map.merge(attrs)
    next = if task["status"] == "unknown_outcome", do: Map.put(next, "resolved", true), else: next

    case Store.update(session, task, next) do
      :ok ->
        changed(session)
        {:ok, next}

      {:error, :unknown_outcome} = error ->
        Logger.warning("local_task_receipt_unconfirmed",
          session_id: session,
          task_id: task["task_id"]
        )

        error

      {:error, :conflict} = error ->
        error
    end
  end

  defp detail(session, %{"status" => status} = task) when status in @active,
    do: observed(session, task) |> public()

  defp detail(session, task) do
    delivery =
      case AutomationDelivery.announcement(session, Store.announcement_id(task)) do
        {:ok, receipt} -> receipt
        _ -> %{"status" => "unknown_outcome"}
      end

    Map.put(public(task), "delivery", delivery)
  end

  defp public(task), do: Map.drop(task, ["backend", "resolved"])

  defp changed(session),
    do:
      Phoenix.PubSub.broadcast(
        Synapsis.PubSub,
        "session:#{session}",
        {:local_task_changed, session}
      )

  defp observed(session, task, progress? \\ false)

  defp observed(session, %{"status" => status} = task, progress?) when status in @active do
    case owner(session, task["task_id"]) do
      [{_, %{progress: stage}}] ->
        if progress? and stage != nil, do: Map.put(task, "progress", stage), else: task

      _ ->
        Map.merge(task, %{"status" => "unknown_outcome", "reason" => "observer_lost"})
    end
  end

  defp observed(_session, task, _progress?), do: task

  defp owner(session, id), do: Registry.lookup(@registry, {__MODULE__, session, id})

  defp bounded(text) when byte_size(text) <= @summary_bytes,
    do: %{"summary" => text, "truncated" => false}

  defp bounded(text) do
    prefix = binary_part(text, 0, @summary_bytes)

    valid =
      case :unicode.characters_to_binary(prefix) do
        value when is_binary(value) -> value
        {_, value, _} -> value
      end

    %{"summary" => valid, "truncated" => true}
  end

  defp task_id(session, invocation) do
    <<prefix::48, _::4, middle::12, _::2, rest::62, _::binary>> =
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary({__MODULE__, session, invocation}, [:deterministic])
      )

    Ecto.UUID.load!(<<prefix::48, 8::4, middle::12, 2::2, rest::62>>)
  end
end
