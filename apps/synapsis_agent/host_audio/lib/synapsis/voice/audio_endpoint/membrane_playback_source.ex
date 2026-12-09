defmodule Synapsis.Voice.AudioEndpoint.MembranePlaybackSource do
  @moduledoc false
  use Membrane.Source

  alias Membrane.{Buffer, RawAudio}

  # Host.play/3 admits a bounded total including buffers already at the sound card.
  # Pull PCM only when the hardware has space. A short pre-roll absorbs stream jitter.
  @preroll_ms 360
  @preroll_bytes div(24_000 * 2 * @preroll_ms, 1_000)
  @frame_bytes 960

  def_output_pad(:output,
    flow_control: :manual,
    demand_unit: :bytes,
    accepted_format: %RawAudio{channels: 1, sample_rate: 24_000, sample_format: :s16le}
  )

  @impl true
  def handle_init(_ctx, _opts), do: {[], %{queue: :queue.new(), bytes: 0, timer: nil}}

  @impl true
  def handle_playing(_ctx, state) do
    format = %RawAudio{channels: 1, sample_rate: 24_000, sample_format: :s16le}
    {[stream_format: {:output, format}], state}
  end

  @impl true
  def handle_parent_notification({:enqueue, pcm, metadata, new_burst?}, _ctx, state) do
    state = %{
      state
      | queue: :queue.in({pcm, metadata}, state.queue),
        bytes: state.bytes + byte_size(pcm)
    }

    cond do
      state.bytes >= @preroll_bytes ->
        {[redemand: :output], cancel_preroll(state)}

      new_burst? and is_nil(state.timer) ->
        ref = :erlang.start_timer(@preroll_ms, self(), :preroll)
        {[], %{state | timer: ref}}

      is_nil(state.timer) ->
        {[redemand: :output], state}

      true ->
        {[], state}
    end
  end

  def handle_parent_notification(:flush, _ctx, state) do
    {[], %{cancel_preroll(state) | queue: :queue.new(), bytes: 0}}
  end

  @impl true
  def handle_info({:timeout, ref, :preroll}, _ctx, %{timer: ref} = state) do
    {[redemand: :output], %{state | timer: nil}}
  end

  def handle_info({:timeout, _ref, :preroll}, _ctx, state), do: {[], state}

  @impl true
  def handle_demand(:output, size, :bytes, _ctx, %{timer: nil, bytes: bytes} = state)
      when bytes > 0 and size >= 2 do
    {{:value, {pcm, metadata}}, queue} = :queue.out(state.queue)
    count = min(byte_size(pcm), min(@frame_bytes, size - rem(size, 2)))
    <<payload::binary-size(^count), rest::binary>> = pcm
    queue = if rest == <<>>, do: queue, else: :queue.in_r({rest, metadata}, queue)

    {[buffer: {:output, %Buffer{payload: payload, metadata: metadata}}, redemand: :output],
     %{state | queue: queue, bytes: bytes - count}}
  end

  def handle_demand(:output, _size, :bytes, _ctx, state), do: {[], state}

  defp cancel_preroll(%{timer: nil} = state), do: state

  defp cancel_preroll(state) do
    :erlang.cancel_timer(state.timer)
    %{state | timer: nil}
  end
end
