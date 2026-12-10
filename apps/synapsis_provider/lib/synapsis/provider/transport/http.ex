defmodule Synapsis.Provider.Transport.HTTP do
  @moduledoc false

  @max_body 16 * 1024 * 1024

  def request(url, opts) do
    {max_bytes, opts} = Keyword.pop(opts, :max_bytes, @max_body)

    opts = Keyword.put(opts, :max_decoded_body_size, max_bytes)

    result =
      with_response(url, opts, fn response, deadline ->
        with {:ok, {_size, chunks}} <-
               reduce_body(response, {0, []}, deadline, fn data, {size, chunks} ->
                 if size + byte_size(data) <= max_bytes,
                   do: {:cont, {size + byte_size(data), [data | chunks]}},
                   else: {:error, :response_too_large}
               end) do
          {:ok, %{response | body: chunks |> Enum.reverse() |> IO.iodata_to_binary()}}
        end
      end)

    case result do
      {:error, %HTTP.RequestError{reason: :decoded_body_too_large}} ->
        {:error, :response_too_large}

      result ->
        result
    end
  end

  def json(url, opts) do
    with {:ok, response} <- request(url, opts) do
      content_type = HTTP.Headers.get(response.headers, "content-type") || ""

      if String.contains?(content_type, ["/json", "+json"]) and response.body != "" do
        with {:ok, body} <- Formata.JSON.decode(response.body),
             do: {:ok, %{response | body: body}}
      else
        {:ok, response}
      end
    end
  end

  def with_response(url, opts, fun) do
    timeout = Keyword.fetch!(opts, :timeout)
    deadline = System.monotonic_time(:millisecond) + timeout
    {retry_before_send?, opts} = Keyword.pop(opts, :retry_before_send, false)

    with_abort_signal(opts, &fetch_response(url, &1, deadline, retry_before_send?, fun))
  end

  @doc "Bounds the wait for download headers. Body lifetime is controlled by reduce_download_body/4."
  def with_download_response(url, opts, fun) do
    timeout = positive_option!(opts, :timeout)
    deadline = System.monotonic_time(:millisecond) + timeout

    opts =
      Keyword.merge(opts,
        timeout: :infinity,
        connect_timeout: min(timeout, 30_000),
        response_stream_idle_timeout: :infinity,
        response_stream_ack_timeout: :infinity
      )

    with_abort_signal(opts, fn opts ->
      with_fetch(url, opts, fn promise, _completion ->
        remaining = max(deadline - System.monotonic_time(:millisecond), 0)

        case HTTP.Promise.await(promise, remaining) do
          %HTTP.Response{} = response ->
            fun.(response)

          {:error, :await_timeout} ->
            HTTP.AbortController.abort(opts[:signal])
            Task.ignore(promise.task)
            {:error, %HTTP.RequestError{reason: :timeout}}

          {:error, _reason} = error ->
            error
        end
      end)
    end)
  end

  defp with_abort_signal(opts, fun) do
    {watcher, watcher_ref, signal} = abort_watcher()

    try do
      opts =
        Keyword.merge(opts,
          stream_response: true,
          redirect: :manual,
          retry: false,
          http2_unprocessed_retry: false,
          error_mode: :structured,
          signal: signal
        )

      fun.(opts)
    after
      send(watcher, {watcher_ref, :done})
    end
  end

  defp fetch_response(url, opts, deadline, retry_before_send?, fun) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, %HTTP.RequestError{reason: :timeout}}
    else
      opts =
        Keyword.merge(opts,
          timeout: remaining,
          connect_timeout: min(remaining, 30_000),
          response_stream_idle_timeout: remaining,
          response_stream_ack_timeout: remaining
        )

      with_fetch(url, opts, fn promise, completion ->
        case HTTP.Promise.await(promise, :infinity) do
          %HTTP.Response{} = response ->
            fun.(response, deadline)

          {:error, %HTTP.RequestError{reason: reason} = error}
          when retry_before_send? and reason in [:closed, :econnreset, :econnrefused] ->
            # Receiving no headers does not prove that the provider never received the POST.
            cleanup_timeout =
              (deadline - System.monotonic_time(:millisecond)) |> max(0) |> min(1_000)

            if HTTP.RequestError.pre_send?(error) and
                 HTTP.RequestCompletion.await(completion, cleanup_timeout) == :ok do
              fetch_response(url, opts, deadline, false, fun)
            else
              {:error, error}
            end

          {:error, _reason} = error ->
            error
        end
      end)
    end
  end

  defp with_fetch(url, opts, fun) do
    promise = HTTP.fetch(url, opts)
    completion = HTTP.Promise.completion(promise)

    try do
      fun.(promise, completion)
    after
      HTTP.RequestCompletion.abort_and_await(completion, 1_000)
    end
  end

  # The fetch promise is unlinked. Keep cancellation effective before the response
  # reader is registered as well as while it consumes the body.
  defp abort_watcher do
    caller = self()
    ref = make_ref()

    {:ok, watcher} =
      Task.Supervisor.start_child(Synapsis.Provider.TaskSupervisor, fn ->
        monitor = Process.monitor(caller)
        signal = HTTP.AbortController.new()
        send(caller, {ref, signal})

        receive do
          {^ref, :done} -> :ok
          {:DOWN, ^monitor, :process, ^caller, _reason} -> HTTP.AbortController.abort(signal)
        end

        Agent.stop(signal)
        Process.demonitor(monitor, [:flush])
      end)

    receive do
      {^ref, signal} -> {watcher, ref, signal}
    after
      1_000 ->
        send(watcher, {ref, :done})
        raise "HTTP cancellation monitor did not start"
    end
  end

  def reduce_body(response, acc, deadline, fun) do
    case read_body(response, acc, deadline, nil, fun) do
      {:error, reason, _partial} -> {:error, reason}
      result -> result
    end
  end

  @doc """
  Reduces a download and returns the last accepted accumulator on error.

  Every complete window must deliver at least `min_bytes_per_second * window_ms / 1000`
  bytes. Excess bytes expire at the window boundary. Finishing a shorter final
  window succeeds immediately.
  """
  def reduce_download_body(response, acc, opts, fun) do
    speed = positive_option!(opts, :min_bytes_per_second)
    window = positive_option!(opts, :window_ms)
    rate = %{required: div(speed * window + 999, 1000), window_ms: window, bytes: 0}
    read_body(response, acc, System.monotonic_time(:millisecond) + window, rate, fun)
  end

  defp positive_option!(opts, key) do
    case Keyword.fetch!(opts, key) do
      n when is_integer(n) and n > 0 -> n
      _ -> raise ArgumentError, "#{key} must be a positive integer"
    end
  end

  defp read_body(%HTTP.Response{body: stream}, acc, deadline, rate, fun) when is_pid(stream) do
    monitor = Process.monitor(stream)
    send(stream, {:read_chunk, self(), :ack})

    try do
      read_chunks(stream, monitor, acc, deadline, rate, fun)
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  defp read_body(%HTTP.Response{body: body}, acc, _deadline, _rate, fun) do
    case fun.(body || "", acc) do
      {:cont, acc} -> {:ok, acc}
      {:halt, acc} -> {:ok, acc}
      {:error, reason} -> {:error, reason, acc}
    end
  end

  defp read_chunks(stream, monitor, acc, deadline, rate, fun) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining == 0 do
      case rate do
        nil ->
          {:error, %HTTP.RequestError{reason: :timeout}, acc}

        %{required: required, bytes: bytes, window_ms: window} when bytes >= required ->
          read_chunks(stream, monitor, acc, deadline + window, %{rate | bytes: 0}, fun)

        _ ->
          {:error, :download_too_slow, acc}
      end
    else
      receive do
        {:stream_chunk, ^stream, data, ack_ref} ->
          case fun.(data, acc) do
            {:cont, acc} ->
              send(stream, {:stream_chunk_ack, ack_ref})
              rate = if rate, do: %{rate | bytes: rate.bytes + byte_size(data)}
              read_chunks(stream, monitor, acc, deadline, rate, fun)

            {:halt, acc} ->
              {:ok, acc}

            {:error, reason} ->
              {:error, reason, acc}
          end

        {:stream_end, ^stream} ->
          {:ok, acc}

        {:stream_trailers, ^stream, _headers} ->
          read_chunks(stream, monitor, acc, deadline, rate, fun)

        {:stream_error, ^stream, reason} ->
          {:error, %HTTP.RequestError{reason: reason}, acc}

        {:DOWN, ^monitor, :process, ^stream, reason} ->
          {:error, %HTTP.RequestError{reason: {:stream_down, reason}}, acc}
      after
        remaining ->
          read_chunks(stream, monitor, acc, deadline, rate, fun)
      end
    end
  end
end
