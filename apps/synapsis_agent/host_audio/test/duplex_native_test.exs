defmodule Synapsis.Voice.AudioEndpoint.DuplexNativeTest do
  use ExUnit.Case, async: true

  alias Membrane.Buffer
  alias Synapsis.Voice.AudioEndpoint.Duplex

  test "a mid-item DAC cutoff survives flush and old-generation buffers are discarded" do
    port = Port.open({:spawn_executable, System.find_executable("cat")}, [:binary, {:packet, 4}])
    on_exit(fn -> if Port.info(port), do: Port.close(port) end)
    {[], state} = Duplex.handle_init(%{}, %{})
    state = %{state | port: port}

    make_buffer = fn item ->
      %Buffer{
        payload: :binary.copy(<<0, 0>>, 240),
        metadata: %{generation: 0, response_id: "reply", item_id: item, content_index: 0}
      }
    end

    {[], state} = Duplex.handle_buffer(:input, make_buffer.("first"), %{}, state)
    {[], state} = Duplex.handle_buffer(:input, make_buffer.("next"), %{}, state)
    ref = make_ref()
    {[], state} = Duplex.handle_parent_notification({:stop_playback, ref, 1}, %{}, state)
    {actions, state} = Duplex.handle_info({port, {:data, <<"P", 360::64>>}}, %{}, state)

    assert {:cursor, 0, %{"item_id" => "next", "played_samples" => 120} = cursor} =
             Keyword.fetch!(actions, :notify_parent)

    {actions, state} = Duplex.handle_info({port, {:data, <<"S", 360::64>>}}, %{}, state)
    assert {:playback_stopped, ^ref, 0, ^cursor} = Keyword.fetch!(actions, :notify_parent)
    assert state.generation == 1 and state.confirmed == 0

    assert {[demand: {:input, _refund}], ^state} =
             Duplex.handle_buffer(:input, make_buffer.("stale"), %{}, state)

    assert_receive {^port, {:data, <<"P", _pcm::binary>>}}
    assert_receive {^port, {:data, <<"P", _pcm::binary>>}}
    assert_receive {^port, {:data, "S"}}
  end

  @tag :tmp_dir
  test "native DAC timing, resampling and echo cancellation without opening hardware", %{
    tmp_dir: temp
  } do
    source = Path.expand("voice_duplex_offline.cpp", __DIR__)
    binary = Path.join(temp, "duplex_test")
    worker = Application.app_dir(:synapsis_host_audio, "priv/voice/voice_duplex")

    script = ~S"""
    set -eu
    ulimit -c 0
    flags=$(pkg-config --cflags --libs portaudio-2.0 speexdsp)
    "${CXX:-c++}" -std=c++17 -O2 "$1" -o "$2" $flags
    printf '' | "$2" watch-owner
    "$2" closed-output "$3"
    exec "$2"
    """

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :nouse_stdio,
        :exit_status,
        args: ["-c", script, "duplex-test", source, binary, worker]
      ])

    try do
      assert_receive {^port, {:exit_status, status}}, 45_000
      assert status == 0
    after
      if Port.info(port), do: Port.close(port)
      File.rm(binary)
    end
  end
end
