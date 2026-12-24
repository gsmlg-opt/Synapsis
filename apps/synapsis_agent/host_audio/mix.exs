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
        {:membrane_core, "~> 1.4"},
        {:membrane_raw_audio_format, "~> 0.12"},
        {:membrane_portaudio_plugin, "~> 0.19"}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto]]
end
