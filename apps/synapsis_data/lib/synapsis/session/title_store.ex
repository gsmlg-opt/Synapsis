defmodule Synapsis.Session.TitleStore do
  @moduledoc "Independent, revision-fenced session title records. Raw metadata remains unchanged."
  alias Synapsis.Session.Store

  def new(title) do
    %{
      title: title,
      title_source:
        if(is_binary(title) and String.trim(title) != "", do: "manual", else: "provisional"),
      title_revision: 0,
      incarnation: Ecto.UUID.generate(),
      auto_attempted: false,
      generation: %{status: "idle"}
    }
  end

  def snapshot(id, opts \\ []), do: Store.value_snapshot(id, "title", opts)

  def initialize(id, state) do
    with {:ok, %{revision: revision}} <- Store.value_snapshot(id, "meta") do
      transact(
        id,
        [
          {:mod_revision, Store.meta_key(id), :==, revision},
          {:exists, Store.deletion_key(id), :==, false},
          {:exists, key(id), :==, false}
        ],
        state
      )
    else
      :not_found -> {:error, :not_found}
      error -> error
    end
  end

  def replace(id, %{revision: revision}, state, extra \\ []) do
    transact(
      id,
      [
        {:exists, Store.meta_key(id), :==, true},
        {:exists, Store.deletion_key(id), :==, false},
        {:mod_revision, key(id), :==, revision}
      ] ++
        extra,
      state
    )
  end

  def manual(id, title) do
    with {:ok, observation} <- observe_manual(id), do: manual(id, title, observation)
  end

  @doc false
  def manual(id, title, %{meta: meta, title: title_snapshot} = observation) do
    incarnation =
      case title_snapshot do
        {:ok, %{value: state}} -> state.incarnation
        :not_found -> nil
      end

    write_manual(id, title, observation, meta.create_revision, incarnation, 3)
  end

  defp observe_manual(id) do
    with {:ok, %Concord.KV.Record{} = meta} <-
           Concord.KV.get(Store.meta_key(id), engine: :turso, metadata: true, timeout: 5_000) do
      case snapshot(id) do
        {:error, _} = error -> error
        title -> {:ok, %{meta: meta, title: title}}
      end
    end
  rescue
    _ -> {:error, :storage_unavailable}
  catch
    _, _ -> {:error, :storage_unavailable}
  end

  defp write_manual(id, title, observation, epoch, incarnation, remaining) do
    state =
      case observation.title do
        {:ok, %{value: state}} ->
          %{
            state
            | title: title,
              title_source: "manual",
              title_revision: state.title_revision + 1,
              generation: %{status: "cancelled"}
          }

        :not_found ->
          %{new(title) | title_source: "manual", title_revision: 1}
      end

    title_compare =
      case observation.title do
        {:ok, %{revision: revision}} -> {:mod_revision, key(id), :==, revision}
        :not_found -> {:exists, key(id), :==, false}
      end

    # Legacy initialization compares the raw revision as well as its incarnation.
    meta_compare =
      case observation.title do
        :not_found -> [{:mod_revision, Store.meta_key(id), :==, observation.meta.mod_revision}]
        _ -> []
      end

    comparison =
      [
        {:create_revision, Store.meta_key(id), :==, epoch},
        {:exists, Store.deletion_key(id), :==, false},
        title_compare
      ] ++ meta_compare

    case transact(id, comparison, state) do
      :ok ->
        {:ok, state}

      {:error, :conflict} when remaining > 1 ->
        with {:ok, next} <- observe_manual(id),
             true <-
               next.meta.create_revision == epoch and same_incarnation?(next.title, incarnation) do
          write_manual(id, title, next, epoch, incarnation, remaining - 1)
        else
          false -> {:error, :stale}
          error -> error
        end

      {:error, :unknown_outcome} ->
        case snapshot(id) do
          {:ok, %{value: ^state}} -> {:ok, state}
          _ -> {:error, :unknown_outcome}
        end

      error ->
        error
    end
  end

  defp same_incarnation?(_, nil), do: true
  defp same_incarnation?({:ok, %{value: %{incarnation: incarnation}}}, incarnation), do: true
  defp same_incarnation?(_, _), do: false

  def claim(id, generation_id, source_ref, owner \\ self(), expected_incarnation \\ nil) do
    with {:ok, %{value: state} = snapshot} <- snapshot(id),
         true <-
           state.title_source == "provisional" and not state.auto_attempted and
             state.generation.status == "idle" and
             (is_nil(expected_incarnation) or state.incarnation == expected_incarnation),
         {:ok, source_comparison} <- source_comparisons(id, source_ref),
         revision = state.title_revision + 1,
         generation = %{
           generation_id: generation_id,
           status: "pending",
           source_ref: source_ref,
           owner: %{
             pid: :erlang.pid_to_list(owner) |> List.to_string(),
             epoch: :persistent_term.get({__MODULE__, :owner_epoch}, nil)
           },
           title_revision: revision,
           incarnation: state.incarnation
         },
         updated = %{
           state
           | auto_attempted: true,
             title_revision: revision,
             generation: generation
         },
         :ok <- commit_claim(id, snapshot, updated, source_comparison) do
      {:ok, updated}
    else
      false -> {:error, :ineligible}
      :not_found -> {:error, :legacy}
      error -> error
    end
  end

  defp commit_claim(id, snapshot, updated, source_comparison) do
    case replace(id, snapshot, updated, source_comparison) do
      {:error, :unknown_outcome} = error ->
        # A dispatched claim may have committed. Reconcile once and never issue HTTP.
        case snapshot(id) do
          {:ok, %{value: %{generation: generation} = current} = observed}
          when generation == updated.generation ->
            failed =
              generation |> Map.put(:status, "failed") |> Map.put(:reason, "unknown_outcome")

            replace(id, observed, %{current | generation: failed})

          _ ->
            :ok
        end

        error

      result ->
        result
    end
  end

  def finish(id, claimed, result) do
    with {:ok, %{value: current} = snapshot} <- snapshot(id),
         true <-
           current.incarnation == claimed.incarnation and
             current.title_revision == claimed.title_revision and
             current.generation == claimed.generation and current.generation.status == "pending",
         {:ok, comparisons} <- completion_comparisons(id, claimed.generation.source_ref, result),
         updated = finish_state(current, result),
         :ok <- replace(id, snapshot, updated, comparisons) do
      {:ok, updated}
    else
      false -> {:error, :stale}
      :not_found -> {:error, :stale}
      error -> error
    end
  end

  # For callers that already own an identified in-memory record.
  def project(meta), do: project(meta[:id] || meta["id"], meta)

  def project(id, meta, opts \\ []) do
    case project_existing(id, meta, opts) do
      :not_found -> {:ok, legacy_meta(id, meta)}
      result -> result
    end
  end

  @doc "Project only an existing sidecar. A historical snapshot can retain its exact shape on absence."
  def project_existing(id, meta, opts \\ []) do
    with {:ok, %{value: state}} <- snapshot(id, opts), do: overlay(id, meta, state)
  end

  @doc "Project keyed metadata in order, using the session ID from each storage key."
  def project_many(entries) do
    entries
    |> Enum.chunk_every(Concord.Validation.max_batch_size() |> min(100) |> max(1))
    |> Enum.reduce_while({:ok, []}, fn page, {:ok, acc} ->
      # Unkeyed maps are supported for previously identified in-memory records.
      page = Enum.map(page, &keyed_meta/1)

      with true <- Enum.all?(page, fn {id, _meta} -> Store.value_segment?(id) end),
           keys = Enum.map(page, fn {id, _meta} -> key(id) end),
           {:ok, records} <- Concord.Turso.get_many(keys, timeout: 5_000),
           {:ok, projected} <- project_page(page, records, acc) do
        {:cont, {:ok, projected}}
      else
        false -> {:halt, {:error, :invalid_input}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  defp keyed_meta({id, meta}), do: {id, meta}
  defp keyed_meta(meta), do: {meta[:id] || meta["id"], meta}

  defp project_page(page, records, acc) do
    Enum.reduce_while(page, {:ok, acc}, fn {id, meta}, {:ok, rows} ->
      result =
        case Map.fetch(records, key(id)) do
          {:ok, {:ok, state}} -> overlay(id, meta, Concord.Compression.decompress(state))
          {:ok, {:error, :not_found}} -> {:ok, legacy_meta(id, meta)}
          {:ok, {:error, _} = error} -> error
          _ -> {:error, :invalid_record}
        end

      case result do
        {:ok, projected} -> {:cont, {:ok, [projected | rows]}}
        error -> {:halt, error}
      end
    end)
  end

  defp legacy_meta(id, meta) do
    meta |> canonical_meta(id) |> Map.merge(%{title_source: "legacy", title_revision: 0})
  end

  defp overlay(id, meta, %{
         incarnation: incarnation,
         auto_attempted: attempted,
         title: title,
         title_source: source,
         title_revision: revision
       }) do
    {:ok,
     meta
     |> canonical_meta(id)
     |> Map.drop(~w(title title_source title_revision title_incarnation title_auto_attempted))
     |> Map.merge(%{
       title: title,
       title_source: source,
       title_revision: revision,
       title_incarnation: incarnation,
       title_auto_attempted: attempted
     })}
  end

  defp overlay(_, _, _), do: {:error, :invalid_record}

  defp canonical_meta(meta, id), do: meta |> Map.delete("id") |> Map.put(:id, id)

  def cancel_pending(id, reason \\ "owner_lost") do
    case snapshot(id) do
      {:ok, %{value: %{generation: %{status: "pending"}} = state} = snapshot} ->
        owner = state.generation[:owner]

        if owner_alive?(owner) do
          :ok
        else
          generation =
            state.generation |> Map.put(:status, "failed") |> Map.put(:reason, reason)

          replace(id, snapshot, %{state | generation: generation})
        end

      :not_found ->
        :ok

      {:ok, _} ->
        :ok

      error ->
        error
    end
  end

  defp owner_alive?(%{pid: pid, epoch: epoch}) do
    epoch == :persistent_term.get({__MODULE__, :owner_epoch}, nil) and
      Process.alive?(:erlang.list_to_pid(String.to_charlist(pid)))
  rescue
    _ -> false
  end

  defp owner_alive?(_), do: false

  defp completion_comparisons(id, source_ref, {:ok, _}), do: source_comparisons(id, source_ref)
  defp completion_comparisons(_, _, _), do: {:ok, []}

  defp source_comparisons(id, %{event_id: event_id, turn_index: index}) do
    with {:ok, turn} <- Store.get_turn(id, index),
         true <- (turn[:id] || turn["id"]) == event_id do
      {:ok, [{:value, Store.turn_key(id, index), :==, turn}]}
    else
      _ -> {:error, :stale_source}
    end
  end

  defp source_comparisons(_, _), do: {:error, :invalid_source}

  defp finish_state(state, {:ok, title}) do
    %{
      state
      | title: title,
        title_source: "auto",
        title_revision: state.title_revision + 1,
        generation: %{state.generation | status: "succeeded"}
    }
  end

  defp finish_state(state, {:error, :cancelled}),
    do: %{state | generation: %{state.generation | status: "cancelled"}}

  defp finish_state(state, {:error, {:http_status, status}}) when is_integer(status),
    do: %{
      state
      | generation:
          state.generation |> Map.put(:status, "failed") |> Map.put(:reason, "http_#{status}")
    }

  defp finish_state(state, {:error, reason}) when is_atom(reason),
    do: %{
      state
      | generation:
          state.generation
          |> Map.put(:status, "failed")
          |> Map.put(:reason, Atom.to_string(reason))
    }

  defp finish_state(state, _),
    do: %{
      state
      | generation:
          state.generation |> Map.put(:status, "failed") |> Map.put(:reason, "request_failed")
    }

  defp key(id), do: Store.value_key(id, "title")

  defp transact(id, compare, state) do
    case Concord.Turso.txn(
           %{compare: compare, success: [{:put, key(id), state, %{}}], failure: []},
           timeout: 5_000
         ) do
      {:ok, %{succeeded: true}} ->
        :ok

      {:ok, %{succeeded: false}} ->
        {:error, :conflict}

      {:error, reason} when reason in [:timeout, :not_ready, :no_leader, :storage_unavailable] ->
        {:error, :unknown_outcome}

      {:error, _} = error ->
        error

      _ ->
        {:error, :unknown_outcome}
    end
  rescue
    _ -> {:error, :unknown_outcome}
  catch
    _, _ -> {:error, :unknown_outcome}
  end
end
