defmodule Synapsis.Browser.Launcher do
  @moduledoc false
  alias Backplane.AgentRuntime.{Command, Error}
  alias Backplane.AgentRuntime.Tools.LocalCommand

  # The browser inherits the desktop session environment. Provider credentials and
  # other values from the agent service environment are not command arguments.
  @environment ~w(PATH HOME USER LOGNAME DISPLAY XAUTHORITY WAYLAND_DISPLAY XDG_RUNTIME_DIR
    XDG_SESSION_TYPE XDG_DATA_DIRS XDG_CONFIG_DIRS XDG_CONFIG_HOME XDG_CACHE_HOME XDG_DATA_HOME
    DBUS_SESSION_BUS_ADDRESS LANG LC_ALL FONTCONFIG_FILE FONTCONFIG_PATH TMPDIR)

  def start(command_text) when is_binary(command_text) do
    env = Map.take(System.get_env(), @environment)

    with [program | args] <- OptionParser.split(command_text),
         path when is_binary(path) <- System.find_executable(program),
         {:ok, server} <- LocalCommand.start_link(name: nil, cleanup_timeout: 2_500) do
      invocation = %{
        executable: path,
        arguments: args,
        workspace: System.user_home!(),
        environment: env,
        owner_run_id: Ecto.UUID.generate(),
        owner_pid: self(),
        incarnation: 1,
        session_id: System.unique_integer([:positive, :monotonic])
      }

      result =
        with {:ok, command} <-
               Command.new(%{
                 adapter: LocalCommand,
                 server: server,
                 allowed_environment: env,
                 deadline_limit: :infinity,
                 output_policy: :truncate,
                 output_limit: 4096
               }),
             :ok <- Command.reserve(command, invocation),
             {:ok, job} <- Command.start(command, invocation) do
          {:ok, %{server: server, command: command, invocation: invocation, job: job}}
        end

      case result do
        {:ok, _} ->
          result

        _ ->
          shutdown(server)
          unavailable()
      end
    else
      _ -> unavailable()
    end
  rescue
    _error in [ArgumentError, RuntimeError] -> unavailable()
  end

  def start(_), do: unavailable()

  def running?(%{server: server, command: command, invocation: invocation, job: job}) do
    Process.alive?(server) and
      match?({:ok, %{status: :running}}, Command.read(command, invocation, job, cursor: 0))
  catch
    :exit, _ -> false
  end

  def stop(%{server: server, command: command, invocation: invocation}) do
    if Process.alive?(server) do
      case Command.cancel_confirmed(command, invocation, 3_000) do
        :ok ->
          shutdown(server)

        {:error, _} ->
          {:error, Error.new(:unknown_outcome, "Could not confirm browser process cleanup")}
      end
    else
      :ok
    end
  catch
    :exit, _ ->
      {:error, Error.new(:unknown_outcome, "Browser process owner exited during cleanup")}
  end

  def shutdown(server) do
    if Process.alive?(server), do: GenServer.stop(server, :normal, 4_000)
    :ok
  end

  defp unavailable,
    do:
      {:error,
       Error.new(:execution_failure, "Could not launch the configured host browser command")}
end
