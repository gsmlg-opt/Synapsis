defmodule Synapsis.PluginMarketplace.Download do
  @moduledoc false

  alias HTTP.{Headers, RequestError}
  alias Synapsis.Provider.Transport.HTTP, as: Transport

  @max_bytes 32 * 1024 * 1024
  @retries 2
  # Bound request amplification from a peer that repeatedly returns tiny ranges.
  @max_short_ranges 1024
  @empty %{size: 0, chunks: [], total: nil, etag: nil, short_ranges: 0}

  # The URL identifies one SHA-256 digest. Client.download/3 checks the complete
  # representation before it can be unpacked or published.
  def request(request, opts \\ []) do
    limits =
      Keyword.merge(
        [min_bytes_per_second: 1024, window_ms: 60_000],
        Keyword.take(opts, [:min_bytes_per_second, :window_ms])
      )

    fetch(request, @empty, @retries, Keyword.get(opts, :timeout, 30_000), limits)
  end

  defp fetch(request, partial, retries, head_timeout, limits) do
    opts = [
      method: :get,
      http_version: :http1,
      headers: [{"accept-encoding", "identity"} | range_headers(partial)] ++ request.headers,
      timeout: head_timeout,
      max_decoded_body_size: @max_bytes
    ]

    result =
      Transport.with_download_response(request.url, opts, fn response ->
        receive_response(response, partial, limits)
      end)

    case result do
      {:continue, next} ->
        fetch(request, next, retries, head_timeout, limits)

      {:resume, next, reason}
      when retries > 0 and (next.size > partial.size or reason == :plugin_download_interrupted) ->
        fetch(request, next, retries - 1, head_timeout, limits)

      {:resume, _, reason} ->
        {:error, reason}

      {:error, %RequestError{reason: reason}} when reason in [:closed, :econnreset] ->
        # No response head arrived. Repeat this GET with the same offset and validator.
        if retries > 0,
          do: fetch(request, partial, retries - 1, head_timeout, limits),
          else: {:error, :plugin_download_interrupted}

      {:error, %RequestError{reason: :timeout}} ->
        {:error, :plugin_download_timeout}

      {:error, %RequestError{reason: :decoded_body_too_large}} ->
        {:error, :response_too_large}

      {:error, %RequestError{}} ->
        {:error, :marketplace_unreachable}

      other ->
        other
    end
  end

  defp range_headers(%{size: 0}), do: []

  defp range_headers(partial) do
    range = [{"range", "bytes=#{partial.size}-"}]
    if partial.etag, do: [{"if-range", partial.etag} | range], else: range
  end

  defp receive_response(%{status: 200, headers: headers} = response, partial, limits) do
    with {:ok, length} <- content_length(headers) do
      identity? = identity_encoding?(headers)
      total = if identity?, do: length
      state = %{@empty | total: total, etag: strong_etag(headers)}

      # WORKAROUND(upstream): gsmlg-opt/backplane#205
      # A 200 after Range replaces the entire prefix. Do not restart it again.
      range_support =
        if identity? and partial.size == 0, do: range_support(headers), else: :unsupported

      read(response, state, total, range_support, limits)
    end
  end

  defp receive_response(
         %{status: 206, headers: headers} = response,
         %{size: offset} = partial,
         limits
       )
       when offset > 0 do
    with true <- identity_encoding?(headers),
         [range] <- Headers.get_all(headers, "content-range"),
         [_, first, last, total] <-
           Regex.run(~r/\Abytes (\d{1,10})-(\d{1,10})\/(\d{1,10})\z/i, range),
         [^offset, last, total] <- Enum.map([first, last, total], &String.to_integer/1),
         true <- offset <= last and last < total and partial.total in [nil, total],
         true <- is_nil(partial.etag) or Headers.get(headers, "etag") in [nil, partial.etag],
         {:ok, length} <- content_length(headers),
         true <- length in [nil, last - offset + 1] do
      read(response, %{partial | total: total}, last + 1, :supported, limits)
    else
      _ -> {:error, :invalid_download_range}
    end
  end

  defp receive_response(%{status: status}, _, _) when status in 200..299 or status == 416,
    do: {:error, :invalid_download_range}

  defp receive_response(%{status: status}, _, _), do: {:ok, %{status: status, body: ""}}

  defp read(_response, %{total: total}, _, _, _) when is_integer(total) and total > @max_bytes,
    do: {:error, :response_too_large}

  defp read(response, partial, expected_end, range_support, limits) do
    result =
      Transport.reduce_download_body(response, partial, limits, fn data, acc ->
        size = acc.size + byte_size(data)

        cond do
          size > @max_bytes -> {:error, :response_too_large}
          is_integer(expected_end) and size > expected_end -> {:error, :invalid_download_range}
          true -> {:cont, %{acc | size: size, chunks: [data | acc.chunks]}}
        end
      end)

    case result do
      {:ok, state} when is_nil(state.total) or state.total == state.size ->
        {:ok, %{status: 200, body: state.chunks |> Enum.reverse() |> IO.iodata_to_binary()}}

      {:ok, state} when state.size == expected_end and state.short_ranges < @max_short_ranges ->
        {:continue, %{state | short_ranges: state.short_ranges + 1}}

      {:ok, state} when state.size == expected_end ->
        {:error, :plugin_download_interrupted}

      {:ok, state} ->
        interrupted(state, range_support)

      {:error, :download_too_slow, state} when range_support == :supported and state.size > 0 ->
        {:resume, state, :plugin_download_too_slow}

      {:error, :download_too_slow, _} ->
        {:error, :plugin_download_too_slow}

      {:error, %RequestError{reason: :decoded_body_too_large}, _} ->
        {:error, :response_too_large}

      {:error, %RequestError{reason: reason}, state}
      when reason in [:closed, :econnreset, :timeout] or
             (is_tuple(reason) and elem(reason, 0) in [:stream_down, :stream_reset]) ->
        interrupted(state, range_support)

      {:error, %RequestError{}, _} ->
        {:error, :plugin_download_interrupted}

      {:error, reason, _} ->
        {:error, reason}
    end
  end

  defp interrupted(state, support) when support != :unsupported,
    do: {:resume, state, :plugin_download_interrupted}

  defp interrupted(_, _), do: {:error, :plugin_download_interrupted}

  defp range_support(headers) do
    units =
      headers
      |> Headers.get_all("accept-ranges")
      |> Enum.flat_map(&String.split(&1, ","))
      |> Enum.map(&(String.trim(&1) |> String.downcase()))

    cond do
      "bytes" in units -> :supported
      units == [] -> :unknown
      true -> :unsupported
    end
  end

  defp identity_encoding?(headers) do
    Enum.all?(Headers.get_all(headers, "content-encoding"), &(String.downcase(&1) == "identity"))
  end

  defp strong_etag(headers) do
    case Headers.get(headers, "etag") do
      <<?", _::binary>> = etag -> etag
      _ -> nil
    end
  end

  defp content_length(headers) do
    case Headers.get_all(headers, "content-length") do
      [] ->
        {:ok, nil}

      [value] ->
        case Integer.parse(value) do
          {length, ""} when length >= 0 -> {:ok, length}
          _ -> {:error, :invalid_download_range}
        end

      _ ->
        {:error, :invalid_download_range}
    end
  end
end
