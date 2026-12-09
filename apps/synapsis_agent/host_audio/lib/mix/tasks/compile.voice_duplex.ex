defmodule Mix.Tasks.Compile.VoiceDuplex do
  use Mix.Task.Compiler
  @moduledoc false

  @impl true
  def run(args) do
    source = Path.expand("../../../c_src/voice_duplex.cpp", __DIR__)
    target = target()

    if "--force" in args or
         Mix.Utils.stale?([source, Path.rootname(source) <> ".hpp", __ENV__.file], [target]) do
      File.mkdir_p!(Path.dirname(target))
      flags = run!("pkg-config", ["--cflags", "--libs", "portaudio-2.0", "speexdsp"])
      temp = "#{target}.#{System.pid()}.tmp"

      try do
        run!(
          System.get_env("CXX", "c++"),
          ["-std=c++17", "-O2", source, "-o", temp] ++ OptionParser.split(flags)
        )

        File.rename!(temp, target)
      after
        File.rm(temp)
      end

      {:ok, []}
    else
      {:noop, []}
    end
  end

  @impl true
  def clean do
    File.rm(target())
    :ok
  end

  defp target, do: Path.join(Mix.Project.app_path(), "priv/voice/voice_duplex")

  defp run!(command, args) do
    executable = System.find_executable(command) || Mix.raise("Missing #{command} for host audio")

    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: args
      ])

    receive_result(port, command, [], System.monotonic_time(:millisecond) + 120_000)
  end

  defp receive_result(port, command, output, deadline) do
    receive do
      {^port, {:data, data}} ->
        receive_result(port, command, [data | output], deadline)

      {^port, {:exit_status, status}} ->
        message = output |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()

        if status != 0,
          do: Mix.raise("#{command} failed building host audio (#{status}): #{message}")

        message
    after
      max(0, deadline - System.monotonic_time(:millisecond)) ->
        Port.close(port)
        Mix.raise("#{command} timed out building host audio")
    end
  end
end
