defmodule Synapsis.AgentRun.History do
  @moduledoc false

  alias Synapsis.AgentRun

  @runs "coord/agent_runs/"
  @runs_end "coord/agent_runs0"
  @prefix "coord/agent_run_history/v1/"
  @migration "coord/agent_run_history_migrations/v1"
  # Concord permits 64 comparisons. Reserve one for migration progress.
  @batch_size 63
  @timestamp_offset 9_223_372_036_854_775_808

  # The index and canonical projection share the lifecycle transaction. Remove
  # an old entry if reconciliation changes its route, status or finished time.
  def operations(previous, next) do
    old_key = key(previous)
    new_key = key(next)

    deletes = if old_key && old_key != new_key, do: [{:delete, {:key, old_key}, %{}}], else: []
    puts = if new_key, do: [{:put, new_key, true, %{}}], else: []
    deletes ++ puts
  end

  def page(adapter, requester, source, id, anchor, limit, deadline) do
    prefix = route_prefix(requester, source, id)

    with :ok <- ensure_index(adapter, deadline),
         :ok <- anchor_current(adapter, prefix, anchor, deadline) do
      upper = if anchor, do: prefix <> position(anchor), else: prefix <> "~"
      read_page(adapter, prefix, upper, limit + 1, deadline, [])
    end
  end

  defp ensure_index(adapter, deadline) do
    with {:ok, state} <- migration(adapter, deadline) do
      if state == %{"complete" => true} do
        :ok
      else
        backfill(adapter, state, deadline)
      end
    end
  end

  defp migration(adapter, deadline) do
    case get(adapter, @migration, deadline) do
      {:ok, state} when is_map(state) -> {:ok, state}
      :not_found -> {:ok, nil}
      {:error, _} = error -> error
      _ -> {:error, :invalid_history_index}
    end
  end

  # New writers always maintain the index. A bounded legacy scan is needed only
  # once. Its progress and entries commit together, with each observed run fenced
  # by revision so a concurrent lifecycle change cannot publish a stale entry.
  # A timeout leaves committed progress for the next reader to resume.
  defp backfill(adapter, state, deadline) do
    upper = if state, do: state["before"], else: @runs_end

    with true <- is_binary(upper),
         {:ok, timeout} <- budget(deadline),
         {:ok, records, page} <-
           adapter.list(
             range: {@runs, upper},
             order: :desc,
             limit: @batch_size,
             queue: true,
             timeout: timeout
           ),
         true <- records != [] or not page.has_more,
         next =
           if(page.has_more,
             do: %{"before" => List.last(records).key},
             else: %{"complete" => true}
           ),
         compares = migration_compare(state) ++ Enum.map(records, &record_compare/1),
         puts =
           Enum.flat_map(records, fn record ->
             run = record.value |> Concord.Compression.decompress() |> AgentRun.from_store()
             operations(nil, run)
           end),
         {:ok, timeout} <- budget(deadline),
         {:ok, %{succeeded: committed?}} <-
           adapter.txn(
             %{
               compare: compares,
               success: puts ++ [{:put, @migration, next, %{}}],
               failure: []
             },
             timeout: timeout
           ) do
      cond do
        not committed? -> ensure_index(adapter, deadline)
        page.has_more -> backfill(adapter, next, deadline)
        true -> :ok
      end
    else
      false -> {:error, :invalid_history_index}
      {:error, _} = error -> error
    end
  end

  defp migration_compare(nil), do: [{:exists, @migration, :==, false}]
  defp migration_compare(state), do: [{:value, @migration, :==, state}]
  defp record_compare(record), do: {:mod_revision, record.key, :==, record.mod_revision}

  defp anchor_current(_adapter, _prefix, nil, _deadline), do: :ok

  defp anchor_current(adapter, prefix, {_finished, id} = anchor, deadline) do
    case get(adapter, @runs <> id, deadline) do
      {:ok, raw} ->
        if key(AgentRun.from_store(raw)) == prefix <> position(anchor),
          do: :ok,
          else: {:error, :stale_cursor}

      :not_found ->
        {:error, :stale_cursor}

      {:error, _} = error ->
        error
    end
  end

  defp read_page(adapter, prefix, upper, remaining, deadline, acc) do
    with {:ok, timeout} <- budget(deadline),
         {:ok, records, page} <-
           adapter.list(
             range: {prefix, upper},
             order: :desc,
             keys_only: true,
             limit: remaining,
             queue: true,
             timeout: timeout
           ),
         {:ok, found} <- read_records(adapter, records, deadline) do
      remaining = remaining - length(found)
      acc = Enum.reverse(found, acc)

      cond do
        remaining == 0 -> {:ok, Enum.reverse(acc)}
        not page.has_more -> {:ok, Enum.reverse(acc)}
        records == [] -> {:error, :invalid_history_index}
        true -> read_page(adapter, prefix, List.last(records).key, remaining, deadline, acc)
      end
    end
  end

  defp read_records(adapter, records, deadline) do
    Enum.reduce_while(records, {:ok, []}, fn record, {:ok, acc} ->
      id = record.key |> String.split("/") |> List.last()

      case get(adapter, @runs <> id, deadline) do
        {:ok, raw} ->
          run = AgentRun.from_store(raw)
          acc = if key(run) == record.key, do: [run | acc], else: acc
          {:cont, {:ok, acc}}

        :not_found ->
          {:cont, {:ok, acc}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, runs} -> {:ok, Enum.reverse(runs)}
      error -> error
    end
  end

  defp key(%AgentRun{} = run) do
    with true <- AgentRun.terminal?(run),
         true <- uuid?(run.id),
         name when is_binary(name) <- run.assistant_name,
         true <- byte_size(name) in 1..256,
         metadata when is_map(metadata) <- run.metadata,
         ref when is_map(ref) <- value(metadata, :automation_ref),
         source when source in ["routine", "heartbeat"] <- value(ref, :source),
         id when is_binary(id) <- value(ref, :id),
         true <- uuid?(id),
         finished when is_integer(finished) <- finished(run.finished_at) do
      route_prefix(name, source, id) <> position({finished, run.id})
    else
      _ -> nil
    end
  end

  defp key(_), do: nil

  defp route_prefix(requester, source, id),
    do:
      @prefix <> Base.url_encode64(requester, padding: false) <> "/" <> source <> "/" <> id <> "/"

  defp position({finished, id}),
    do: String.pad_leading(Integer.to_string(finished + @timestamp_offset), 20, "0") <> "/" <> id

  defp finished(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)

  defp finished(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _} -> finished(at)
      _ -> nil
    end
  end

  defp finished(_), do: nil
  defp value(map, key), do: Map.get(map, Atom.to_string(key), Map.get(map, key))
  defp uuid?(id) when is_binary(id), do: match?({:ok, ^id}, Ecto.UUID.cast(id))
  defp uuid?(_), do: false

  defp get(adapter, key, deadline) do
    with {:ok, timeout} <- budget(deadline) do
      case adapter.get(key, timeout: timeout) do
        {:ok, value} -> {:ok, Concord.Compression.decompress(value)}
        {:error, :not_found} -> :not_found
        other -> other
      end
    end
  end

  defp budget(deadline) do
    case min(deadline - System.monotonic_time(:millisecond), 5_000) do
      remaining when remaining > 0 -> {:ok, remaining}
      _ -> {:error, :timeout}
    end
  end
end
