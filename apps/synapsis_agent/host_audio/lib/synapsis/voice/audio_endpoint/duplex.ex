defmodule Synapsis.Voice.AudioEndpoint.Duplex do
  @moduledoc """
  A Membrane hardware endpoint for both playback and capture. PortAudio's
  full-duplex callback provides the speaker reference for SpeexDSP and the
  DAC clock used to confirm playback of each labelled input buffer.
  """
  use Membrane.Endpoint

  alias Membrane.{Buffer, RawAudio}

  @format %RawAudio{channels: 1, sample_rate: 24_000, sample_format: :s16le}
  @window 19_200

  def_input_pad(:input, flow_control: :manual, demand_unit: :bytes, accepted_format: @format)
  def_output_pad(:output, flow_control: :push, accepted_format: @format)

  def_options(
    mode: [spec: :call | :speaker, default: :call],
    input_id: [spec: :default | integer() | map(), default: :default],
    output_id: [spec: :default | integer() | map(), default: :default]
  )

  @impl true
  def handle_init(_ctx, options) do
    {[],
     %{
       options: options,
       port: nil,
       generation: 0,
       flushing: nil,
       submitted: 0,
       confirmed: 0,
       last_cursor: nil,
       segments: :queue.new(),
       last_item: nil,
       item_start: 0
     }}
  end

  @impl true
  def handle_playing(_ctx, %{options: options} = state) do
    executable = Application.app_dir(:synapsis_host_audio, "priv/voice/voice_duplex")

    args = [
      Atom.to_string(options.mode),
      device_name(options.input_id),
      device_name(options.output_id)
    ]

    port =
      Port.open({:spawn_executable, executable}, [:binary, {:packet, 4}, :exit_status, args: args])

    {[stream_format: {:output, @format}], %{state | port: port}}
  end

  defp device_name(:default), do: ""
  defp device_name(%{name: name}) when is_binary(name), do: name

  defp device_name(id) when is_integer(id) do
    case Enum.find(Membrane.PortAudio.list_devices(), &(&1.id == id)) do
      %{name: name} -> name
      nil -> raise "The selected PortAudio device is no longer available"
    end
  end

  @impl true
  def handle_stream_format(:input, _format, _ctx, state), do: {[], state}

  @impl true
  def handle_buffer(:input, %Buffer{payload: pcm, metadata: meta}, _ctx, state) do
    if state.flushing || state.generation != meta.generation do
      {[demand: {:input, &(&1 + byte_size(pcm))}], state}
    else
      if Port.command(state.port, ["P", pcm], [:nosuspend]) do
        identity = Map.take(meta, [:response_id, :item_id, :content_index])
        start = if state.last_item == identity, do: state.item_start, else: state.submitted
        ending = state.submitted + div(byte_size(pcm), 2)
        segments = :queue.in({ending, start, identity}, state.segments)

        {[],
         %{state | submitted: ending, segments: segments, last_item: identity, item_start: start}}
      else
        {[notify_parent: {:error, :helper_backpressure}], state}
      end
    end
  end

  @impl true
  def handle_parent_notification({:stop_playback, ref, next_generation}, _ctx, state) do
    if Port.command(state.port, "S", [:nosuspend]) do
      {[], %{state | flushing: {ref, next_generation}}}
    else
      {[notify_parent: {:error, :helper_backpressure}], state}
    end
  end

  @impl true
  def handle_info({port, {:data, "R"}}, _ctx, %{port: port} = state) do
    {[notify_parent: :hardware_ready, demand: {:input, @window}], state}
  end

  def handle_info({port, {:data, <<"C", pcm::binary>>}}, _ctx, %{port: port} = state) do
    {[buffer: {:output, %Buffer{payload: pcm}}], state}
  end

  def handle_info({port, {:data, <<"P", samples::64>>}}, _ctx, %{port: port} = state)
      when samples > state.confirmed and samples <= state.submitted do
    count = (samples - state.confirmed) * 2
    {cursor, segments} = advance(state.segments, samples)

    {[
       notify_parent: {:cursor, state.generation, cursor},
       notify_parent: {:played, state.generation, count},
       demand: {:input, &(&1 + count)}
     ], %{state | confirmed: samples, last_cursor: cursor, segments: segments}}
  end

  def handle_info(
        {port, {:data, <<"S", samples::64>>}},
        _ctx,
        %{port: port, flushing: {ref, next}, confirmed: samples} = state
      ) do
    refund = (state.submitted - samples) * 2
    actions = [notify_parent: {:playback_stopped, ref, state.generation, state.last_cursor}]
    actions = if refund > 0, do: actions ++ [demand: {:input, &(&1 + refund)}], else: actions

    {actions,
     %{
       state
       | generation: next,
         flushing: nil,
         submitted: 0,
         confirmed: 0,
         last_cursor: nil,
         segments: :queue.new(),
         last_item: nil,
         item_start: 0
     }}
  end

  def handle_info({port, {:data, <<"E", reason::binary>>}}, _ctx, %{port: port} = state),
    do: {[notify_parent: {:error, String.slice(reason, 0, 128)}], state}

  def handle_info({port, {:exit_status, _status}}, _ctx, %{port: port} = state),
    do: {[notify_parent: {:error, :audio_stream_unavailable}], %{state | port: nil}}

  def handle_info({port, {:data, _invalid}}, _ctx, %{port: port} = state),
    do: {[notify_parent: {:error, :invalid_helper_event}], state}

  defp advance(queue, samples) do
    {{:value, {ending, start, identity}}, rest} = :queue.out(queue)

    if samples > ending do
      advance(rest, samples)
    else
      played = samples - start

      cursor = %{
        "response_id" => identity.response_id,
        "item_id" => identity.item_id,
        "content_index" => identity.content_index,
        "played_samples" => played,
        "audio_end_ms" => div(played * 1000, 24_000),
        "accurate" => true
      }

      {cursor, if(samples == ending, do: rest, else: queue)}
    end
  end
end
