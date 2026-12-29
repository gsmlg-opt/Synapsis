defmodule Synapsis.Samgita.Executions do
  @moduledoc """
  Durable per-device Task execution journal. Reservations precede every external
  effect. Only `queued` records may start automatically; all later interrupted
  phases require observation/reconciliation and never authorize another run.
  """
  alias Synapsis.Encrypted.Binary, as: EncryptedBinary
  @prefix "coord/samgita/executions/"
  @timeout 4_000
  @terminal ~w(completed failed ignored)

  defp reservation(device_id, %{"task_ref" => task_id, "project_ref" => project_id} = event)
       when is_binary(device_id) and is_binary(task_id) and is_binary(project_id) do
    id = device_id <> "/" <> project_id <> "/" <> task_id

    entry = %{
      "id" => id,
      "device_id" => device_id,
      "project_id" => project_id,
      "task_id" => task_id,
      "event_id" => event["event_id"],
      "phase" => "queued",
      "updated_at" => now(),
      "commands" => Map.new(~w(session claim start progress report), &{&1, Ecto.UUID.generate()})
    }

    entry =
      case event do
        %{"payload" => %{"data" => %{"pilot_source_id" => source, "task_version" => version}}}
        when is_binary(source) and is_integer(version) and version > 0 ->
          Map.merge(entry, %{"pilot_source_id" => source, "assignment_version" => version})

        _ ->
          entry
      end

    {:ok, key(id), entry}
  end

  defp reservation(_, _), do: {:error, :invalid_event}

  def enqueue(device_id, event) do
    deadline = System.monotonic_time(:millisecond) + @timeout
    receipt = %{compare: [], success: [], failure: []}

    with {:ok, key, entry} <- reservation(device_id, event) do
      case reserve(key, entry, receipt, deadline) do
        {:ok, %{succeeded: true}} when not is_map_key(entry, "pilot_source_id") ->
          {:ok, :new, entry}

        {:ok, %{succeeded: _}} ->
          with {:ok, stored} <- get(entry["id"]) do
            tag = if stored["commands"] == entry["commands"], do: :new, else: :existing
            {:ok, tag, stored}
          end

        error ->
          error
      end
    end
  end

  @doc false
  def reserve_with_receipt(device_id, event, receipt, deadline) do
    with {:ok, key, entry} <- reservation(device_id, event),
         do: reserve(key, entry, receipt, deadline)
  end

  defp reserve(key, entry, receipt, deadline) do
    new = %{
      receipt
      | compare: [{:exists, key, :==, false} | receipt.compare],
        success: [{:put, key, entry, %{}} | receipt.success]
    }

    case commit_before(new, deadline) do
      {:ok, %{succeeded: false}} ->
        reserve_existing(key, entry, receipt, deadline)

      result ->
        result
    end
  end

  # Only a later explicit assignment on the same pilot binding may rotate a
  # completed journal. The version is checked again against Samgita before claim.
  # The receipt, replacement and prior attempt evidence commit atomically.
  defp reserve_existing(key, %{"pilot_source_id" => source} = entry, receipt, deadline) do
    with remaining when remaining > 0 <- deadline - System.monotonic_time(:millisecond),
         {:ok, %Concord.KV.Record{value: old, mod_revision: rev}} <-
           Concord.KV.get(key, engine: :turso, metadata: true, timeout: remaining) do
      writes =
        if old["phase"] in ["completed", "ignored"] and old["pilot_source_id"] == source and
             entry["assignment_version"] > old["assignment_version"] and
             entry["event_id"] != old["event_id"] do
          previous = Map.take(old, ~w(event_id assignment_version attempt_id runtime report))
          next = Map.put(entry, "prior_attempts", [previous | Map.get(old, "prior_attempts", [])])
          [{:put, key, next, %{}} | receipt.success]
        else
          receipt.success
        end

      if writes == [] and receipt.compare == [] do
        {:ok, %{succeeded: false}}
      else
        commit_before(
          %{
            receipt
            | compare: [{:mod_revision, key, :==, rev} | receipt.compare],
              success: writes
          },
          deadline
        )
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :timeout}
    end
  end

  defp reserve_existing(_, _, %{compare: [], success: []}, _), do: {:ok, %{succeeded: false}}

  defp reserve_existing(key, _, receipt, deadline) do
    commit_before(%{receipt | compare: [{:exists, key, :==, true} | receipt.compare]}, deadline)
  end

  defp commit_before(spec, deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      ms when ms > 0 -> Concord.Turso.txn(spec, timeout: ms)
      _ -> {:error, :timeout}
    end
  end

  def get(id), do: Concord.KV.get(key(id), engine: :turso, timeout: @timeout)

  def list(device_id \\ nil) do
    prefix = if device_id, do: @prefix <> encoded(device_id) <> "/", else: @prefix

    case Concord.Turso.list(prefix: prefix, limit: 1_000, timeout: @timeout, queue: true) do
      {:ok, _records, %{has_more: true}} ->
        {:error, :journal_truncated}

      {:ok, records, %{has_more: false}} ->
        Enum.reduce_while(records, [], fn record, entries ->
          case get(String.replace_prefix(record.key, @prefix, "") |> decode_id()) do
            {:ok, entry} -> {:cont, [entry | entries]}
            {:error, _} = error -> {:halt, error}
          end
        end)

      {:error, _} = error ->
        error
    end
  end

  def recoverable(device_id \\ nil) do
    prefix = if device_id, do: @prefix <> encoded(device_id) <> "/", else: @prefix

    pages(prefix, [prefix: prefix], [])
  end

  defp pages(prefix, selection, acc) do
    case Concord.Turso.list(
           selection ++ [order: :desc, limit: 100, timeout: @timeout, queue: true]
         ) do
      {:ok, records, page} ->
        entries =
          Enum.reduce(records, acc, fn record, entries ->
            entry = Concord.Compression.decompress(record.value)

            if entry["phase"] in ["recovery_required" | @terminal],
              do: entries,
              else: [entry | entries]
          end)

        if page.has_more,
          do: pages(prefix, [range: {prefix, page.last_key}], entries),
          else: entries

      {:error, _} = error ->
        error
    end
  end

  def active?(device_id) do
    case list(device_id) do
      entries when is_list(entries) -> Enum.any?(entries, &(&1["phase"] not in @terminal))
      {:error, _} -> true
    end
  end

  def start(id, owner_token \\ Ecto.UUID.generate()),
    do: write(id, "checking_assignment", %{"owner_token" => owner_token}, "queued")

  def update(id, phase, fields \\ %{}), do: write(id, phase, fields, :any)
  def update_owned(id, token, phase, fields \\ %{}), do: write(id, phase, fields, {:owner, token})

  @doc "Checkpoint an operator action against the exact recovery record it observed."
  def update_recovery(%{"phase" => "recovery_required"} = entry, fields) do
    write(entry["id"], "recovery_required", fields, {:recovery, entry})
  end

  def update_rebind(%{"rebind" => operation} = entry, fields),
    do: write(entry["id"], "recovery_required", fields, {:rebind, operation})

  def revoke(id, reason, attempts \\ 3) do
    with {:ok, current} <- get(id) do
      result =
        cond do
          current["phase"] in @terminal ->
            {:ok, current}

          current["phase"] == "recovery_required" and is_nil(current["owner_token"]) ->
            {:ok, current}

          true ->
            fields = %{"owner_token" => nil, "last_error" => current["last_error"] || reason}
            write(id, "recovery_required", fields, {:observed, current})
        end

      case result do
        {:error, retry} when retry in [:conflict, :already_started] and attempts > 1 ->
          revoke(id, reason, attempts - 1)

        other ->
          other
      end
    end
  end

  defp write(id, phase, fields, expected) do
    with {:ok, %Concord.KV.Record{value: current, mod_revision: revision}} <-
           Concord.KV.get(key(id), engine: :turso, metadata: true, timeout: @timeout),
         true <- owns?(current, expected) do
      entry =
        current |> Map.merge(fields) |> Map.put("phase", phase) |> Map.put("updated_at", now())

      entry =
        if phase == "recovery_required" and current["phase"] != phase,
          do: Map.put(entry, "recovery_from", current["phase"]),
          else: entry

      case Concord.Turso.compare_and_swap(key(id), entry,
             mod_revision: revision,
             timeout: @timeout
           ) do
        {:ok, %{succeeded: true}} -> {:ok, entry}
        {:ok, %{succeeded: false}} -> {:error, :conflict}
        error -> error
      end
    else
      false -> {:error, :already_started}
      error -> error
    end
  end

  defp owns?(_current, :any), do: true
  defp owns?(current, {:observed, entry}), do: current == entry
  defp owns?(current, {:owner, token}), do: is_binary(token) and current["owner_token"] == token
  defp owns?(current, {:recovery, entry}), do: is_nil(current["owner_token"]) and current == entry

  defp owns?(current, {:rebind, operation}),
    do:
      is_nil(current["owner_token"]) and current["phase"] == "recovery_required" and
        current["rebind"] == operation

  defp owns?(current, phase), do: current["phase"] == phase

  def save_proof(id, proof, owner_token) when is_binary(proof) do
    with {:ok, encrypted} <- encrypted_proof(proof),
         {:ok, entry} <- get(id),
         {:ok, _} <-
           update_owned(id, owner_token, entry["phase"], %{
             "proof_encrypted" => encrypted,
             "proof_current" => true
           }) do
      :ok
    end
  end

  def encrypted_proof(proof) when is_binary(proof) and proof != "" do
    with {:ok, encrypted} <- EncryptedBinary.dump(proof), do: {:ok, Base.encode64(encrypted)}
  end

  def read_proof(entry) do
    with true <- entry["proof_current"] != false,
         encoded when is_binary(encoded) <- entry["proof_encrypted"],
         {:ok, encrypted} <- Base.decode64(encoded),
         {:ok, proof} when is_binary(proof) and proof != "" <- EncryptedBinary.load(encrypted) do
      {:ok, proof}
    else
      _ -> {:error, :proof_unavailable}
    end
  end

  def public(entry) do
    entry
    |> Map.drop(["proof_encrypted", "proof_current", "owner_token"])
    |> Map.put(
      "has_owner_proof",
      entry["proof_current"] != false and is_binary(entry["proof_encrypted"])
    )
    |> Map.put("worker_released", is_nil(entry["owner_token"]))
  end

  defp key(id), do: @prefix <> (id |> String.split("/") |> Enum.map_join("/", &encoded/1))
  defp encoded(id), do: Base.url_encode64(id, padding: false)

  defp decode_id(id),
    do: id |> String.split("/") |> Enum.map_join("/", &Base.url_decode64!(&1, padding: false))

  defp now, do: DateTime.to_iso8601(DateTime.utc_now())
end
