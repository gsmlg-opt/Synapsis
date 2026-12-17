defmodule Synapsis.AgentRunHistoryFunctionalTest do
  use ExUnit.Case, async: false

  @moduletag :functional

  alias Synapsis.{AgentRun, RoutineRuns}
  alias Synapsis.AgentRun.{History, Store}
  alias Synapsis.Config.Store, as: ConfigStore

  # Keep the migration marker and legacy inventory isolated from other tests,
  # while exercising actual Concord list seeks and transactions.
  defmodule IsolatedStore do
    def get(key, opts), do: Concord.Turso.get(prefix() <> key, opts)

    def prefix_scan(key, opts) do
      with {:ok, rows} <- Concord.Turso.prefix_scan(prefix() <> key, opts) do
        {:ok, Enum.map(rows, fn {key, value} -> {unprefix(key), value} end)}
      end
    end

    def list(opts) do
      Process.put(:history_lists, [opts | Process.get(:history_lists, [])])

      if Process.get(:history_stop_after) == length(Process.get(:history_lists)) - 1 do
        {:error, :timeout}
      else
        {first, last} = Keyword.fetch!(opts, :range)
        opts = Keyword.put(opts, :range, {prefix() <> first, prefix() <> last})

        with {:ok, rows, page} <- Concord.Turso.list(opts) do
          {:ok, Enum.map(rows, &Map.update!(&1, :key, fn key -> unprefix(key) end)),
           Map.update!(page, :last_key, fn
             nil -> nil
             key -> unprefix(key)
           end)}
        end
      end
    end

    def txn(spec, opts) do
      compare =
        Enum.map(spec.compare, fn {op, key, relation, value} ->
          {op, prefix() <> key, relation, value}
        end)

      spec = %{spec | compare: compare, success: Enum.map(spec.success, &operation/1)}

      cond do
        Process.get(:history_fail_transaction) ->
          {:error, :write_unavailable}

        change = Process.delete(:history_change_before_transaction) ->
          :ok = change.()
          Concord.Turso.txn(spec, opts)

        true ->
          Concord.Turso.txn(spec, opts)
      end
    end

    defp operation({:put, key, value, opts}), do: {:put, prefix() <> key, value, opts}
    defp operation({:delete, {:key, key}, opts}), do: {:delete, {:key, prefix() <> key}, opts}
    defp prefix, do: Application.fetch_env!(:synapsis_data, :history_test_prefix)
    defp unprefix(key), do: String.replace_prefix(key, prefix(), "")
  end

  setup do
    prefix = "test/agent-run-history/" <> Ecto.UUID.generate() <> "/"
    previous = Application.fetch_env(:synapsis_data, :agent_run_store_adapter)
    Application.put_env(:synapsis_data, :history_test_prefix, prefix)
    Application.put_env(:synapsis_data, :agent_run_store_adapter, IsolatedStore)
    name = "history-#{System.unique_integer([:positive])}"

    assert {:ok, agent} =
             ConfigStore.put(:agent, %{
               "id" => Ecto.UUID.generate(),
               "name" => name,
               "enabled" => true
             })

    id = Ecto.UUID.generate()

    assert {:ok, _} =
             ConfigStore.put(:routine, %{
               "id" => id,
               "name" => "History check",
               "enabled" => true,
               "kind" => "heartbeat",
               "prompt" => "Check",
               "schedule" => "0 0 1 1 *",
               "agent_name" => name
             })

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:synapsis_data, :agent_run_store_adapter, value)
        :error -> Application.delete_env(:synapsis_data, :agent_run_store_adapter)
      end

      Application.delete_env(:synapsis_data, :history_test_prefix)
      ConfigStore.delete(:routine, id)
      ConfigStore.delete(:agent, agent["id"])
      {:ok, rows} = Concord.Turso.prefix_scan(prefix)

      for chunk <- Enum.chunk_every(rows, 400),
          do: Concord.Turso.delete_many(Enum.map(chunk, &elem(&1, 0)))
    end)

    %{name: name, id: id, prefix: prefix}
  end

  test "ten thousand other-agent runs do not affect route pages or exact lookup", ctx do
    at = ~U[2026-12-17 00:00:00.000000Z]
    target = run(ctx, at)
    unrelated_ctx = %{ctx | name: "another-agent", id: Ecto.UUID.generate()}
    unrelated = for n <- 1..10_001, do: run(unrelated_ctx, DateTime.add(at, n))
    write(ctx, [target | unrelated], true)
    write_pairs(ctx, [{"coord/agent_run_history_migrations/v1", %{"complete" => true}}])

    assert {:ok, page} = RoutineRuns.page(ctx.name, "routine", ctx.id, limit: 1)
    assert [%{id: id}] = page.runs
    assert id == target.id
    refute page.has_more
    assert {:ok, exact} = RoutineRuns.page(ctx.name, "routine", ctx.id, run_id: target.id)
    assert exact.runs == page.runs

    assert Enum.all?(Process.get(:history_lists), fn opts ->
             {start, _} = opts[:range]
             String.starts_with?(start, "coord/agent_run_history/v1/") and opts[:limit] <= 2
           end)
  end

  test "legacy backfill survives interruption, then time and UUID cursor pages seek only their route",
       ctx do
    at = ~U[2026-12-17 00:00:00.000000Z]
    newest = %{run(ctx, at) | id: "ffffffff-ffff-4fff-8fff-ffffffffffff"}
    tied = %{run(ctx, at) | id: "00000000-0000-4000-8000-000000000001"}
    oldest = run(ctx, DateTime.add(at, -1))
    unrelated_ctx = %{ctx | name: "legacy-other", id: Ecto.UUID.generate()}
    unrelated = for n <- 1..1_001, do: run(unrelated_ctx, DateTime.add(at, n))
    write(ctx, [newest, tied, oldest | unrelated], false)
    Process.put(:history_stop_after, 1)

    assert {:error, :timeout} = RoutineRuns.page(ctx.name, "routine", ctx.id, limit: 2)

    assert {:ok, %{"before" => before}} =
             IsolatedStore.get("coord/agent_run_history_migrations/v1", [])

    assert String.starts_with?(before, "coord/agent_runs/")
    Process.delete(:history_stop_after)
    Process.delete(:history_lists)

    assert {:ok, first} = RoutineRuns.page(ctx.name, "routine", ctx.id, limit: 2)
    assert Enum.map(first.runs, & &1.id) == [newest.id, tied.id]
    assert first.has_more

    assert {:ok, %{"complete" => true}} =
             IsolatedStore.get("coord/agent_run_history_migrations/v1", [])

    Process.delete(:history_lists)

    assert {:ok, last} = RoutineRuns.page(ctx.name, "routine", ctx.id, cursor: first.next_cursor)
    assert Enum.map(last.runs, & &1.id) == [oldest.id]
    refute last.has_more
    assert last.next_cursor == nil

    assert Enum.all?(Process.get(:history_lists), fn opts ->
             {start, _} = opts[:range]
             String.starts_with?(start, "coord/agent_run_history/v1/")
           end)

    assert :ok = Concord.Turso.delete(ctx.prefix <> "coord/agent_runs/" <> tied.id)

    assert {:error, :stale_cursor} =
             RoutineRuns.page(ctx.name, "routine", ctx.id, cursor: first.next_cursor)
  end

  test "a job with more than one thousand runs paginates across the Unix epoch", ctx do
    at = ~U[1969-12-31 23:59:00.000000Z]
    runs = for n <- 1..1_005, do: run(ctx, DateTime.add(at, n))
    write(ctx, runs, true)
    write_pairs(ctx, [{"coord/agent_run_history_migrations/v1", %{"complete" => true}}])
    ids = read_all(ctx, [], [])
    assert ids == runs |> Enum.reverse() |> Enum.map(& &1.id)
    assert length(Enum.uniq(ids)) == 1_005
  end

  test "lifecycle transactions add, move and remove terminal index entries", ctx do
    at = ~U[2026-12-17 00:00:00.000000Z]
    queued = %{run(ctx, nil) | status: "queued"}
    assert {:ok, ^queued, :committed} = Store.create(queued, event(queued))
    assert {:ok, %{runs: []}} = RoutineRuns.page(ctx.name, "routine", ctx.id)

    finished = %{
      queued
      | status: "completed",
        finished_at: at,
        revision: 1,
        last_event_sequence: 1
    }

    assert {:ok, ^finished, :committed} = Store.commit(queued, finished, event(finished))
    assert {:ok, %{runs: [%{id: id}]}} = RoutineRuns.page(ctx.name, "routine", ctx.id)
    assert id == finished.id

    corrected = %{
      finished
      | finished_at: DateTime.add(at, 1),
        revision: 2,
        last_event_sequence: 2
    }

    assert {:ok, ^corrected, :committed} = Store.commit(finished, corrected, event(corrected))
    assert {:ok, index} = IsolatedStore.prefix_scan("coord/agent_run_history/v1/", [])
    assert length(index) == 1
    assert {:ok, %{runs: [entry]}} = RoutineRuns.page(ctx.name, "routine", ctx.id)
    assert entry.finished_at == DateTime.to_iso8601(corrected.finished_at)

    reopened = %{
      corrected
      | status: "running",
        finished_at: nil,
        revision: 3,
        last_event_sequence: 3
    }

    assert {:ok, ^reopened, :committed} = Store.commit(corrected, reopened, event(reopened))
    assert {:ok, []} = IsolatedStore.prefix_scan("coord/agent_run_history/v1/", [])
    assert {:ok, %{runs: []}} = RoutineRuns.page(ctx.name, "routine", ctx.id)
  end

  test "stale index rows cannot expose deleted runs or old routes", ctx do
    at = ~U[2026-12-17 00:00:00.000000Z]
    deleted = run(ctx, DateTime.add(at, 2))
    moved = run(ctx, DateTime.add(at, 1))
    current = run(ctx, at)
    write(ctx, [deleted, moved, current], true)
    write_pairs(ctx, [{"coord/agent_run_history_migrations/v1", %{"complete" => true}}])
    assert :ok = Concord.Turso.delete(ctx.prefix <> "coord/agent_runs/" <> deleted.id)
    write(ctx, [%{moved | assistant_name: "moved-away"}], false)

    assert {:ok, page} = RoutineRuns.page(ctx.name, "routine", ctx.id, limit: 1)
    assert Enum.map(page.runs, & &1.id) == [current.id]
    refute page.has_more
  end

  test "backfill retries a concurrent projection change before recording its progress", ctx do
    original = run(ctx, ~U[2026-12-17 00:00:00.000000Z])
    revised = %{original | finished_at: DateTime.add(original.finished_at, 1), revision: 1}
    write(ctx, [original], false)

    Process.put(:history_change_before_transaction, fn ->
      write(ctx, [revised], true)
      :ok
    end)

    assert {:ok, %{runs: [entry]}} = RoutineRuns.page(ctx.name, "routine", ctx.id)
    assert entry.finished_at == DateTime.to_iso8601(revised.finished_at)
    assert {:ok, index} = IsolatedStore.prefix_scan("coord/agent_run_history/v1/", [])
    assert length(index) == 1
  end

  test "a failed lifecycle transaction leaves the canonical run and history unchanged", ctx do
    queued = %{run(ctx, nil) | status: "queued"}
    assert {:ok, ^queued, :committed} = Store.create(queued, event(queued))

    finished = %{
      queued
      | status: "completed",
        finished_at: DateTime.utc_now(),
        revision: 1,
        last_event_sequence: 1
    }

    Process.put(:history_fail_transaction, true)

    assert {:error, :write_unavailable} = Store.commit(queued, finished, event(finished))
    Process.delete(:history_fail_transaction)
    assert {:ok, ^queued} = Store.fetch(queued.id)
    assert {:ok, []} = IsolatedStore.prefix_scan("coord/agent_run_history/v1/", [])
    assert {:ok, %{runs: []}} = RoutineRuns.page(ctx.name, "routine", ctx.id)
  end

  defp run(ctx, at) do
    %AgentRun{
      id: Ecto.UUID.generate(),
      kind: "schedule",
      source: "scheduler",
      status: "completed",
      assistant_name: ctx.name,
      routine_id: ctx.id,
      started_at: ~U[2026-12-16 23:59:00.000000Z],
      finished_at: at,
      summary: "Checked",
      metadata: %{"automation_ref" => %{"source" => "routine", "id" => ctx.id}}
    }
  end

  defp event(run),
    do: %{
      "event_id" => Ecto.UUID.generate(),
      "run_id" => run.id,
      "sequence" => run.last_event_sequence,
      "type" => "fixture"
    }

  defp write(ctx, runs, indexed?) do
    pairs =
      Enum.flat_map(runs, fn run ->
        indexes =
          if indexed?,
            do: for({:put, key, value, _} <- History.operations(nil, run), do: {key, value}),
            else: []

        [{"coord/agent_runs/" <> run.id, AgentRun.to_store_map(run)} | indexes]
      end)

    write_pairs(ctx, pairs)
  end

  defp write_pairs(ctx, pairs) do
    for chunk <- Enum.chunk_every(pairs, 400) do
      result =
        Concord.Turso.put_many(Enum.map(chunk, fn {key, value} -> {ctx.prefix <> key, value} end))

      assert result == :ok or match?({:ok, _}, result)
    end
  end

  defp read_all(ctx, opts, acc) do
    assert {:ok, page} = RoutineRuns.page(ctx.name, "routine", ctx.id, [limit: 50] ++ opts)
    acc = acc ++ Enum.map(page.runs, & &1.id)

    if page.has_more,
      do: read_all(ctx, [cursor: page.next_cursor], acc),
      else: acc
  end
end
