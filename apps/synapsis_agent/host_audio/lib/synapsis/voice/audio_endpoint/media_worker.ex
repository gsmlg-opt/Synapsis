defmodule Synapsis.Voice.AudioEndpoint.MediaWorker do
  @moduledoc false
  alias Synapsis.Voice.AudioEndpoint.{Devices, MembraneSession}

  def run do
    port = Port.open({:fd, 0, 1}, [:binary, {:packet, 4}, :eof])

    try do
      {:ok, _} = Application.ensure_all_started(:synapsis_host_audio)

      receive do
        {^port, {:data, data}} ->
          with {:ok, request} <- JSON.decode(data),
               :ok <- open(port, request, Devices.list()) do
            :ok
          else
            {:error, reason} -> error(port, reason)
          end

        {^port, :eof} ->
          :ok
      after
        10_000 -> error(port, :missing_command)
      end
    rescue
      _ -> error(port, :audio_service_unavailable)
    catch
      :exit, _reason -> error(port, :audio_service_unavailable)
    after
      if Port.info(port), do: Port.close(port)
    end
  end

  defp open(port, %{"command" => "devices", "id" => id}, devices),
    do: reply(port, id, Devices.inventory(devices))

  defp open(port, %{"command" => "test_device", "kind" => kind, "id" => id} = request, devices)
       when kind in ["microphone", "speaker"] do
    direction = if kind == "microphone", do: :input, else: :output

    with {:ok, device, _} <- Devices.resolve(devices, direction, request["device_id"]) do
      # The endpoint may disappear while a device is opening. The pipeline
      # monitors the tester and releases its hardware when the parent Port closes.
      owner = self()

      {tester, monitor} =
        spawn_monitor(fn ->
          send(owner, {self(), MembraneSession.test_device(kind, device, request["volume"])})
        end)

      try do
        receive do
          {^tester, {:ok, result}} -> reply(port, id, result)
          {^tester, {:error, reason}} -> {:error, reason}
          {:DOWN, ^monitor, :process, ^tester, _} -> {:error, :audio_test_failed}
          {^port, :eof} -> :ok
        end
      after
        Process.exit(tester, :kill)
        Process.demonitor(monitor, [:flush])
      end
    end
  end

  defp open(port, %{"command" => "start"} = request, devices) do
    with {:ok, input, input_id} <- Devices.resolve(devices, :input, request["input_device"]),
         {:ok, output, output_id} <- Devices.resolve(devices, :output, request["output_device"]),
         {:ok, _sup, pid} <-
           MembraneSession.start(self(),
             input_id: input,
             output_id: output,
             muted: request["muted"],
             input_volume: request["input_volume"],
             output_volume: request["output_volume"]
           ) do
      ref = Process.monitor(pid)

      try do
        info =
          Map.merge(Devices.inventory(devices), %{
            "input_device" => input_id,
            "output_device" => output_id
          })

        loop(port, pid, ref, info)
      after
        MembraneSession.close(pid)
        Process.demonitor(ref, [:flush])
      end
    end
  end

  defp open(_port, _command, _devices), do: {:error, :invalid_command}

  defp loop(port, pid, ref, info) do
    result =
      receive do
        {^port, :eof} ->
          :close

        {^port, {:data, data}} ->
          with {:ok, request} <- JSON.decode(data), do: command(port, pid, request)

        {:membrane_audio, ^pid, {:ready, format}} ->
          emit(port, %{event: "ready", info: Map.merge(info, format)})

        {:membrane_audio, ^pid, {:capture, pcm}} ->
          emit(port, %{event: "capture", pcm: Base.encode64(pcm)})

        {:membrane_audio, ^pid, {:cursor, cursor}} ->
          emit(port, %{event: "cursor", cursor: cursor})

        {:membrane_audio, ^pid, {:error, reason}} ->
          {:error, reason}

        {:DOWN, ^ref, :process, ^pid, _reason} ->
          {:error, :audio_device_unavailable}
      end

    case result do
      :ok -> loop(port, pid, ref, info)
      :close -> :ok
      error -> error
    end
  end

  defp command(_port, _pid, %{"command" => "close"}), do: :close

  defp command(_port, pid, %{
         "command" => "play",
         "pcm" => encoded,
         "metadata" => %{"response_id" => response, "item_id" => item, "content_index" => index}
       }) do
    case Base.decode64(encoded) do
      {:ok, pcm} ->
        MembraneSession.command(
          pid,
          {:play, pcm, %{response_id: response, item_id: item, content_index: index}}
        )

      :error ->
        {:error, :invalid_audio}
    end
  end

  defp command(port, pid, %{"command" => command, "id" => id} = request)
       when command in ["cursor", "stop_playback", "mute"] do
    action =
      case command do
        "cursor" -> :cursor
        "stop_playback" -> :stop_playback
        "mute" -> {:mute, request["muted"]}
      end

    with {:ok, result} <- MembraneSession.command(pid, action), do: reply(port, id, result)
  end

  defp command(_port, _pid, _request), do: {:error, :invalid_command}
  defp reply(port, id, result), do: emit(port, %{reply: id, result: result})

  defp error(port, reason) do
    reason =
      if is_atom(reason) or is_binary(reason),
        do: to_string(reason),
        else: "audio_service_unavailable"

    emit(port, %{event: "error", reason: reason})
  end

  defp emit(port, event) do
    if Port.command(port, JSON.encode!(event), [:nosuspend]),
      do: :ok,
      else: {:error, :helper_backpressure}
  end
end
