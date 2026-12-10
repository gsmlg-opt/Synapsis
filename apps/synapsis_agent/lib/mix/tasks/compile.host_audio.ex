defmodule Mix.Tasks.Compile.HostAudio do
  use Mix.Task.Compiler
  @moduledoc false
  @recursive true

  @worker "synapsis_host_audio"
  @manifest ".synapsis-build"
  @inputs ~w(mix.exs mix.lock config/**/* lib/**/* c_src/**/* rel/**/*)

  @impl true
  def run(args) do
    project = project_dir()
    with_package_lock(fn -> ensure_runtime(project, args) end)
  end

  defp ensure_runtime(project, args) do
    target = runtime()
    digest = fingerprint(project)

    if "--force" in args or File.read(Path.join(target, @manifest)) != {:ok, digest} or
         !complete?(target) do
      Mix.shell().info("Building independent Synapsis host audio runtime")
      package!(project, target, digest)
      {:ok, []}
    else
      {:noop, []}
    end
  end

  @impl true
  def clean do
    with_package_lock(fn -> File.rm_rf!(runtime()) end)
    :ok
  end

  defp project_dir, do: Path.expand("host_audio", Path.dirname(Mix.Project.project_file()))
  defp runtime, do: Path.join(Mix.Project.app_path(), "priv/voice/runtime")

  # Development and test builds can share the same priv symlink. Use a common
  # packaging lock distinct from the nested release's own compilation lock.
  defp with_package_lock(fun) do
    Mix.Project.with_build_lock(
      [deps_build_path: Path.join(project_dir(), "_build/package")],
      fun
    )
  end

  defp fingerprint(project) do
    inputs =
      for pattern <- @inputs,
          file <- Path.wildcard(Path.join(project, pattern)),
          File.regular?(file) do
        {Path.relative_to(file, project), :crypto.hash(:sha256, File.read!(file))}
      end

    # A release contains ERTS, architecture-specific NIFs and the linked PortAudio worker.
    toolchain =
      {System.build_info(), :erlang.system_info(:system_architecture),
       :erlang.system_info(:version), System.get_env("NIX_CC")}

    compiler = Path.expand("../lib/mix/tasks/compile.host_audio.ex", project)
    value = {File.read!(compiler), toolchain, Enum.sort(inputs)}
    :crypto.hash(:sha256, :erlang.term_to_binary(value)) |> Base.encode16(case: :lower)
  end

  defp complete?(dir) do
    File.regular?(Path.join(dir, "bin/#{@worker}")) and
      File.regular?(Path.join(dir, "releases/start_erl.data")) and
      Path.wildcard(Path.join(dir, "lib/#{@worker}-*/priv/voice/voice_duplex")) != []
  end

  defp package!(project, target, digest) do
    mix = System.find_executable("mix") || Mix.raise("mix is required to build host audio")

    stage =
      Path.join(
        Path.dirname(target),
        ".runtime-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    release = Path.join(stage, "release")
    previous = Path.join(stage, "previous")
    # Mix creates relative links into dependency source trees. Building through
    # the outer app's priv symlink makes those links resolve at the wrong depth.
    build = Path.join([project, "_build", Path.basename(stage)])
    env = worker_env(build)
    File.mkdir_p!(stage)

    try do
      run!(mix, ["deps.get", "--only", "prod", "--check-locked"], project, env, 300_000)
      run!(mix, ["release", @worker, "--path", release, "--overwrite"], project, env, 600_000)
      unless complete?(release), do: Mix.raise("Incomplete host audio release at #{release}")

      run!(
        Path.join(release, "bin/#{@worker}"),
        [
          "eval",
          """
          Enum.each([
            Synapsis.Voice.AudioEndpoint.Duplex,
            Membrane.PortAudio.Devices.Nif,
            Membrane.PortAudio.Source.Native.Nif,
            Membrane.PortAudio.Sink.Native.Nif
          ], &Code.ensure_loaded!/1)
          """
        ],
        project,
        env,
        30_000
      )

      File.write!(Path.join(release, @manifest), digest)

      if File.exists?(target), do: File.rename!(target, previous)

      case File.rename(release, target) do
        :ok ->
          File.rm_rf!(previous)

        {:error, reason} ->
          if File.exists?(previous), do: File.rename!(previous, target)
          Mix.raise("Could not publish host audio release at #{target}: #{inspect(reason)}")
      end
    after
      File.rm_rf!(build)
      # Retain the previous release for recovery if the filesystem refused rollback.
      unless File.exists?(previous), do: File.rm_rf!(stage)
    end
  end

  defp run!(executable, args, project, env, timeout) do
    port =
      Port.open({:spawn_executable, executable}, [
        :exit_status,
        :nouse_stdio,
        args: args,
        cd: project,
        env: env
      ])

    receive do
      {^port, {:exit_status, 0}} ->
        :ok

      {^port, {:exit_status, status}} ->
        Mix.raise("Host audio #{Path.basename(executable)} #{hd(args)} failed (#{status})")
    after
      timeout ->
        terminate_command(port)
        Mix.raise("Host audio #{Path.basename(executable)} #{hd(args)} timed out")
    end
  end

  # Closing a :nouse_stdio Port alone does not interrupt a nested Mix VM. On
  # Unix spawn_executable starts the command in its own process group. Stop it
  # before deleting its staging directory on timeout.
  defp terminate_command(port) do
    with {:os_pid, pid} when pid > 1 <- Port.info(port, :os_pid),
         kill when is_binary(kill) <- System.find_executable("kill") do
      killer =
        Port.open({:spawn_executable, kill}, [
          :nouse_stdio,
          :exit_status,
          args: ["-KILL", "--", Integer.to_string(-pid)]
        ])

      receive do
        {^killer, {:exit_status, _status}} -> :ok
      after
        1_000 -> if Port.info(killer), do: Port.close(killer)
      end
    end

    if Port.info(port), do: Port.close(port)
  end

  defp worker_env(build_path) do
    # Keep the developer's Hex cache, certificates, proxies and native toolchain.
    # Outer Mix build, dependency and release paths belong to a different OTP tree.
    overrides =
      ~w(MIX_ENV MIX_TARGET MIX_EXS MIX_BUILD_PATH MIX_BUILD_ROOT MIX_DEPS_PATH MIX_LOCKFILE
                   MIX_APP_PATH MIX_ENV_PATH ERL_LIBS ERL_FLAGS ERL_AFLAGS ERL_ZFLAGS ELIXIR_ERL_OPTIONS)

    removed =
      for key <- Map.keys(System.get_env()),
          key in overrides or String.starts_with?(key, "RELEASE_"),
          key not in ["MIX_ENV", "MIX_BUILD_PATH", "ERL_FLAGS"],
          do: {String.to_charlist(key), false}

    # Bundlex invokes gcc/g++ by name. Use the Nix host compiler even when the
    # shell also exposes a build compiler linked against a different libc.
    path =
      case System.get_env("NIX_CC") do
        cc when is_binary(cc) and cc != "" ->
          [
            {~c"PATH",
             String.to_charlist(Path.join(cc, "bin") <> ":" <> System.fetch_env!("PATH"))}
          ]

        _ ->
          []
      end

    [
      {~c"MIX_ENV", ~c"prod"},
      {~c"MIX_BUILD_PATH", String.to_charlist(build_path)},
      {~c"ERL_FLAGS", ~c"+S 2:2 +SDcpu 1 +SDio 2 +A 4"} | path ++ removed
    ]
  end
end
