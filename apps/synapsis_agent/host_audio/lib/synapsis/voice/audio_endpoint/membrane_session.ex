defmodule Synapsis.Voice.AudioEndpoint.MembraneSession do
  @moduledoc false
  use Membrane.Pipeline

  alias Membrane.PortAudio
  alias Synapsis.Voice.AudioEndpoint.{Duplex, MembraneCaptureSink, MembranePlaybackSource}

  @rate 24_000
  @frame_bytes 960
  @maximum_pending 2 * @rate * 45
  @operation_timeout 4_000
  @tone_samples div(@rate * 35, 100)

  def start(owner, opts) do
    mode = Keyword.get(opts, :mode, :call)
    input = Keyword.get(opts, :input_id, :default)
    output = Keyword.get(opts, :output_id, :default)

    hardware =
      case mode do
        :microphone ->
          %PortAudio.Source{
            device_id: portaudio_id(input),
            sample_format: :s16le,
            portaudio_buffer_size: 480,
            latency: :low
          }

        mode when mode in [:speaker, :call] ->
          %Duplex{mode: mode, input_id: input, output_id: output}
      end

    Membrane.Pipeline.start(__MODULE__, {owner, mode, hardware, opts})
  end

  defp portaudio_id(%{id: index}), do: index
  defp portaudio_id(index), do: index

  def command(pid, command) do
    Membrane.Pipeline.call(pid, command, @operation_timeout)
  catch
    :exit, {:timeout, _} -> {:error, :audio_operation_timeout}
    :exit, _reason -> {:error, :endpoint_closed}
  end

  def close(pid), do: Membrane.Pipeline.terminate(pid, timeout: @operation_timeout, force?: true)

  def test_device(kind, device, volume) when kind in ["microphone", "speaker"] do
    {mode, opts} =
      case kind do
        "microphone" -> {:microphone, [input_id: device, input_volume: volume]}
        "speaker" -> {:speaker, [output_id: device, output_volume: volume]}
      end

    with {:ok, _supervisor, pid} <- start(self(), [mode: mode] ++ opts) do
      monitor = Process.monitor(pid)

      try do
        # Allow first-use microphone consent; speaker tests need only device setup and playback.
        deadline =
          System.monotonic_time(:millisecond) + if(mode == :microphone, do: 58_000, else: 10_000)

        await_test(pid, monitor, mode, deadline)
      after
        close(pid)
        Process.demonitor(monitor, [:flush])
      end
    end
  end

  defp await_test(pid, monitor, mode, deadline) do
    receive do
      {:membrane_audio, ^pid, {:ready, _info}} when mode == :speaker ->
        tag = %{response_id: "device-test", item_id: "tone", content_index: 0}

        with :ok <- command(pid, {:play, test_tone(), tag}),
             do: await_test(pid, monitor, mode, deadline)

      {:membrane_audio, ^pid, {:cursor, %{"accurate" => true, "played_samples" => count}}}
      when mode == :speaker and count >= @tone_samples ->
        {:ok, %{}}

      {:membrane_audio, ^pid, {:test_result, result}} ->
        {:ok, result}

      {:membrane_audio, ^pid, {:error, reason}} ->
        {:error, reason}

      {:membrane_audio, ^pid, _other} ->
        await_test(pid, monitor, mode, deadline)

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        {:error, :audio_test_failed}
    after
      max(0, deadline - System.monotonic_time(:millisecond)) -> {:error, :audio_test_timeout}
    end
  end

  defp test_tone do
    for i <- 0..(@tone_samples - 1), into: <<>> do
      envelope = min(1, min(i, @tone_samples - 1 - i) / (@rate * 0.03))
      level = round(32_767 * 0.08 * envelope * :math.sin(2 * :math.pi() * 440 * i / @rate))
      <<level::little-signed-16>>
    end
  end

  @impl true
  def handle_init(_ctx, {owner, mode, hardware, opts}) do
    capture = %MembraneCaptureSink{mode: mode, volume: opts[:input_volume]}

    spec =
      case mode do
        :microphone ->
          child(:hardware, hardware) |> child(:capture, capture)

        _ ->
          child(:playback, MembranePlaybackSource)
          |> via_in(:input, target_queue_size: 960)
          |> child(:hardware, hardware)
          |> child(:capture, capture)
      end

    state = %{
      owner: owner,
      owner_ref: Process.monitor(owner),
      mode: mode,
      ready: false,
      muted: opts[:muted] == true,
      input_volume: opts[:input_volume],
      output_volume: opts[:output_volume],
      capture_tail: <<>>,
      generation: 0,
      pending: 0,
      cursor: nil,
      stopping: nil
    }

    {[spec: {spec, group: :audio, crash_group_mode: :temporary}], state}
  end

  @impl true
  def handle_call(_command, _ctx, %{ready: false} = state),
    do: {[reply: {:error, :endpoint_not_ready}], state}

  def handle_call(
        {:play, pcm, %{response_id: response, item_id: item, content_index: index} = metadata},
        _ctx,
        %{stopping: nil, mode: mode} = state
      )
      when mode in [:speaker, :call] and is_binary(pcm) and byte_size(pcm) in 2..96_000 and
             rem(byte_size(pcm), 2) == 0 and is_binary(response) and response != "" and
             is_binary(item) and item != "" and is_integer(index) and index >= 0 do
    if state.pending + byte_size(pcm) <= @maximum_pending do
      buffer = gain(pcm, state.output_volume)

      enqueue =
        {:enqueue, buffer, Map.put(metadata, :generation, state.generation), state.pending == 0}

      {[notify_child: {:playback, enqueue}, reply: :ok],
       %{state | pending: state.pending + byte_size(pcm)}}
    else
      {[reply: {:error, :playback_queue_overflow}], state}
    end
  end

  def handle_call({:play, _pcm, _metadata}, _ctx, state),
    do: {[reply: {:error, :invalid_audio}], state}

  def handle_call({:mute, muted}, _ctx, state) when is_boolean(muted) do
    {[reply: {:ok, %{"muted" => muted}}], %{state | muted: muted, capture_tail: <<>>}}
  end

  def handle_call(:cursor, _ctx, state), do: {[reply: {:ok, state.cursor}], state}

  def handle_call(:stop_playback, %{from: from}, %{stopping: nil, mode: mode} = state)
      when mode in [:call, :speaker] do
    ref = make_ref()
    generation = state.generation + 1
    stop = {:stop_playback, ref, generation}

    {[notify_child: {:playback, :flush}, notify_child: {:hardware, stop}],
     %{state | generation: generation, stopping: {ref, from}, pending: 0, cursor: nil}}
  end

  def handle_call(_command, _ctx, state),
    do: {[reply: {:error, :audio_operation_unavailable}], state}

  @impl true
  def handle_child_notification(:hardware_ready, _child, _ctx, state) do
    info = %{
      "sample_rate" => @rate,
      "echo_cancellation" => if(state.mode == :call, do: "speexdsp", else: nil),
      "volumes" => %{"microphone" => state.input_volume, "speaker" => state.output_volume}
    }

    notify(state, {:ready, info})
    {[], %{state | ready: true}}
  end

  def handle_child_notification(
        {:capture, pcm},
        :capture,
        _ctx,
        %{ready: true, muted: false} = state
      ) do
    case Process.info(state.owner, :message_queue_len) do
      {:message_queue_len, count} when count < 200 ->
        tail = capture_frames(state.capture_tail <> gain(pcm, state.input_volume), state)
        {[], %{state | capture_tail: tail}}

      _other ->
        fail(state, :capture_consumer_overflow)
    end
  end

  def handle_child_notification({:capture, _pcm}, :capture, _ctx, state), do: {[], state}

  def handle_child_notification(
        {:played, generation, bytes},
        :hardware,
        _ctx,
        %{generation: generation} = state
      ) do
    {[], %{state | pending: max(0, state.pending - bytes)}}
  end

  def handle_child_notification(
        {:cursor, generation, cursor},
        :hardware,
        _ctx,
        %{generation: generation} = state
      ) do
    notify(state, {:cursor, cursor})
    {[], %{state | cursor: cursor}}
  end

  def handle_child_notification(
        {:playback_stopped, ref, old_generation, cursor},
        :hardware,
        _ctx,
        %{generation: generation, stopping: {ref, from}} = state
      )
      when old_generation + 1 == generation do
    {[reply_to: {from, {:ok, cursor}}], %{state | stopping: nil}}
  end

  def handle_child_notification({:test_result, result}, :capture, _ctx, state) do
    notify(state, {:test_result, result})
    {[], state}
  end

  def handle_child_notification({:error, reason}, _child, _ctx, state), do: fail(state, reason)
  def handle_child_notification(_stale, _child, _ctx, state), do: {[], state}

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, _ctx, %{owner_ref: ref} = state),
    do: {[terminate: :normal], state}

  @impl true
  def handle_crash_group_down(:audio, _ctx, state), do: fail(state, :audio_device_unavailable)

  defp fail(state, reason) do
    notify(state, {:error, reason})
    {[terminate: :normal], state}
  end

  defp capture_frames(<<frame::binary-size(@frame_bytes), rest::binary>>, state) do
    notify(state, {:capture, frame})
    capture_frames(rest, state)
  end

  defp capture_frames(tail, _state), do: tail

  defp gain(pcm, level) when level in [nil, 100], do: pcm

  defp gain(pcm, level) do
    for <<sample::little-signed-16 <- pcm>>, into: <<>> do
      value = div(sample * level, 100) |> max(-32_768) |> min(32_767)
      <<value::little-signed-16>>
    end
  end

  defp notify(state, event), do: send(state.owner, {:membrane_audio, self(), event})
end
