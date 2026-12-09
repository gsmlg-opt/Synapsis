defmodule Synapsis.Voice.AudioEndpoint.MembraneSessionTest do
  use ExUnit.Case, async: true

  alias Membrane.{Buffer, RawAudio}
  alias Synapsis.Voice.AudioEndpoint.{MembraneCaptureSink, MembraneSession}

  defmodule Hardware do
    use Membrane.Endpoint

    def_options(controller: [spec: pid()], demand?: [spec: boolean(), default: true])
    def_input_pad(:input, flow_control: :manual, demand_unit: :bytes, accepted_format: RawAudio)
    def_output_pad(:output, flow_control: :push, accepted_format: RawAudio)

    @impl true
    def handle_init(_ctx, opts),
      do: {[], %{controller: opts.controller, demand?: opts.demand?, cursor: nil, generation: 0}}

    @impl true
    def handle_stream_format(:input, format, _ctx, state) do
      send(state.controller, {:hardware, self()})
      demand = if state.demand?, do: [demand: {:input, 960}], else: []
      {[stream_format: {:output, format}, notify_parent: :hardware_ready] ++ demand, state}
    end

    @impl true
    def handle_buffer(:input, buffer, _ctx, state) do
      send(state.controller, {:playback, buffer})
      {[demand: {:input, 960}], state}
    end

    @impl true
    def handle_info({:mic, payload}, _ctx, state),
      do: {[buffer: {:output, %Buffer{payload: payload}}], state}

    def handle_info({:played, generation, count, cursor}, _ctx, state) do
      actions = [
        notify_parent: {:played, generation, count},
        notify_parent: {:cursor, generation, cursor}
      ]

      {actions, %{state | cursor: cursor}}
    end

    @impl true
    def handle_parent_notification({:stop_playback, ref, generation}, _ctx, state) do
      notification = {:playback_stopped, ref, state.generation, state.cursor}
      {[notify_parent: notification], %{state | cursor: nil, generation: generation}}
    end
  end

  @identity %{response_id: "response", item_id: "item", content_index: 0}

  defp start_pipeline(opts, demand? \\ true) do
    hardware = %Hardware{controller: self(), demand?: demand?}

    assert {:ok, _sup, pid} =
             Membrane.Pipeline.start(MembraneSession, {self(), :call, hardware, opts})

    on_exit(fn -> if Process.alive?(pid), do: MembraneSession.close(pid) end)
    assert_receive {:hardware, device}, 2_000
    assert_receive {:membrane_audio, ^pid, {:ready, _info}}, 2_000
    {pid, device}
  end

  test "device PCM is framed, clipped and muted independently from playback" do
    {pid, device} = start_pipeline(input_volume: 150)
    send(device, {:mic, :binary.copy(<<24_000::little-signed-16>>, 720)})
    frame = :binary.copy(<<32_767::little-signed-16>>, 480)
    assert_receive {:membrane_audio, ^pid, {:capture, ^frame}}

    assert {:ok, %{"muted" => true}} = MembraneSession.command(pid, {:mute, true})
    send(device, {:mic, frame})
    refute_receive {:membrane_audio, ^pid, {:capture, _}}

    assert {:ok, %{"muted" => false}} = MembraneSession.command(pid, {:mute, false})
    zeros = :binary.copy(<<0, 0>>, 480)
    send(device, {:mic, zeros})
    assert_receive {:membrane_audio, ^pid, {:capture, ^zeros}}
  end

  test "stopping playback returns the confirmed device cursor and drops old confirmations" do
    {pid, device} = start_pipeline(output_volume: 50)
    pcm = :binary.copy(<<2_000::little-signed-16>>, 600)
    assert :ok = MembraneSession.command(pid, {:play, pcm, @identity})
    assert_receive {:playback, %Buffer{payload: first, metadata: metadata}}, 1_000
    assert first == :binary.copy(<<1_000::little-signed-16>>, 480)
    assert metadata == Map.put(@identity, :generation, 0)
    assert_receive {:playback, %Buffer{payload: last}}
    assert byte_size(last) == 240

    assert {:ok, nil} = MembraneSession.command(pid, :cursor)
    cursor = %{"item_id" => "item", "played_samples" => 480, "accurate" => true}
    send(device, {:played, 0, 960, cursor})
    assert_receive {:membrane_audio, ^pid, {:cursor, ^cursor}}
    assert {:ok, ^cursor} = MembraneSession.command(pid, :stop_playback)
    send(device, {:played, 0, 240, cursor})
    refute_receive {:membrane_audio, ^pid, {:cursor, _}}
    assert {:ok, nil} = MembraneSession.command(pid, :cursor)
  end

  test "the bounded playback queue includes PCM waiting for device demand" do
    {pid, _device} = start_pipeline([], false)
    chunk = :binary.copy(<<0, 0>>, 36_000)
    for _ <- 1..30, do: assert(:ok == MembraneSession.command(pid, {:play, chunk, @identity}))

    assert {:error, :playback_queue_overflow} =
             MembraneSession.command(pid, {:play, <<0, 0>>, @identity})

    assert {:ok, nil} = MembraneSession.command(pid, :stop_playback)
    assert :ok = MembraneSession.command(pid, {:play, <<0, 0>>, @identity})
  end

  test "the session releases its Membrane children when its owner exits" do
    owner =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    hardware = %Hardware{controller: self()}

    assert {:ok, _sup, pid} =
             Membrane.Pipeline.start(MembraneSession, {owner, :call, hardware, []})

    assert_receive {:hardware, device}, 2_000
    session_ref = Process.monitor(pid)
    device_ref = Process.monitor(device)

    send(owner, :stop)
    assert_receive {:DOWN, ^session_ref, :process, ^pid, :normal}, 2_000
    assert_receive {:DOWN, ^device_ref, :process, ^device, _reason}, 2_000
  end

  test "microphone preview measures two seconds at the device's negotiated rate and channel count" do
    opts = %MembraneCaptureSink{mode: :microphone, volume: 50}
    {[], state} = MembraneCaptureSink.handle_init(%{}, opts)
    format = %RawAudio{channels: 2, sample_rate: 44_100, sample_format: :s16le}

    {[notify_parent: :hardware_ready], state} =
      MembraneCaptureSink.handle_stream_format(:input, format, %{}, state)

    pcm =
      :binary.copy(<<-16_384::little-signed-16>>, 2 * 44_100 * 2) <> <<32_767::little-signed-16>>

    assert {[notify_parent: {:test_result, %{"peak" => 25}}], state} =
             MembraneCaptureSink.handle_buffer(:input, %Buffer{payload: pcm}, %{}, state)

    assert {[], _state} =
             MembraneCaptureSink.handle_buffer(:input, %Buffer{payload: pcm}, %{}, state)
  end
end
