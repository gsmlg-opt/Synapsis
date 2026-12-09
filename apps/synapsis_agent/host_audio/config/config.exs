import Config

# Enumeration, microphone previews and duplex calls must load the same PortAudio.
config :bundlex, :disable_precompiled_os_deps, apps: [:membrane_portaudio_plugin]

# Standard output is exclusively the framed parent Port.
config :logger, :default_handler, config: %{type: :standard_error}
config :logger, level: :warning
