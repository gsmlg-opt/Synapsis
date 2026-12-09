defmodule Synapsis.Voice.AudioEndpoint.DevicesTest do
  use ExUnit.Case, async: true
  alias Synapsis.Voice.AudioEndpoint.Devices

  test "pinned devices follow a unique name when PortAudio reorders endpoints" do
    mic = device(2, "USB Mic", 1, 0, :input)
    speakers = device(1, "Speakers", 0, 2, :output)
    inventory = Devices.inventory([mic, speakers])
    assert [%{"id" => id, "label" => "USB Mic"}] = inventory["inputs"]
    assert inventory["default_input"] == id
    assert {:ok, %{id: 2}, ^id} = Devices.resolve([mic], :input, "USB Mic")
    assert {:ok, %{id: 5}, ^id} = Devices.resolve([speakers, %{mic | id: 5}], :input, id)
    assert {:error, :input_device_unavailable} = Devices.resolve([speakers], :input, id)
    assert {:error, :output_device_unavailable} = Devices.resolve([speakers], :output, "old.uid")
  end

  test "duplicate names are ambiguous only within the same direction" do
    mic = device(0, "USB", 1, 0, :input)
    other = device(1, "USB", 1, 2, :output)
    devices = [mic, other]
    assert %{"inputs" => [], "outputs" => [%{"id" => id}]} = Devices.inventory(devices)
    assert {:error, :input_device_unavailable} = Devices.resolve(devices, :input, id)
    assert {:ok, %{id: 1}, ^id} = Devices.resolve(devices, :output, id)
    assert {:ok, :default, nil} = Devices.resolve(devices, :input, nil)
  end

  test "system defaults are delegated to PortAudio even on duplex hardware" do
    devices = [device(0, "Headset", 1, 2, :input)]
    assert {:ok, :default, "portaudio:" <> _} = Devices.resolve(devices, :input, nil)
    assert {:ok, :default, nil} = Devices.resolve(devices, :output, nil)
    assert {:error, :output_device_unavailable} = Devices.resolve([], :output, nil)
  end

  defp device(id, name, inputs, outputs, default) do
    %{
      id: id,
      name: name,
      max_input_channels: inputs,
      max_output_channels: outputs,
      default_device: default
    }
  end
end
