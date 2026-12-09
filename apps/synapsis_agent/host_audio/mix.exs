defmodule SynapsisHostAudio.MixProject do
  use Mix.Project

  def project do
    [
      app: :synapsis_host_audio,
      version: "0.1.0",
      elixir: "~> 1.18",
      releases: [synapsis_host_audio: [include_erts: true]],
      compilers: Mix.compilers() ++ [:voice_duplex],
      deps: [
        {:membrane_core, "~> 1.3.6"},
        {:membrane_raw_audio_format, "~> 0.12.3"},
        {:membrane_portaudio_plugin, "~> 0.19.6"}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto]]
end
