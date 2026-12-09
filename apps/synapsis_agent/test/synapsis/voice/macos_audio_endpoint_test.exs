defmodule Synapsis.Voice.MacOSAudioEndpointTest do
  use ExUnit.Case, async: false

  alias Synapsis.Voice.AudioEndpoint.Host

  if :os.type() != {:unix, :darwin} do
    @moduletag skip: "requires CoreAudio on macOS"
  end

  test "enumerates host devices and identifies defaults in the corresponding direction" do
    assert {:ok,
            %{
              "inputs" => inputs,
              "outputs" => outputs,
              "default_input" => default_input,
              "default_output" => default_output
            }} = Host.devices()

    for {devices, default} <- [{inputs, default_input}, {outputs, default_output}] do
      assert is_list(devices)

      ids =
        Enum.map(devices, fn %{"id" => id, "label" => label} ->
          assert is_binary(id) and id != ""
          assert is_binary(label) and label != ""
          id
        end)

      assert is_nil(default) or default in ids
    end
  end

  test "testing a disconnected speaker reports the stale selection" do
    assert {:error, "output_device_unavailable"} =
             Host.test_device("speaker", "synapsis-test-missing-#{Ecto.UUID.generate()}", nil)
  end

  # Full call startup passes through the app's real macOS microphone consent.
  @tag :functional
  test "opening a call reports a disconnected microphone to its owner" do
    missing = "synapsis-test-missing-#{Ecto.UUID.generate()}"
    assert {:ok, pid} = Host.start_link(owner: self(), generation: 7, input_device: missing)
    ref = Process.monitor(pid)

    assert_receive {:audio_endpoint, 7, {:error, "input_device_unavailable"}}, 10_000
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000
  end
end
