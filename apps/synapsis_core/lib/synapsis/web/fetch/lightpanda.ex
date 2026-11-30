defmodule Synapsis.Web.Fetch.Lightpanda do
  @moduledoc "Fetch rendered HTML using the host's Lightpanda CLI and its JSON navigation envelope."

  alias Backplane.AgentRuntime.Error

  @max_body 750_000
  @max_envelope 6 * @max_body + 65_536

  def document(url, config, node, deadline) do
    executable = System.find_executable(config["lightpanda_executable"] || "lightpanda")
    remaining = deadline - System.monotonic_time(:millisecond)

    cond do
      not is_binary(executable) or not is_binary(node) ->
        failure(
          :unsupported_capability,
          "Lightpanda or its Node runtime is unavailable on this host"
        )

      remaining <= 0 ->
        failure(:timeout, "Lightpanda fetch timed out")

      true ->
        run(executable, node, url, deadline, remaining)
    end
  end

  defp run(executable, node, url, deadline, remaining) do
    helper = Application.app_dir(:synapsis_core, "priv/web_fetch/lightpanda.mjs")

    port =
      Port.open({:spawn_executable, node}, [
        :binary,
        :exit_status,
        :use_stdio,
        args: [
          helper,
          executable,
          Integer.to_string(remaining),
          Integer.to_string(@max_body),
          url
        ]
      ])

    monitor = :erlang.monitor(:port, port)

    try do
      read(port, monitor, deadline, [], 0)
    after
      if Port.info(port), do: Port.close(port)
      :erlang.demonitor(monitor, [:flush])
    end
  rescue
    ArgumentError ->
      failure(:unsupported_capability, "Could not start the host's Lightpanda fetch")

    ErlangError ->
      failure(:execution_failure, "Lightpanda fetch process is unavailable")
  end

  defp read(port, monitor, deadline, chunks, bytes) do
    receive do
      {^port, {:data, chunk}} when byte_size(chunk) + bytes <= @max_envelope ->
        read(port, monitor, deadline, [chunk | chunks], bytes + byte_size(chunk))

      {^port, {:data, _chunk}} ->
        failure(:budget_exceeded, "Lightpanda response exceeds the document byte limit")

      {^port, {:exit_status, 0}} ->
        chunks |> Enum.reverse() |> IO.iodata_to_binary() |> Formata.JSON.decode() |> document()

      {^port, {:exit_status, 124}} ->
        failure(:timeout, "Lightpanda fetch timed out")

      {^port, {:exit_status, _}} ->
        failure(:transient_transport, "Lightpanda could not fetch the document")

      {:DOWN, ^monitor, :port, ^port, _} ->
        failure(:execution_failure, "Lightpanda fetch process exited")
    after
      max(0, deadline - System.monotonic_time(:millisecond)) ->
        failure(:timeout, "Lightpanda fetch timed out")
    end
  end

  defp document(
         {:ok,
          %{
            "dump" => "html",
            "content" => body,
            "url" => url,
            "http_status" => status,
            "error" => nil
          } = result}
       )
       when is_binary(body) and byte_size(body) <= @max_body and is_binary(url) and
              status in 200..299 do
    if result["terminated"] == true do
      failure(:timeout, "Lightpanda fetch timed out")
    else
      {:ok,
       %{body: body, status: status, headers: [{"content-type", "text/html; charset=utf-8"}]},
       url}
    end
  end

  defp document({:ok, %{"content" => body}}) when is_binary(body) and byte_size(body) > @max_body,
    do: failure(:budget_exceeded, "Lightpanda response exceeds the document byte limit")

  defp document(_), do: failure(:malformed_result, "Lightpanda returned an invalid document")

  defp failure(class, message), do: {:error, Error.new(class, message)}
end
