defmodule Synapsis.Agent.Automation.Monitor do
  @moduledoc """
  Compare the condition of a recurring check independently of its human summary.
  Only the check's final answer supplies a condition. Errors in the check itself
  are distinct from an observed outage, and cancellation is not an observation.
  """

  @instructions """
  This is a recurring check. Perform the task and return only a JSON object:
  {"status":"ok","key":"healthy","summary":"Service is responding."}
  Use "alert" for a problem and "ok" for a normal result. Use a short, stable
  key for the monitored condition. Keep it identical while the condition is
  unchanged. Put timestamps, measurements and explanations only in summary.
  Report the current observation even if unchanged. Synapsis handles notifications.
  """

  def enabled?(%{
        kind: kind,
        metadata: %{"automation_contract_version" => 1, "delivery" => %{"mode" => "on_change"}}
      })
      when kind in ["schedule", "heartbeat"],
      do: true

  def enabled?(_), do: false

  def prompt(run, prompt) do
    if enabled?(run), do: prompt <> "\n\n" <> @instructions, else: prompt
  end

  def result(run, text) do
    if enabled?(run) do
      case String.trim(text) do
        "" -> {:error, :empty_monitor_result}
        "{" <> _ = json -> structured_result(json)
        "```" <> _ = fenced -> fenced_result(fenced)
        plain -> {:ok, text, signal("text", String.replace(plain, ~r/\s+/u, " "))}
      end
    else
      {:ok, text, nil}
    end
  end

  defp fenced_result(text) do
    case Regex.run(~r/\A```(?:json)?\s*(\{.*\})\s*```\z/is, text) do
      [_, json] -> structured_result(json)
      _ -> {:error, :invalid_monitor_result}
    end
  end

  defp structured_result(json) do
    with {:ok, %{"status" => status, "key" => key, "summary" => summary}} <-
           Formata.JSON.decode(json),
         true <- status in ["ok", "alert"] and is_binary(key) and is_binary(summary),
         key = String.trim(key),
         true <- byte_size(key) in 1..256 and String.trim(summary) != "" do
      {:ok, summary, signal(status, key)}
    else
      _ -> {:error, :invalid_monitor_result}
    end
  end

  # Keep the decision in the agent layer. The store calls it again on a
  # checkpoint conflict, never after the same event has already committed.
  def transition(%{status: status} = run)
      when status in ["completed", "failed", "timed_out", "interrupted"] do
    with true <- enabled?(run),
         %{"source" => source, "id" => id} when source in ["routine", "heartbeat"] <-
           run.metadata["automation_ref"],
         true <- id == run.routine_id,
         %{"session_id" => session, "agent_id" => agent} <- run.metadata["automation_origin"],
         true <- Enum.all?([run.id, id, session, agent], &uuid?/1) do
      # Both modes run detached from the source chat. Switching task memory
      # on or off must keep the existing notification baseline and recovery.
      target = run.metadata["session_target"]
      context = if target == "task", do: "isolated", else: target
      scope = digest({agent, run.assistant_name, run.prompt, context})
      current = observation(run) |> Map.merge(%{"scope" => scope, "run_id" => run.id})

      {session, source, id,
       fn previous ->
         previous = if previous && previous["scope"] == scope, do: previous
         delivery = decision(previous, current, session)
         {put_in(run.metadata["automation_delivery"], delivery), current}
       end}
    else
      _ -> nil
    end
  end

  def transition(_run), do: nil

  defp observation(%{status: "completed"} = run) do
    run.metadata["automation_signal"] || signal("text", String.trim(run.summary || ""))
  end

  defp observation(_), do: signal("failed", "check_failed")

  defp signal(status, key), do: %{"condition" => status, "fingerprint" => digest(key)}
  defp digest(term), do: :crypto.hash(:sha256, :erlang.term_to_binary(term)) |> Base.encode16()
  defp uuid?(id), do: is_binary(id) and Ecto.UUID.cast(id) == {:ok, id}

  defp decision(previous, current, session) do
    condition = current["condition"]
    prior = previous && previous["condition"]

    delivery = %{
      "mode" => "on_change",
      "condition" => condition,
      "source_session_id" => session
    }

    cond do
      prior == condition and previous["fingerprint"] == current["fingerprint"] ->
        suppress(delivery, "unchanged")

      condition == "failed" ->
        notify(delivery, "failed")

      condition == "alert" ->
        notify(delivery, "alert")

      is_nil(prior) ->
        suppress(delivery, "baseline")

      prior in ["failed", "alert"] and condition == "ok" ->
        notify(delivery, "recovered")

      true ->
        notify(delivery, "changed")
    end
  end

  defp suppress(delivery, reason),
    do: Map.merge(delivery, %{"status" => "suppressed", "suppression_reason" => reason})

  defp notify(delivery, reason),
    do: Map.merge(delivery, %{"status" => "pending", "notification_reason" => reason})

  def message(run) do
    name = run.metadata["routine_name"] || run.metadata["heartbeat_name"] || "Automation"

    case run.metadata["automation_delivery"]["notification_reason"] do
      "failed" -> "Check failed · #{name}\nSee run history for details."
      "alert" -> "Alert · #{name}\n#{run.summary}"
      "recovered" -> "Recovered · #{name}\n#{run.summary}"
      "changed" -> "Changed · #{name}\n#{run.summary}"
    end
  end
end
