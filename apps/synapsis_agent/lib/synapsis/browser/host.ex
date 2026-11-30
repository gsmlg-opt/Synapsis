defmodule Synapsis.Browser.Host do
  @moduledoc "Owns one host browser process and a separate DevTools session for each native Session."
  use GenServer
  require Logger

  alias Backplane.AgentRuntime.Error
  alias Backplane.CDP.{Client, MCP}
  alias Synapsis.Agent.Tools.Browser
  alias Synapsis.Browser.Launcher

  def start_link(options \\ []) do
    {name, opts} = Keyword.pop(options, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  def run(key, command, timeout, fingerprint, server \\ __MODULE__) do
    GenServer.call(server, {:run, key, command, timeout, fingerprint}, timeout + 6_000)
  catch
    :exit, _ -> error(:unknown_outcome, "Browser operation could not be confirmed")
  end

  def cancel(key, server \\ __MODULE__), do: GenServer.call(server, {:cancel, key}, 5_000)

  @impl true
  def init(options) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       settings:
         Keyword.get(options, :settings, fn -> Synapsis.BuiltInTools.get()["browser"] end),
       config: nil,
       launcher: nil,
       launcher_ready: false,
       sessions: %{},
       active: %{},
       idle: nil
     }}
  end

  @impl true
  def handle_call({:run, {owner, _} = key, command, timeout, fingerprint}, from, state) do
    config = state.settings.()

    cond do
      Browser.config_fingerprint(config) != fingerprint ->
        {:reply, error(:forbidden, "Host Browser settings changed; prepare a new turn"), state}

      Enum.any?(state.active, fn {{pid, _}, _} -> pid == owner end) ->
        {:reply, error(:resource_conflict, "A Browser action is already running in this session"),
         state}

      true ->
        case configure(state, config) do
          {:ok, state} -> begin_action(state, key, command, timeout, from)
          {failure, state} -> {:reply, failure, state}
        end
    end
  end

  def handle_call({:cancel, key}, _from, state) do
    {:reply, :ok, abort(state, key, :cancelled)}
  end

  defp configure(%{config: nil} = state, config), do: {:ok, %{state | config: config}}

  defp configure(state, config) do
    routing = ["port", "startup_command"]

    cond do
      Map.take(state.config, routing) == Map.take(config, routing) ->
        {:ok, %{state | config: config}}

      map_size(state.active) > 0 ->
        {error(:resource_conflict, "The previous Browser settings still have an active action"),
         state}

      true ->
        case stop_owned(state) do
          {:ok, state} -> {:ok, %{drop_sessions(state) | config: config}}
          failure -> {failure, state}
        end
    end
  end

  defp begin_action(state, {owner, _}, "stop", _timeout, _from) do
    cond do
      map_size(state.active) > 0 ->
        {:reply, error(:resource_conflict, "The browser has an active operation"), state}

      state.launcher == nil ->
        {:reply, {:ok, %{"closed" => false, "owned" => false}}, drop_session(state, owner)}

      true ->
        case stop_owned(state) do
          {:ok, state} ->
            {:reply, {:ok, %{"closed" => true, "running" => false}}, drop_sessions(state)}

          failure ->
            {:reply, failure, state}
        end
    end
  end

  defp begin_action(state, {owner, _} = key, command, timeout, from) do
    deadline = now() + timeout

    with {:ok, state} <- maybe_launch(state, command),
         {:ok, session, state} <- cdp_session(state, owner, command) do
      port = state.config["port"]
      launcher = state.launcher

      host = self()

      task =
        Task.Supervisor.async_nolink(Synapsis.Tool.TaskSupervisor, fn ->
          perform(command, session, port, launcher, deadline, host)
        end)

      entry = %{
        task: task,
        from: from,
        caller: Process.monitor(elem(from, 0)),
        session: session,
        timer: Process.send_after(self(), {:deadline, key, task.ref}, max(0, deadline - now()))
      }

      {:noreply, %{disarm(state) | active: Map.put(state.active, key, entry)}}
    else
      {failure, %{launcher_ready: false, launcher: launcher, active: active} = updated}
      when not is_nil(launcher) and map_size(active) == 0 ->
        {:reply, failure, retire_failed_start(updated)}

      {failure, %{} = updated} ->
        {:reply, failure, arm(updated)}
    end
  end

  defp maybe_launch(state, action) when action in ["status", "doctor"], do: {:ok, state}

  defp maybe_launch(%{launcher: launcher} = state, action) when not is_nil(launcher) do
    if Launcher.running?(launcher) do
      {:ok, state}
    else
      case stop_owned(state) do
        {:ok, state} -> maybe_launch(drop_sessions(state), action)
        failure -> {failure, state}
      end
    end
  end

  defp maybe_launch(state, _action) do
    case listening(state.config["port"]) do
      :ok ->
        {:ok, state}

      {:error, :econnrefused} ->
        case state.config["startup_command"] do
          cmd when is_binary(cmd) and cmd != "" ->
            case Launcher.start(cmd) do
              {:ok, launcher} -> {:ok, %{state | launcher: launcher, launcher_ready: false}}
              failure -> {failure, state}
            end

          _ ->
            {error(
               :unsupported_capability,
               "Browser is stopped. Configure its startup command under Settings → Tools → Built in or start the browser on the configured CDP port."
             ), state}
        end

      {:error, _} ->
        {error(:execution_failure, "Cannot connect to the configured Browser port"), state}
    end
  end

  defp cdp_session(state, _owner, command) when is_binary(command), do: {:ok, nil, state}

  defp cdp_session(state, owner, _command) do
    case state.sessions[owner] do
      %{pid: pid} when is_pid(pid) ->
        if Process.alive?(pid),
          do: {:ok, pid, state},
          else: open_session(drop_session(state, owner), owner)

      nil ->
        open_session(state, owner)
    end
  end

  defp open_session(state, owner) do
    # The published CDP session child takes an explicit loopback port and keeps
    # page IDs, snapshot UIDs and observer connections local to that child.
    key = {state.config["port"], {:synapsis, make_ref()}}

    case DynamicSupervisor.start_child(Backplane.CDP.Sessions, {MCP.Session, key}) do
      {:ok, pid} ->
        {:ok, pid, put_in(state.sessions[owner], %{pid: pid, monitor: Process.monitor(owner)})}

      _ ->
        {error(:execution_failure, "Could not open a Chrome DevTools session"), state}
    end
  end

  defp perform(action, _session, port, launcher, _deadline, _host)
       when action in ["status", "doctor"] do
    case listening(port) do
      :ok ->
        with {:ok, _} <- Client.pages(port), do: status(port, true, launcher)

      {:error, :econnrefused} ->
        status(port, false, launcher)

      {:error, _} ->
        error(:execution_failure, "Could not check the configured Browser port")
    end
  end

  defp perform(command, session, port, launcher, deadline, host) do
    case await_browser(port, launcher, min(deadline, now() + 10_000)) do
      :ok ->
        send(host, {:browser_ready, self()})

        if command == "start" do
          status(port, true, launcher)
        else
          {name, args} = command
          MCP.call(session, name, args)
        end

      {:error, _} = failure ->
        {:startup_failed, failure}
    end
  end

  defp await_browser(port, launcher, deadline) do
    result =
      with :ok <- listening(port),
           {:ok, _pages} <- Client.pages(port),
           do: :ok

    cond do
      result == :ok ->
        :ok

      is_nil(launcher) ->
        error(:execution_failure, "The configured port did not return a Chrome DevTools endpoint")

      not Launcher.running?(launcher) ->
        error(:execution_failure, "The browser startup command exited before CDP was ready")

      now() >= deadline ->
        error(:timeout, "The browser startup command did not open a ready CDP endpoint")

      true ->
        # Chromium may accept TCP connections before its /json/list route is ready.
        Process.sleep(min(75, max(1, deadline - now())))
        await_browser(port, launcher, deadline)
    end
  end

  defp status(port, running, launcher),
    do:
      {:ok,
       %{
         "running" => running,
         "port" => port,
         "owned" => launcher != nil and Launcher.running?(launcher)
       }}

  defp listening(port) do
    case :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 250) do
      {:ok, socket} -> :gen_tcp.close(socket)
      error -> error
    end
  end

  @impl true
  def handle_info({:browser_ready, pid}, state) do
    ready =
      not is_nil(state.launcher) and Enum.any?(state.active, fn {_, op} -> op.task.pid == pid end)

    {:noreply, %{state | launcher_ready: state.launcher_ready or ready}}
  end

  def handle_info({ref, result}, state) when is_reference(ref) do
    case Enum.find(state.active, fn {_, op} -> op.task.ref == ref end) do
      {key, entry} ->
        state = remove_action(state, key, entry)

        case result do
          {:startup_failed, failure} ->
            GenServer.reply(entry.from, failure)
            state = if map_size(state.active) == 0, do: retire_failed_start(state), else: state
            {:noreply, arm(state)}

          _ ->
            GenServer.reply(entry.from, normalize(result))
            {:noreply, arm(state)}
        end

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:deadline, key, task_ref}, state) do
    case state.active[key] do
      %{task: %{ref: ^task_ref}} -> {:noreply, abort(state, key, :timeout)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Enum.find(state.active, fn {_, op} -> ref in [op.task.ref, op.caller] end) do
      {key, _} ->
        {:noreply, abort(state, key, :unknown_outcome)}

      nil ->
        case state.sessions[pid] do
          %{monitor: ^ref} ->
            state =
              Enum.reduce(Map.keys(state.active), state, fn
                {^pid, _} = key, acc -> abort(acc, key, :cancelled)
                _, acc -> acc
              end)

            {:noreply, drop_session(state, pid)}

          _ ->
            {:noreply, state}
        end
    end
  end

  def handle_info({:idle, token}, %{idle: {_timer, token}, active: active} = state)
      when map_size(active) == 0 do
    {:noreply, state |> Map.put(:idle, nil) |> retire_failed_start()}
  end

  def handle_info({:EXIT, pid, _}, %{launcher: %{server: pid}} = state),
    do: {:noreply, drop_sessions(%{state | launcher: nil, launcher_ready: false})}

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state) do
    Enum.each(state.active, fn {_, op} -> Task.shutdown(op.task, :brutal_kill) end)
    drop_sessions(state)
    if state.launcher, do: Launcher.shutdown(state.launcher.server)
    :ok
  end

  defp normalize({:error, message}) when is_binary(message),
    do: error(:execution_failure, message)

  defp normalize(result), do: result

  defp remove_action(state, key, entry) do
    Process.cancel_timer(entry.timer)
    Process.demonitor(entry.caller, [:flush])
    Process.demonitor(entry.task.ref, [:flush])
    %{state | active: Map.delete(state.active, key)}
  end

  defp abort(state, key, reason) do
    case state.active[key] do
      nil ->
        state

      entry ->
        state = remove_action(state, key, entry)
        Task.shutdown(entry.task, :brutal_kill)

        GenServer.reply(
          entry.from,
          error(reason, "Browser operation ended before its result was confirmed")
        )

        state = if entry.session, do: drop_session(state, elem(key, 0)), else: state

        if map_size(state.active) == 0 and not is_nil(state.launcher) and not state.launcher_ready do
          retire_failed_start(state)
        else
          arm(state)
        end
    end
  end

  defp stop_owned(%{launcher: nil} = state), do: {:ok, disarm(state)}

  defp stop_owned(state) do
    with :ok <- Launcher.stop(state.launcher),
         do: {:ok, disarm(%{state | launcher: nil, launcher_ready: false})}
  end

  defp retire_failed_start(state) do
    case stop_owned(state) do
      {:ok, updated} ->
        drop_sessions(updated)

      _ ->
        Logger.warning("browser_process_cleanup_unconfirmed", port: state.config["port"])
        state
    end
  end

  defp drop_session(state, owner) do
    case Map.pop(state.sessions, owner) do
      {nil, _} ->
        state

      {%{pid: pid, monitor: ref}, sessions} ->
        Process.demonitor(ref, [:flush])
        # The CDP supervisor confirms child termination. Observers monitor the
        # session and close their own WebSockets when that owner exits.
        if Process.alive?(pid), do: DynamicSupervisor.terminate_child(Backplane.CDP.Sessions, pid)
        %{state | sessions: sessions}
    end
  end

  defp drop_sessions(state),
    do: Enum.reduce(Map.keys(state.sessions), state, &drop_session(&2, &1))

  defp disarm(%{idle: nil} = state), do: state

  defp disarm(state) do
    {timer, _} = state.idle
    Process.cancel_timer(timer)
    %{state | idle: nil}
  end

  defp arm(%{active: active} = state) when map_size(active) > 0, do: state

  defp arm(%{config: %{"idle_timeout_seconds" => n}, launcher: launcher} = state)
       when n > 0 and not is_nil(launcher) do
    state = disarm(state)
    token = make_ref()
    %{state | idle: {Process.send_after(self(), {:idle, token}, n * 1_000), token}}
  end

  defp arm(state), do: disarm(state)

  defp now, do: System.monotonic_time(:millisecond)
  defp error(class, message), do: {:error, Error.new(class, message)}
end
