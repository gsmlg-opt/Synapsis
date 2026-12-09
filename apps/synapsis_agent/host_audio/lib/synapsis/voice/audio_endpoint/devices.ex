defmodule Synapsis.Voice.AudioEndpoint.Devices do
  @moduledoc false

  def list, do: Membrane.PortAudio.list_devices()

  def inventory(devices) do
    {:ok, hostname} = :inet.gethostname()

    %{
      "host" => to_string(hostname),
      "platform" => if(:os.type() == {:unix, :darwin}, do: "macos", else: "linux"),
      "inputs" => choices(devices, :input),
      "outputs" => choices(devices, :output),
      "default_input" => default_id(devices, :input),
      "default_output" => default_id(devices, :output),
      "sample_rate" => 24_000,
      "echo_cancellation" => "speexdsp"
    }
  end

  def resolve(devices, direction, selection) do
    available = directional(devices, direction)

    case selection do
      nil when available != [] ->
        {:ok, :default, default_id(devices, direction)}

      name when is_binary(name) ->
        case Enum.filter(available, &(&1.name == name or public_id(&1) == name)) do
          [device] -> {:ok, Map.take(device, [:name, :id]), public_id(device)}
          _ -> unavailable(direction)
        end

      _ ->
        unavailable(direction)
    end
  end

  defp unavailable(:input), do: {:error, :input_device_unavailable}
  defp unavailable(:output), do: {:error, :output_device_unavailable}

  defp directional(devices, :input), do: Enum.filter(devices, &(&1.max_input_channels > 0))
  defp directional(devices, :output), do: Enum.filter(devices, &(&1.max_output_channels > 0))

  # The plugin exposes transient indices and display names. Only advertise names
  # that can be pinned unambiguously across restarts and device reordering.
  defp choices(devices, direction) do
    available = directional(devices, direction)
    counts = Enum.frequencies_by(available, & &1.name)

    for device <- available, counts[device.name] == 1 do
      %{"id" => public_id(device), "label" => device.name, "volume" => nil}
    end
  end

  defp default_id(devices, direction) do
    available = directional(devices, direction)

    with %{name: name} = device <- Enum.find(available, &(&1.default_device == direction)),
         true <- Enum.count(available, &(&1.name == name)) == 1 do
      public_id(device)
    else
      _ -> nil
    end
  end

  defp public_id(device) do
    "portaudio:" <> Base.url_encode64(:crypto.hash(:sha256, device.name), padding: false)
  end
end
