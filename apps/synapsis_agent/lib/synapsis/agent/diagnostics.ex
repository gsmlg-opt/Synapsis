defmodule Synapsis.Agent.Diagnostics do
  @moduledoc false

  alias Synapsis.Agent.Events.RunEvent
  alias Synapsis.AgentRun

  @client Backplane.DiagnosticsClient
  @reporter Backplane.DiagnosticsClient.Reporter
  @run_active ~w(run.starting run.resumed run.side_effect_intent)
  @run_finished ~w(run.completed run.failed run.cancelled run.interrupted run.timed_out run.unknown_outcome run.reconciled)
  @session_events ~w(session.completed session.failed session.cancelled session.timed_out session.turn_completed)
  @optional_classes ~w(validation forbidden approval_required not_found timeout cancelled transient_transport resource_conflict execution_failure malformed_result budget_exceeded unsupported_capability unknown_outcome overloaded)a

  def children do
    if Code.ensure_loaded?(@client) do
      version =
        compact(%{
          "repository" => "gsmlg-opt/Synapsis",
          "release" => app_version(:synapsis_agent),
          "runtime" => app_version(:backplane_agent_runtime),
          "git_sha" => git_sha()
        })

      opts =
        apply(@client, :from_env, ["synapsis", [version: version, hooks: [:logger, :phoenix]]])

      if valid_client_opts?(opts), do: [{@client, opts}], else: []
    else
      []
    end
  end

  def observe(fact) do
    if Code.ensure_loaded?(@reporter) do
      case project(fact) do
        nil -> :ok
        report -> _ = apply(@reporter, :report, [report])
      end
    end

    :ok
  rescue
    _error -> :ok
  catch
    _kind, _reason -> :ok
  end

  def provider_context(request, context, started_at) do
    request_ids =
      if is_map(request),
        do:
          Map.take(request, [:run_id, :turn_id, :attempt_id, :step_id, :incarnation, :request_id]),
        else: %{}

    %{
      request: request_ids,
      session_id: context[:diagnostics_session_id],
      started_at: started_at
    }
  end

  def project({:critical, %AgentRun{} = run, %RunEvent{} = event}) do
    {type, outcome, wait} = run_entry(event.type, run.status)

    %{
      "event_type" => type,
      "subject" =>
        compact(%{
          "session_id" => identifier(event.session_id || run.session_id),
          "run_id" => identifier(event.run_id || run.id),
          "parent_run_id" => identifier(run.parent_run_id),
          "child_run_id" => if(run.parent_run_id, do: identifier(run.id)),
          "revision" => measured(run.revision),
          "native_sequence" => measured(event.sequence)
        }),
      "correlation" => correlation(event),
      "result" =>
        compact(%{
          "phase" => event.type,
          "outcome" => outcome,
          "wait_kind" => wait,
          "deadline_at" => timestamp(run.deadline_at),
          "workload" => workload(run.kind),
          "certainty" => "observed"
        }),
      "evidence" => evidence(event.event_id, measure(attempt_index: run.attempt))
    }
    |> put_time(event.occurred_at)
  end

  def project({:session, %RunEvent{type: type} = event}) when type in @session_events do
    %{
      "event_type" => "run_progress",
      "subject" =>
        compact(%{
          "session_id" => identifier(event.session_id),
          "run_id" => identifier(event.run_id),
          "native_sequence" => measured(event.sequence)
        }),
      "correlation" => correlation(event),
      "result" => %{"phase" => type, "certainty" => "observed"},
      "evidence" => evidence(event.event_id, [])
    }
    |> put_time(event.occurred_at)
  end

  def project({:native_started, session_id, run_id}) when is_binary(run_id) do
    %{
      "event_type" => "run_started",
      "subject" =>
        compact(%{"session_id" => identifier(session_id), "run_id" => identifier(run_id)}),
      "result" => %{
        "phase" => "native_run_started",
        "workload" => "session_turn",
        "certainty" => "observed"
      }
    }
  end

  def project({:native_terminal, session_id, run_id, %{type: type} = event})
      when type in [:run_completed, :run_failed, :run_cancelled] and is_binary(run_id) do
    native_status = event[:state] || event[:outcome]

    outcome =
      cond do
        native_status in [:unknown_outcome, "unknown_outcome"] -> "unknown_outcome"
        type == :run_completed -> "success"
        type == :run_cancelled -> "cancelled"
        true -> "failure"
      end

    %{
      "event_type" => "run_finished",
      "subject" =>
        compact(%{"session_id" => identifier(session_id), "run_id" => identifier(run_id)}),
      "result" => %{
        "phase" => Atom.to_string(type),
        "outcome" => outcome,
        "workload" => "session_turn",
        "certainty" => "observed"
      }
    }
  end

  def project({:provider, context, %{type: type} = event, finished_at})
      when type in [:response_started, :response_completed, :response_failed] do
    request = context.request
    usage = event[:usage] || %{}
    {outcome, category, reason} = provider_result(type, event[:error])

    measurements =
      measure(Map.take(usage, [:input_tokens, :cached_tokens, :output_tokens, :reasoning_tokens]))

    observation = %{
      "event_type" => "provider_attempt",
      "subject" =>
        compact(%{
          "session_id" => identifier(context.session_id),
          "run_id" => identifier(request[:run_id]),
          "turn_id" => identifier(request[:turn_id]),
          "attempt_id" => identifier(request[:attempt_id]),
          "operation_id" => identifier(request[:step_id]),
          "generation" => measured(request[:incarnation])
        }),
      "correlation" => compact(%{"request_id" => identifier(request[:request_id])}),
      "result" =>
        compact(%{
          "phase" => Atom.to_string(type),
          "outcome" => outcome,
          "error_class" => category,
          "reason_code" => reason,
          "certainty" => "observed"
        }),
      "quality" => %{"usage_status" => if(measurements == [], do: "unknown", else: "derived")},
      "evidence" => evidence(nil, measurements)
    }

    if type == :response_started do
      observation
    else
      elapsed = measured(max(0, finished_at - context.started_at) * 1_000)
      if elapsed, do: Map.put(observation, "duration_us", elapsed), else: observation
    end
  end

  def project(
        {:tool, session_id, run_id, %{tool_call_id: invocation_id, result: result}, part_error}
      )
      when is_boolean(part_error) do
    {outcome, category, reason} = tool_result(part_error, result)

    %{
      "event_type" => "tool_attempt",
      "subject" =>
        compact(%{
          "session_id" => identifier(session_id),
          "run_id" => identifier(run_id),
          "tool_invocation_id" => identifier(invocation_id)
        }),
      "result" =>
        compact(%{
          "phase" => "tool_completed",
          "outcome" => outcome,
          "error_class" => category,
          "reason_code" => reason,
          "certainty" => "observed"
        })
    }
  end

  def project({:handoff, session_id, parent_run_id, child_run_id, attempt_id})
      when is_binary(parent_run_id) and is_binary(child_run_id) do
    %{
      "event_type" => "handoff",
      "subject" =>
        compact(%{
          "session_id" => identifier(session_id),
          "run_id" => identifier(child_run_id),
          "parent_run_id" => identifier(parent_run_id),
          "child_run_id" => identifier(child_run_id),
          "attempt_id" => identifier(attempt_id)
        }),
      "result" => %{"phase" => "child_prepared", "certainty" => "observed"}
    }
  end

  def project(_fact), do: nil

  defp run_entry("run.created", _), do: {"run_progress", nil, nil}
  defp run_entry("run.started", _), do: {"run_started", nil, nil}
  defp run_entry("run.waiting_approval", _), do: {"run_waiting", "waiting", "approval"}
  defp run_entry("run.sleeping", _), do: {"run_waiting", "waiting", "sleep"}
  defp run_entry(type, _) when type in @run_active, do: {"run_progress", nil, nil}

  defp run_entry(type, status) when type in @run_finished,
    do: {"run_finished", run_outcome(status), nil}

  defp run_outcome("completed"), do: "success"
  defp run_outcome("cancelled"), do: "cancelled"
  defp run_outcome(status) when status in ~w(failed timed_out), do: "failure"
  defp run_outcome(_), do: "unknown_outcome"

  defp provider_result(:response_started, _), do: {nil, nil, nil}
  defp provider_result(:response_completed, _), do: {"success", nil, nil}

  defp provider_result(:response_failed, error) do
    case error_code(error) do
      "cancelled" ->
        {"cancelled", "expected_control_flow", "cancelled"}

      "approval_required" ->
        {"rejected", "expected_control_flow", "approval_required"}

      "unknown_outcome" ->
        {"unknown_outcome", "unknown", "unknown_outcome"}

      class when class in ~w(validation forbidden unsupported_capability not_found) ->
        {"failure", "configuration_or_compatibility", class}

      class ->
        {"failure", "upstream_failure", class || "provider_failure"}
    end
  end

  defp tool_result(false, _), do: {"success", nil, nil}

  defp tool_result(true, result) do
    case error_code(result[:error]) do
      "cancelled" ->
        {"cancelled", "expected_control_flow", "cancelled"}

      class when class in ~w(forbidden approval_required) ->
        {"rejected", "expected_control_flow", class}

      "unknown_outcome" ->
        {"unknown_outcome", "unknown", "unknown_outcome"}

      class ->
        {"failure", "unknown", class || "tool_failure"}
    end
  end

  defp error_code(%{class: class}) when class in @optional_classes, do: Atom.to_string(class)
  defp error_code(%{status: status}) when status in 400..599, do: "http_#{status}"
  defp error_code(%{"status" => status}) when status in 400..599, do: "http_#{status}"

  defp error_code(<<"HTTP ", hundreds, tens, ones, ": ", _body::binary>>)
       when hundreds in ?4..?5 and tens in ?0..?9 and ones in ?0..?9,
       do: <<"http_", hundreds, tens, ones>>

  defp error_code(_), do: nil

  defp correlation(event) do
    compact(%{
      "correlation_id" => identifier(event.correlation_id),
      "causation_id" => identifier(event.causation_id)
    })
  end

  defp evidence(reference, measurements) do
    %{"measurements" => measurements, "references" => List.wrap(identifier(reference))}
  end

  defp measure(values) do
    for {name, value} <- values,
        number = measured(value),
        do: %{"name" => Atom.to_string(name), "value" => number}
  end

  defp measured(value) when is_integer(value) and value in 0..9_007_199_254_740_991, do: value
  defp measured(_), do: nil

  defp workload(kind) when kind in ~w(manual heartbeat dream schedule), do: kind
  defp workload(_), do: nil

  defp identifier(value) when is_binary(value) and byte_size(value) in 1..128 do
    if String.valid?(value), do: value
  end

  defp identifier(_), do: nil
  defp compact(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)
  defp timestamp(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp timestamp(_), do: nil
  defp put_time(report, %DateTime{} = date), do: Map.put(report, "occurred_at", timestamp(date))
  defp put_time(report, _), do: report

  defp valid_client_opts?(nil), do: false

  defp valid_client_opts?(opts) do
    case URI.parse(opts[:host_url]) do
      %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}
      when scheme in ~w(http https) and is_binary(host) and host != "" ->
        not is_nil(identifier(opts[:source_id]))

      _ ->
        false
    end
  end

  defp git_sha do
    case System.get_env("BACKPLANE_DIAGNOSTICS_GIT_SHA") do
      sha when is_binary(sha) ->
        if Regex.match?(~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/, sha), do: sha

      _ ->
        nil
    end
  end

  defp app_version(app) do
    case Application.spec(app, :vsn) do
      chars when is_list(chars) -> List.to_string(chars)
      _ -> nil
    end
  end
end
