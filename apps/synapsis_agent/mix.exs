defmodule SynapsisAgent.MixProject do
  use Mix.Project

  @version "0.4.3"

  def project do
    [
      app: :synapsis_agent,
      version: @version,
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      compilers: Mix.compilers() ++ audio_compilers(),
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {SynapsisAgent.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp audio_compilers do
    case :os.type() do
      {:unix, :darwin} -> [:host_audio, :macos_audio]
      {:unix, :linux} -> [:host_audio]
      _ -> []
    end
  end

  defp deps do
    [
      {:synapsis_data, in_umbrella: true},
      {:synapsis_core, in_umbrella: true},
      {:synapsis_local_agents, in_umbrella: true},
      {:synapsis_provider, in_umbrella: true},
      {:synapsis_mcp, in_umbrella: true},
      {:synapsis_workspace, in_umbrella: true},
      {:backplane_agent_runtime, "~> 1.10.126"},
      {:backplane_cdp, "~> 1.10.115"},
      {:crontab, "~> 1.2.1"},
      {:tzdata, "~> 1.2.2"},
      {:gaoxy_test, "~> 0.16.6", only: :test},
      {:synapsis_sandbox, in_umbrella: true, only: :test},
      {:formata, "~> 0.4"},
      {:http_fetch, "~> 1.0.0-rc.20"}
    ] ++ diagnostics_deps()
  end

  defp diagnostics_deps do
    case System.get_env("BACKPLANE_DIAGNOSTICS_CLIENT_PATH") do
      path when path in [nil, ""] -> []
      path -> [{:backplane_diagnostics_client, path: Path.expand(path), optional: true}]
    end
  end
end
