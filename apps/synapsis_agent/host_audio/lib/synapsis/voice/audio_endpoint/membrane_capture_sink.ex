defmodule Synapsis.Voice.AudioEndpoint.MembraneCaptureSink do
  @moduledoc false
  use Membrane.Sink

  alias Membrane.{Buffer, RawAudio}

  def_options(
    mode: [spec: :call | :speaker | :microphone],
    volume: [spec: non_neg_integer() | nil, default: nil]
  )

  def_input_pad(:input, flow_control: :push, accepted_format: %RawAudio{sample_format: :s16le})

  @impl true
  def handle_init(_ctx, opts) do
    {[], %{mode: opts.mode, volume: opts.volume, remaining: 0, peak: 0}}
  end

  @impl true
  def handle_stream_format(:input, format, _ctx, %{mode: :microphone} = state) do
    # A standalone level test can measure the input directly at its native rate.
    samples = 2 * format.sample_rate * format.channels
    {[notify_parent: :hardware_ready], %{state | remaining: samples, peak: 0}}
  end

  def handle_stream_format(:input, %RawAudio{sample_rate: 24_000, channels: 1}, _ctx, state),
    do: {[], state}

  @impl true
  def handle_buffer(:input, _buffer, _ctx, %{mode: :microphone, remaining: 0} = state),
    do: {[], state}

  def handle_buffer(:input, %Buffer{payload: pcm}, _ctx, %{mode: :microphone} = state) do
    count = min(div(byte_size(pcm), 2), state.remaining)
    measured = binary_part(pcm, 0, count * 2)

    peak =
      for <<sample::little-signed-16 <- measured>>, reduce: state.peak do
        peak -> max(peak, abs(sample))
      end

    remaining = state.remaining - count

    actions =
      if remaining == 0 do
        percent = min(100, round(peak * (state.volume || 100) / 32_768))
        [notify_parent: {:test_result, %{"peak" => percent}}]
      else
        []
      end

    {actions, %{state | remaining: remaining, peak: peak}}
  end

  def handle_buffer(:input, %Buffer{payload: pcm}, _ctx, %{mode: :call} = state),
    do: {[notify_parent: {:capture, pcm}], state}

  def handle_buffer(:input, _buffer, _ctx, state), do: {[], state}
end
