defmodule Mix.Tasks.Compile.MacosAudio do
  use Mix.Task.Compiler

  @moduledoc false
  @recursive true

  @impl true
  def clean, do: File.rm_rf(bundle())

  @impl true
  def run(args) do
    source = Path.expand("priv/voice/macos_audio.swift")
    plist = Path.expand("priv/voice/macos_audio.plist")
    entitlements = Path.expand("priv/voice/macos_audio.entitlements")
    bundle = bundle()
    seal = Path.join(bundle, "Contents/_CodeSignature/CodeResources")

    if "--force" in args or Mix.Utils.stale?([source, plist, entitlements, __ENV__.file], [seal]) do
      Mix.shell().info("Building Synapsis Host Audio.app")
      build!(bundle, source, plist, entitlements)
      {:ok, []}
    else
      {:noop, []}
    end
  end

  defp bundle, do: Path.join(Mix.Project.app_path(), "priv/voice/Synapsis Host Audio.app")

  defp build!(bundle, source, plist, entitlements) do
    [arch | _] = :erlang.system_info(:system_architecture) |> to_string() |> String.split("-")
    temp = Path.join(Path.dirname(bundle), ".macos-audio-#{System.pid()}")
    staged = Path.join(temp, Path.basename(bundle))
    executable = Path.join(staged, "Contents/MacOS/macos_audio")
    File.mkdir_p!(Path.dirname(executable))

    try do
      File.cp!(plist, Path.join(staged, "Contents/Info.plist"))

      run!("/usr/bin/xcrun", [
        "swiftc",
        "-parse-as-library",
        "-target",
        "#{arch}-apple-macosx12.0",
        "-O",
        source,
        "-o",
        executable
      ])

      run!("/usr/bin/codesign", [
        "--force",
        "--sign",
        "-",
        "--options",
        "runtime",
        "--entitlements",
        entitlements,
        staged
      ])

      old = Path.join(temp, "previous.app")
      if File.exists?(bundle), do: File.rename!(bundle, old)

      try do
        File.rename!(staged, bundle)
      rescue
        e ->
          if File.exists?(old), do: File.rename!(old, bundle)
          reraise e, __STACKTRACE__
      end
    after
      File.rm_rf!(temp)
    end
  end

  defp run!(command, args) do
    port = Port.open({:spawn_executable, command}, [:exit_status, :nouse_stdio, args: args])

    receive do
      {^port, {:exit_status, 0}} ->
        :ok

      {^port, {:exit_status, status}} ->
        Mix.raise("#{command} failed building the macOS voice helper (#{status})")
    after
      120_000 ->
        Port.close(port)
        Mix.raise("#{command} timed out building the macOS voice helper")
    end
  end
end
