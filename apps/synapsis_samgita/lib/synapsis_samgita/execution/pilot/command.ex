defmodule SynapsisSamgita.Execution.Pilot.Command do
  @moduledoc false
  # No shell, no inherited credentials, no model-supplied commands. Limit both
  # elapsed time and buffered output. Never include process output in errors.
  @limit 1_048_576

  def run(path, [program | args], timeout, extra \\ %{}) do
    with executable when is_binary(executable) <- System.find_executable(program) do
      port =
        Port.open({:spawn_executable, executable}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          :use_stdio,
          cd: path,
          args: args,
          env: environment(extra)
        ])

      try do
        collect(port, System.monotonic_time(:millisecond) + timeout, "")
      after
        if Port.info(port), do: Port.close(port)
      end
    else
      _ -> {:error, :command_unavailable}
    end
  rescue
    _ -> {:error, :command_unavailable}
  end

  defp environment(extra) do
    inherited = System.get_env()

    %{
      "PATH" => inherited["PATH"] || "/usr/bin:/bin",
      "LANG" => "C.UTF-8",
      "GIT_CONFIG_NOSYSTEM" => "1",
      "GIT_CONFIG_GLOBAL" => "/dev/null",
      "GIT_TERMINAL_PROMPT" => "0",
      "GIT_NO_REPLACE_OBJECTS" => "1"
    }
    |> Map.merge(extra)
    |> then(fn keep ->
      clear =
        for k <- Map.keys(inherited),
            not Map.has_key?(keep, k),
            do: {String.to_charlist(k), false}

      clear ++ Enum.map(keep, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
    end)
  end

  defp collect(port, deadline, data) do
    ms = deadline - System.monotonic_time(:millisecond)

    if ms > 0 do
      receive do
        {^port, {:data, bytes}} when byte_size(bytes) + byte_size(data) <= @limit ->
          collect(port, deadline, data <> bytes)

        {^port, {:data, _}} ->
          {:error, :output_limit}

        {^port, {:exit_status, code}} ->
          {:ok, code, data}
      after
        ms -> {:error, :command_timeout}
      end
    else
      {:error, :command_timeout}
    end
  end
end
