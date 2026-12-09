FROM node:24.22.1-bookworm-slim@sha256:be8204d4bd327363357f532187b752ff62759c31bedf98e9e18fc08c9cbd605c AS filesystem_runtime

FROM rust:1.99.0-slim-bookworm@sha256:2c3a22f0a5533ea2dd5a16627bc841228151faa2d4de2644ac9987e4a2f1f2fa AS native_toolchain

# Build stage
FROM hexpm/elixir:1.18.4-erlang-28.3-debian-bookworm-20260316-slim AS build

RUN apt-get update -y && \
    apt-get install -y build-essential git curl ca-certificates cmake pkg-config libclang-dev \
      portaudio19-dev libspeexdsp-dev && \
    apt-get clean && rm -f /var/lib/apt/lists/*_*

COPY --from=native_toolchain /usr/local/cargo /usr/local/cargo
COPY --from=native_toolchain /usr/local/rustup /usr/local/rustup
# Build Vize with its supported source selector for this image's glibc.
ENV CARGO_HOME=/usr/local/cargo \
    RUSTUP_HOME=/usr/local/rustup \
    PATH="/usr/local/cargo/bin:${PATH}" \
    VIZE_EX_BUILD=1

WORKDIR /app

# Install hex + rebar
RUN mix local.hex --force && mix local.rebar --force

ENV MIX_ENV=prod
# Placeholder secrets for compile/release config evaluation only.
# Override at runtime via docker-compose / orchestration.
ENV SECRET_KEY_BASE=build-only-placeholder-key-that-is-at-least-64-bytes-long-for-phoenix
ENV SYNAPSIS_ENCRYPTION_KEY=build-only-encryption-key-32bytes

# Install mix deps (layer-cached)
COPY mix.exs mix.lock ./
COPY rel/filesystem_runtime.exs rel/
COPY apps/synapsis_agent/mix.exs apps/synapsis_agent/
COPY apps/synapsis_cli/mix.exs apps/synapsis_cli/
COPY apps/synapsis_core/mix.exs apps/synapsis_core/
COPY apps/synapsis_local_agents/mix.exs apps/synapsis_local_agents/
COPY apps/synapsis_data/mix.exs apps/synapsis_data/
COPY apps/synapsis_mcp/mix.exs apps/synapsis_mcp/
COPY apps/synapsis_provider/mix.exs apps/synapsis_provider/
COPY apps/synapsis_samgita/mix.exs apps/synapsis_samgita/
COPY apps/synapsis_sandbox/mix.exs apps/synapsis_sandbox/
COPY apps/synapsis_server/mix.exs apps/synapsis_server/
COPY apps/synapsis_web/mix.exs apps/synapsis_web/
COPY apps/synapsis_workspace/mix.exs apps/synapsis_workspace/

RUN mix deps.get --only prod
RUN mix deps.compile --skip-umbrella-children

COPY apps/synapsis_agent/host_audio/mix.exs apps/synapsis_agent/host_audio/mix.lock apps/synapsis_agent/host_audio/
RUN cd apps/synapsis_agent/host_audio && mix deps.get --only prod --check-locked

# Install JS packages via duskmoon_npm (Phoenix JS comes from deps/ via file:)
COPY package.json package-lock.json ./
COPY apps/synapsis_web/package.json apps/synapsis_web/
COPY packages/hooks/package.json packages/hooks/
COPY packages/tool-host/package.json packages/tool-host/
RUN mix npm.ci

# Copy application source
COPY config config
COPY apps apps
COPY packages packages
COPY rel rel

# The release hook packages the same explicit distribution into its version directory.
COPY --from=filesystem_runtime /usr/local/bin/node /opt/filesystem-runtime/bin/node
COPY --from=filesystem_runtime /usr/local/LICENSE /opt/filesystem-runtime/LICENSE
ENV SYNAPSIS_FILESYSTEM_RUNTIME_ROOT=/opt/filesystem-runtime

ARG SYNAPSIS_GIT_REF
ARG SYNAPSIS_RELEASE_TIME
ENV SYNAPSIS_GIT_REF=${SYNAPSIS_GIT_REF}
ENV SYNAPSIS_RELEASE_TIME=${SYNAPSIS_RELEASE_TIME}

# Build production assets with DuskmoonBundler
WORKDIR /app/apps/synapsis_web
RUN mix assets.deploy
WORKDIR /app

# Compile and build release
RUN mix compile
RUN mix release synapsis

# Runtime stage
FROM debian:bookworm-slim AS runtime

RUN apt-get update -y && \
    apt-get install -y libstdc++6 openssl libncurses5 locales ca-certificates ripgrep git inotify-tools \
      libportaudio2 libspeexdsp1 && \
    apt-get clean && rm -f /var/lib/apt/lists/*_*

# Set locale
RUN sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && locale-gen
ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

WORKDIR /app

# Copy the release from build stage
COPY --from=build /app/_build/prod/rel/synapsis ./

ENV PHX_HOST=localhost
ENV PORT=4657

EXPOSE 4657

CMD ["bin/synapsis", "start"]
