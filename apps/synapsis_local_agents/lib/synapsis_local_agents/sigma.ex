defmodule SynapsisLocalAgents.Sigma do
  @moduledoc """
  Local agent adapter for a running Sigma, over its samgita_protocol 1.0 host
  (`/app-server`) with `SamgitaProtocolWebSocket.Client`.

  Sigma is a long-running service that Synapsis does not spawn: starting this
  adapter connects and initializes (`sessions.v1`, `streaming.v1`,
  `cancellation.v1`), stopping it disconnects. The Bearer token is the agent's
  token from `Synapsis.LocalAgentConfigs.rotate_token/1`.

  This process owns the client connection and receives its notifications;
  requests run in the caller against the client pid. New threads are created
  in the configured `repository`.

  The client keeps idle connections alive and reports transport disconnects.
  The adapter reconnects, re-initializes and resumes followed threads and their
  observed active streams. A request that was never sent is retried once.
  If Sigma cannot be reached the adapter stops and the Runner reports a crash.
  """
  @behaviour SynapsisLocalAgents.Adapter
  use GenServer

  require Logger
  alias SamgitaProtocol.Error
  alias SamgitaProtocolWebSocket.Client
  alias Synapsis.{LocalAgentConfigs, LocalAgentThreads}
  alias SynapsisLocalAgents.Event

  @capabilities ["sessions.v1", "streaming.v1", "cancellation.v1"]
  @required ["sessions.v1", "streaming.v1"]
  @connect_timeout 5_000
  @request_timeout 30_000
  @thread_limit 50
  @reconnect_timeout 2 * @connect_timeout + 5_000

  # ── Adapter API ───────────────────────────────────────────────────────────

  @impl SynapsisLocalAgents.Adapter
  def start_link(config, owner), do: GenServer.start_link(__MODULE__, {config, owner})

  @impl SynapsisLocalAgents.Adapter
  def list_threads(pid) do
    # TODO(upstream): gsmlg-opt/Samgita#2 — list through `thread/list` once available.
    with {:ok, %{config: config}} <- conn(pid),
         do: LocalAgentThreads.list(config.id, @thread_limit)
  end

  @impl SynapsisLocalAgents.Adapter
  def start_thread(pid) do
    with {:ok, %{config: config}} <- conn(pid),
         {:ok, %{"thread_id" => thread_id}} <-
           request(pid, "thread/start", %{"metadata" => %{"repository" => config.repository}},
             mutating: true
           ) do
      case LocalAgentThreads.record(config.id, thread_id) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("sigma_thread_not_recorded",
            agent_id: config.id,
            reason: inspect(reason)
          )
      end

      {:ok, %{id: thread_id}}
    end
  end

  @impl SynapsisLocalAgents.Adapter
  def read_thread(pid, thread_id) do
    with {:ok, %{"thread" => thread}} <- request(pid, "thread/read", %{"thread_id" => thread_id}),
         do: {:ok, %{id: thread_id, turns: history(thread)}}
  end

  @impl SynapsisLocalAgents.Adapter
  def resume_thread(pid, thread_id) do
    with {:ok, result} <-
           request(pid, "thread/resume", %{"thread_id" => thread_id}, mutating: true) do
      {:ok, %{id: result["thread_id"] || thread_id}}
    end
  end

  # Replaying from zero also recovers the answer when a previous observer
  # already acknowledged the items. The socket suppresses duplicate notifications,
  # so inspect the correlated page itself. History has no turn boundaries.
  @impl SynapsisLocalAgents.Adapter
  def recover_turn(pid, thread_id, turn_id) do
    deadline = System.monotonic_time(:millisecond) + @request_timeout

    with {:ok, %{client: client, generation: generation}} <- conn(pid),
         {:ok, %{"thread_id" => ^thread_id, "thread" => thread}} when is_map(thread) <-
           recover_request(client, "thread/resume", %{"thread_id" => thread_id}, deadline),
         {:ok, %{"stream_id" => ^turn_id, "events" => events, "cursor" => cursor}} <-
           recover_request(
             client,
             "stream/resume",
             %{"stream_id" => turn_id, "cursor" => 0},
             deadline
           ),
         true <- is_list(events) and cursor === length(events),
         true <-
           Enum.all?(Stream.with_index(events, 1), fn {event, index} ->
             match?(
               %{
                 "stream_id" => ^turn_id,
                 "cursor" => ^index,
                 "params" => %{"thread_id" => ^thread_id, "turn_id" => ^turn_id}
               },
               event
             )
           end),
         {:ok, result} <- replay_result(events, cursor, thread["active_stream"], turn_id),
         {:ok, %{generation: ^generation}} <- conn(pid) do
      active = if result.status == "running", do: turn_id
      GenServer.cast(pid, {:follow, generation, thread_id, active})
      {:ok, result}
    else
      _ -> {:error, :unconfirmed}
    end
  end

  # The replay is read after the thread. It must cover at least the cursor
  # that was already visible, even if the turn finished between these calls.
  defp replay_result(_, cursor, %{"stream_id" => turn, "cursor" => seen}, turn)
       when not is_integer(seen) or seen < 0 or seen > cursor,
       do: {:error, :unconfirmed}

  defp replay_result(events, _, active, turn) do
    terminal = Enum.filter(events, &(&1["method"] == "turn/completed"))

    case {terminal, active} do
      {[%{"params" => %{"status" => status}} = last], _}
      when status in ~w(completed interrupted failed) ->
        if last == List.last(events),
          do: {:ok, %{status: status, text: replay_text(events)}},
          else: {:error, :unconfirmed}

      {[], %{"stream_id" => ^turn, "cursor" => _}} ->
        {:ok, %{status: "running", text: replay_text(events)}}

      _ ->
        {:error, :unconfirmed}
    end
  end

  defp replay_text(events) do
    Enum.reduce(events, nil, fn
      %{
        "method" => "item/completed",
        "params" => %{"item" => %{"type" => "message", "role" => "assistant"} = item}
      },
      previous ->
        case content_text(item["content"]) do
          text when is_binary(text) and text != "" -> text
          _ -> previous
        end

      _, previous ->
        previous
    end)
  end

  @impl SynapsisLocalAgents.Adapter
  def start_turn(pid, thread_id, text) do
    params = %{"thread_id" => thread_id, "input" => [text_input(text)]}

    with {:ok, %{"turn_id" => turn_id}} <- request(pid, "turn/start", params, mutating: true),
         do: {:ok, %{turn_id: turn_id}}
  end

  @impl SynapsisLocalAgents.Adapter
  def steer_turn(pid, thread_id, turn_id, text) do
    params = %{"thread_id" => thread_id, "turn_id" => turn_id, "input" => [text_input(text)]}
    with {:ok, _} <- request(pid, "turn/steer", params, mutating: true), do: :ok
  end

  @impl SynapsisLocalAgents.Adapter
  def interrupt_turn(pid, thread_id, turn_id) do
    params = %{"thread_id" => thread_id, "turn_id" => turn_id}
    with {:ok, _} <- request(pid, "turn/interrupt", params, mutating: true), do: :ok
  end

  @impl SynapsisLocalAgents.Adapter
  def stop(pid), do: GenServer.call(pid, :stop, @connect_timeout + 5_000)

  defp conn(pid), do: GenServer.call(pid, :conn, @connect_timeout)

  defp request_conn(pid, "turn/start", %{"thread_id" => thread_id}),
    do: GenServer.call(pid, {:start_conn, thread_id}, @reconnect_timeout + @request_timeout)

  defp request_conn(pid, _method, _params), do: conn(pid)

  defp request(pid, method, params, opts \\ []) do
    with {:ok, conn} <- request_conn(pid, method, params),
         do: send_request(pid, conn, method, params, request_opts(opts), 1)
  catch
    :exit, reason -> {:error, {:sigma_unavailable, short(reason)}}
  end

  defp send_request(pid, conn, method, params, opts, retries) do
    case Client.request(conn.client, method, params, opts) do
      {:ok, %{"turn_id" => turn_id}} = reply when method == "turn/start" ->
        GenServer.cast(pid, {:follow, conn.generation, params["thread_id"], turn_id})
        reply

      {:ok, result} = reply when method in ["thread/start", "thread/resume"] ->
        thread_id = params["thread_id"] || result["thread_id"]
        GenServer.cast(pid, {:follow, conn.generation, thread_id, nil})
        reply

      {:ok, result} ->
        {:ok, result}

      # A local refusal racing the transport notification may use the
      # replacement connection once. A host error on a live connection must
      # not close it (closing it would itself cause another notification).
      {:error, %Error{code: "not_initialized"} = error} when retries > 0 ->
        case request_conn(pid, method, params) do
          {:ok, next} when next.generation > conn.generation ->
            send_request(pid, next, method, params, opts, retries - 1)

          _ ->
            {:error, error_of(error)}
        end

      {:error, %Error{} = error} ->
        {:error, error_of(error)}
    end
  end

  defp request_opts(opts) do
    [timeout_ms: @request_timeout] ++
      if(opts[:mutating], do: [command_id: Ecto.UUID.generate()], else: [])
  end

  defp error_of(%Error{code: code, details: %{"reason" => reason}}) when is_binary(reason),
    do: %{code: code, reason: reason}

  defp error_of(%Error{code: code}), do: %{code: code}

  # ── GenServer ─────────────────────────────────────────────────────────────

  @impl GenServer
  def init({config, owner}) do
    Process.flag(:trap_exit, true)

    state = %{
      config: config,
      owner: owner,
      client: nil,
      generation: 0,
      followed: MapSet.new(),
      late_follows: MapSet.new(),
      pending_starts: [],
      resume_failed: MapSet.new(),
      active_turns: %{},
      last_completed: %{},
      recovery: nil
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl GenServer
  def handle_continue(:connect, %{config: config} = state) do
    with {:ok, token} <- LocalAgentConfigs.resolve_token(config.id, config.url),
         {:ok, client} <- connect(config.url, token),
         _ref = Process.monitor(client),
         {:ok, %{"connection_id" => connection_id}} <- initialize(client) do
      Logger.info("sigma_connected", agent_id: config.id, connection_id: connection_id)
      notify(state, %Event{type: :status, data: %{state: :running}})
      {:noreply, %{state | client: client}}
    else
      {:error, %Error{code: code}} -> {:stop, {:sigma_connect_failed, code}, state}
      {:error, reason} -> {:stop, {:sigma_connect_failed, reason}, state}
    end
  end

  defp connect(url, token) do
    Client.connect(url,
      token: token,
      capabilities: @capabilities,
      connect_timeout_ms: @connect_timeout,
      request_timeout_ms: @request_timeout
    )
  end

  defp initialize(client) do
    params = %{
      "versions" => ["1.0"],
      "capabilities" => @capabilities,
      "required_capabilities" => @required
    }

    Client.request(client, "connection/initialize", params, timeout_ms: @connect_timeout)
  end

  @impl GenServer
  def handle_call(:conn, _from, %{client: nil} = state), do: {:reply, {:error, :not_ready}, state}

  def handle_call(:conn, _from, state), do: {:reply, {:ok, conn_of(state)}, state}

  # Starting a turn before its subscription is back can lose the entire reply
  # of a short turn. Hold only the caller's reference, never dispatch for it.
  def handle_call({:start_conn, thread_id}, from, state) do
    cond do
      state.recovery && MapSet.member?(state.followed, thread_id) ->
        {:noreply, %{state | pending_starts: [{thread_id, from} | state.pending_starts]}}

      MapSet.member?(state.resume_failed, thread_id) ->
        {:reply, {:error, :thread_resume_required}, state}

      true ->
        handle_call(:conn, from, state)
    end
  end

  def handle_call(:stop, _from, state) do
    close(state.client)
    {:stop, :normal, :ok, %{state | client: nil}}
  end

  @impl GenServer
  def handle_cast({:follow, generation, thread_id, turn_id}, state) do
    new_thread = not MapSet.member?(state.followed, thread_id)

    new_turn =
      is_binary(turn_id) and state.last_completed[thread_id] != turn_id and
        not Map.has_key?(state.active_turns, thread_id)

    state = %{state | followed: MapSet.put(state.followed, thread_id)}
    state = if new_turn, do: put_in(state.active_turns[thread_id], turn_id), else: state

    cond do
      # The caller may process an acknowledgement only after reconnect took its
      # snapshot. Recover the missing subscription without repeating the start.
      generation < state.generation and (new_thread or new_turn) ->
        state = %{state | late_follows: MapSet.put(state.late_follows, thread_id)}
        {:noreply, if(state.recovery, do: state, else: recover(state, state.late_follows))}

      generation == state.generation and is_nil(turn_id) ->
        {:noreply, %{state | resume_failed: MapSet.delete(state.resume_failed, thread_id)}}

      true ->
        {:noreply, state}
    end
  end

  @impl GenServer
  def handle_info({:samgita_protocol, client, effect}, %{client: client} = state),
    do: handle_effect(effect, state)

  def handle_info({ref, {:resumed, failures}}, %{recovery: {%Task{ref: ref}, _}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish_recovery(state, failures)}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{recovery: {%Task{ref: ref}, threads}} = state
      ) do
    Logger.warning("sigma_recovery_failed", agent_id: state.config.id, reason: short(reason))
    failures = for thread <- threads, do: {thread, state.active_turns[thread], "recovery_failed"}
    {:noreply, finish_recovery(state, failures)}
  end

  def handle_info({:DOWN, _ref, :process, client, reason}, %{client: client} = state),
    do: {:stop, {:sigma_disconnected, short(reason)}, %{state | client: nil}}

  def handle_info({:EXIT, owner, reason}, %{owner: owner} = state), do: {:stop, reason, state}
  def handle_info(_message, state), do: {:noreply, state}

  defp finish_recovery(state, failures) do
    # A late completion can settle a turn while its replay request is in flight.
    failures =
      Enum.reject(failures, fn {thread_id, turn_id, _} ->
        is_binary(turn_id) and state.last_completed[thread_id] == turn_id
      end)

    for {thread_id, turn_id, code} <- failures,
        is_binary(turn_id) and state.active_turns[thread_id] == turn_id do
      notify(state, %Event{
        type: :turn_recovery_required,
        thread_id: thread_id,
        turn_id: turn_id,
        data: %{reason: code}
      })
    end

    failed = MapSet.union(state.resume_failed, MapSet.new(failures, &elem(&1, 0)))
    state = %{state | recovery: nil, resume_failed: failed}

    if MapSet.size(state.late_follows) > 0 do
      recover(state, state.late_follows)
    else
      for {thread_id, from} <- Enum.reverse(state.pending_starts) do
        reply =
          if MapSet.member?(failed, thread_id),
            do: {:error, :thread_resume_required},
            else: {:ok, conn_of(state)}

        GenServer.reply(from, reply)
      end

      %{state | pending_starts: []}
    end
  end

  @impl GenServer
  def terminate(_reason, state) do
    stop_recovery(state.recovery)
    close(state.client)
  end

  defp conn_of(state),
    do: %{client: state.client, config: state.config, generation: state.generation}

  defp reconnect(state) do
    stop_recovery(state.recovery)

    with :ok <- Client.reconnect(state.client),
         {:ok, _} <- initialize(state.client) do
      Logger.info("sigma_reconnected", agent_id: state.config.id)
      notify(state, %Event{type: :status, data: %{state: :running}})
      {:ok, recover(%{state | generation: state.generation + 1}, state.followed)}
    else
      {:error, %Error{code: code}} -> {:error, code}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, short(reason)}
  end

  # A new connection follows nothing: resume the followed threads so their
  # notifications (and an active turn's backlog) reach it. Runs outside this
  # process, which must keep draining those notifications meanwhile.
  defp recover(state, followed) do
    state = %{
      state
      | late_follows: MapSet.new(),
        resume_failed: MapSet.difference(state.resume_failed, followed)
    }

    if MapSet.size(followed) == 0 do
      %{state | recovery: nil}
    else
      %{client: client, active_turns: active_turns} = state

      task =
        Task.Supervisor.async_nolink(SynapsisLocalAgents.TaskSupervisor, fn ->
          deadline = System.monotonic_time(:millisecond) + @request_timeout

          # Give active turns the first chance to resume within the shared budget.
          threads = Enum.sort_by(followed, &is_nil(active_turns[&1]))

          failures =
            Enum.reduce(threads, [], fn thread_id, failures ->
              with {:ok, _} <-
                     recover_request(
                       client,
                       "thread/resume",
                       %{"thread_id" => thread_id},
                       deadline
                     ),
                   :ok <- resume_turn(client, active_turns[thread_id], deadline) do
                failures
              else
                {:error, %Error{code: code}} ->
                  Logger.warning("sigma_resume_failed", code: code)
                  [{thread_id, active_turns[thread_id], code} | failures]
              end
            end)

          {:resumed, failures}
        end)

      %{state | recovery: {task, followed}}
    end
  end

  defp resume_turn(_client, nil, _deadline), do: :ok

  defp resume_turn(client, turn_id, deadline) do
    params = %{"stream_id" => turn_id, "cursor" => Client.replay_cursor(client, turn_id)}

    case recover_request(client, "stream/resume", params, deadline) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp recover_request(client, method, params, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      opts =
        Keyword.put(request_opts(mutating: method == "thread/resume"), :timeout_ms, remaining)

      Client.request(client, method, params, opts)
    else
      {:error, Error.new("timeout")}
    end
  end

  defp stop_recovery(nil), do: :ok
  defp stop_recovery({task, _}), do: Task.shutdown(task, :brutal_kill)

  defp close(nil), do: :ok

  defp close(client) do
    Client.close(client)
  catch
    :exit, _ -> :ok
  end

  # ── Events ────────────────────────────────────────────────────────────────

  defp handle_effect({:notification, %{"method" => method, "params" => params} = message}, state) do
    state =
      case notification(method, params) do
        nil ->
          state

        event ->
          notify(state, event)
          remember_turn(state, event)
      end

    ack(state.client, message)
    {:noreply, state}
  end

  defp handle_effect(:disconnected, state) do
    case reconnect(state) do
      {:ok, state} -> {:noreply, state}
      {:error, reason} -> {:stop, {:sigma_disconnected, reason}, %{state | recovery: nil}}
    end
  end

  # Host-initiated requests (approvals) are outside the negotiated groups.
  defp handle_effect({:request, message}, state) do
    Logger.info("sigma_request_unsupported", method: message["method"])
    _ = Client.reply(state.client, message, {:error, Error.new("unsupported_method")})
    {:noreply, state}
  end

  # A frame the client could not accept: it has already disconnected.
  defp handle_effect({:error, %Error{code: code}}, state),
    do: {:stop, {:sigma_disconnected, code}, state}

  defp handle_effect(_effect, state), do: {:noreply, state}

  defp remember_turn(state, %Event{type: :turn_completed, thread_id: thread_id, turn_id: turn_id}) do
    state = %{state | last_completed: Map.put(state.last_completed, thread_id, turn_id)}

    if state.active_turns[thread_id] == turn_id,
      do: %{
        state
        | active_turns: Map.delete(state.active_turns, thread_id),
          resume_failed: MapSet.delete(state.resume_failed, thread_id)
      },
      else: state
  end

  defp remember_turn(state, %Event{thread_id: thread_id, turn_id: turn_id})
       when is_binary(thread_id) and is_binary(turn_id),
       do: %{state | active_turns: Map.put(state.active_turns, thread_id, turn_id)}

  defp remember_turn(state, _event), do: state

  # Processed: a later stream/resume would start after this cursor.
  defp ack(client, %{"stream_id" => stream, "cursor" => cursor}),
    do: Client.ack_cursor(client, stream, cursor)

  defp ack(_client, _message), do: :ok

  defp notification("thread/started", p),
    do: %Event{type: :thread_started, thread_id: p["thread_id"]}

  defp notification("turn/started", p),
    do: %Event{type: :turn_started, thread_id: p["thread_id"], turn_id: p["turn_id"]}

  defp notification("turn/completed", p) do
    %Event{
      type: :turn_completed,
      thread_id: p["thread_id"],
      turn_id: p["turn_id"],
      data: %{status: p["status"], error: nil}
    }
  end

  defp notification("item/delta", p) do
    %Event{
      type: :item_delta,
      thread_id: p["thread_id"],
      turn_id: p["turn_id"],
      item_id: p["item_id"],
      data: %{delta: p["delta"]}
    }
  end

  defp notification(method, p) when method in ["item/started", "item/completed"] do
    %Event{
      type: if(method == "item/started", do: :item_started, else: :item_completed),
      thread_id: p["thread_id"],
      turn_id: p["turn_id"],
      item_id: p["item_id"],
      data: %{item: item(p["item"] || %{})}
    }
  end

  defp notification(_method, _params), do: nil

  defp notify(state, event),
    do: send(state.owner, {:local_agent_event, %{event | agent_id: state.config.id}})

  # ── Mapping helpers ───────────────────────────────────────────────────────

  # Item types follow the unified vocabulary the page renders (`agentMessage`).
  defp item(%{"type" => "message", "role" => "assistant"} = item),
    do: %{type: "agentMessage", text: content_text(item["content"])}

  defp item(%{"type" => "message", "role" => "user"} = item),
    do: %{type: "userMessage", text: content_text(item["content"])}

  defp item(%{"type" => "tool", "name" => name}), do: %{type: "tool", text: name}
  defp item(item), do: %{type: item["type"], text: nil}

  defp content_text(text) when is_binary(text), do: text

  defp content_text(blocks) when is_list(blocks) do
    blocks
    |> Enum.filter(&(is_map(&1) and &1["type"] == "text" and is_binary(&1["text"])))
    |> Enum.map_join("\n", & &1["text"])
  end

  defp content_text(_), do: nil

  # Sigma returns the newest messages without turn boundaries: one history turn.
  defp history(%{"messages" => messages}) when is_list(messages) do
    items =
      for %{"id" => id, "role" => role} = message <- messages,
          role in ["user", "assistant"],
          text = history_text(message),
          text != "" do
        %{id: id, role: if(role == "user", do: :user, else: :agent), text: text}
      end

    [%{id: "history", status: "completed", items: items}]
  end

  defp history(_thread), do: []

  defp history_text(message) do
    text = if is_binary(message["text"]), do: message["text"], else: ""

    case message["tools"] do
      [_ | _] = tools -> String.trim(text <> "\n\n(tools: " <> Enum.join(tools, ", ") <> ")")
      _ -> text
    end
  end

  defp text_input(text), do: %{"type" => "text", "text" => text}

  defp short(reason),
    do: reason |> inspect(limit: 5, printable_limit: 200) |> String.slice(0, 200)
end
