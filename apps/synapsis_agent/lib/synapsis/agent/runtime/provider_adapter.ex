defmodule Synapsis.Agent.Runtime.ProviderAdapter do
  @moduledoc """
  Lazy Backplane conversation stream over the existing Synapsis HTTP adapter.

  Trusted context requires `:provider_config` and `:request_options`. Each native
  request supplies its current `:catalog_revision` and `:tools`, including an
  empty catalog after revocation; frozen context tools are never reused.
  Atom-keyed request options carry model/system instructions. Provider-state
  affinity is derived from the same config used by the host stream decoder.
  Optional `:stream_timeout` (default 300s, matching the provider HTTP stream
  receive timeout) is an absolute attempt deadline and
  `:output_limit` (default 1 MiB) bounds accumulated host event bytes. This adapter
  is used by session and daemon dispatch.

  A dedicated supervised relay isolates untagged provider messages, monitors its
  consumer, and owns a linked provider task. Early halt, timeout, consumer death,
  or abnormal relay termination stops the provider task as well.
  """
  @behaviour Backplane.AgentRuntime.ConversationAdapter

  alias Backplane.AgentRuntime.Error
  alias Synapsis.Agent.Diagnostics
  alias Synapsis.Agent.Runtime.{ProviderEvents, ProviderMessages}
  alias Synapsis.Provider.Adapter

  # A long reply streams for minutes; 30s cut every long answer mid-stream.
  @stream_timeout 300_000

  @impl true
  def stream(request, context) do
    Stream.resource(fn -> start(request, context) end, &next/1, &close/1)
  end

  defp start(request, context) do
    owner = self()
    token = make_ref()
    timeout = Map.get(context, :stream_timeout, @stream_timeout)
    limit = Map.get(context, :output_limit, 1_048_576)
    diagnostics = Diagnostics.provider_context(request, context, now())

    if is_integer(timeout) and timeout > 0 and is_integer(limit) and limit > 0 do
      task =
        Task.Supervisor.async_nolink(Synapsis.Provider.TaskSupervisor, fn ->
          relay(owner, token, request, context, timeout, limit)
        end)

      %{
        task: task,
        token: token,
        done: false,
        deadline: now() + timeout,
        diagnostics: diagnostics
      }
    else
      %{
        error:
          Error.new(:validation, "Stream timeout and output limit must be positive integers"),
        diagnostics: diagnostics
      }
    end
  end

  defp next(%{done: true} = state), do: {:halt, state}
  defp next(%{error: error} = state), do: deliver(failed(error), state)

  defp next(state) do
    if now() >= state.deadline,
      do: deliver(failed(Error.new(:timeout, "Provider attempt timed out")), state),
      else: receive_event(state)
  end

  defp receive_event(%{task: task, token: token} = state) do
    receive do
      {__MODULE__, ^token, event} ->
        deliver(event, state)

      {ref, _result} when ref == task.ref ->
        next(state)

      {:DOWN, ref, :process, _, _reason} when ref == task.ref ->
        deliver(
          failed(Error.new(:execution_failure, "Provider relay ended without a terminal event")),
          state
        )
    after
      max(state.deadline - now(), 0) ->
        deliver(failed(Error.new(:timeout, "Provider attempt timed out")), state)
    end
  end

  defp deliver(event, state) do
    if event.type in [:response_started, :response_completed, :response_failed] do
      Diagnostics.observe({:provider, state.diagnostics, event, now()})
    end

    {[event], Map.put(state, :done, event.type in [:response_completed, :response_failed])}
  end

  defp close(%{task: task, token: token}) do
    Task.shutdown(task, :brutal_kill)
    flush(token)
  end

  defp close(_), do: :ok

  defp relay(owner, token, request, context, timeout, limit) do
    owner_ref = Process.monitor(owner)
    deadline = now() + timeout
    config = Map.fetch!(context, :provider_config)

    options =
      context
      |> Map.fetch!(:request_options)
      |> Map.put(:provider_type, config[:type] || config["type"])
      |> Map.put(:base_url, config[:base_url] || config["base_url"])
      |> Map.put(:endpoint, config[:base_url] || config["base_url"])
      |> Map.put(
        :provider_name,
        config[:provider_name] || config["provider_name"] || config[:name] || config["name"]
      )
      |> Map.put(:account, config[:account] || config["account"])
      |> Map.put(:workspace, config[:workspace] || config["workspace"])

    with :ok <- current_catalog(request, context),
         {:ok, tools} <- request_tools(request),
         {:ok, messages} <-
           ProviderMessages.to_host(request.messages, Map.get(context, :image_payloads, %{})),
         {:ok, wire} <- Adapter.format_request(messages, tools, options),
         {:ok, handle} <- Adapter.stream(wire, config, link: true) do
      try do
        emit(
          owner,
          token,
          Map.merge(
            Map.take(
              request,
              [:run_id, :incarnation, :turn_id, :step_id, :attempt_id]
            ),
            %{type: :response_started}
          )
        )

        forward(owner, owner_ref, token, handle, ProviderEvents.new(), deadline, limit)
      after
        Adapter.cancel(handle)
        Process.demonitor(handle.ref, [:flush])
      end
    else
      {:error, error} -> emit(owner, token, failed(error))
    end
  end

  defp current_catalog(request, %{tool_context_resolver: resolver, catalog_snapshot: catalog})
       when is_function(resolver, 2),
       do: validate_catalog(resolver, [request, catalog])

  defp current_catalog(request, %{tool_context_resolver: resolver})
       when is_function(resolver, 1),
       do: validate_catalog(resolver, [request])

  defp current_catalog(_request, context) when not is_map_key(context, :tool_context_resolver),
    do: :ok

  defp current_catalog(_, _),
    do: {:error, Error.new(:validation, "Provider catalog resolver is invalid")}

  defp validate_catalog(resolver, arguments) do
    case apply(resolver, arguments) do
      {:ok, _validated} -> :ok
      {:error, error} -> {:error, error}
    end
  catch
    :exit, {:timeout, _call} ->
      {:error, Error.new(:timeout, "Provider catalog validation timed out")}

    :exit, _reason ->
      {:error, Error.new(:execution_failure, "Provider catalog validation is unavailable")}
  end

  defp request_tools(%{catalog_revision: revision, tools: tools})
       when is_integer(revision) and revision > 0 and is_list(tools) do
    cond do
      Enum.any?(
        tools,
        &(is_map(&1) and Map.get(&1, :type) not in [nil, :function, "function", :custom, "custom"])
      ) ->
        {:error, Error.new(:unsupported_capability, "Provider tool declaration is unsupported")}

      not Enum.all?(tools, &valid_tool?/1) ->
        {:error, Error.new(:validation, "Provider catalog requires valid tool definitions")}

      length(Enum.uniq_by(tools, & &1.name)) != length(tools) ->
        {:error, Error.new(:validation, "Provider catalog tool names must be unique")}

      true ->
        {:ok, tools}
    end
  end

  defp request_tools(_),
    do: {:error, Error.new(:validation, "Provider request requires its current catalog")}

  defp valid_tool?(%{type: type, name: name, description: description} = tool)
       when type in [:custom, "custom"] do
    is_binary(name) and String.valid?(name) and String.trim(name) != "" and
      is_binary(description) and
      match?(
        {:ok, _},
        Backplane.AiProtocol.ToolDefinition.new(%{
          name: Synapsis.Provider.ToolName.encode(name),
          description: description,
          input_kind: :custom,
          input_schema: Map.get(tool, :parameters),
          format: Map.get(tool, :format)
        })
      )
  end

  defp valid_tool?(tool), do: function_tool?(tool)

  defp function_tool?(%{name: name, description: description, parameters: parameters}) do
    is_binary(name) and String.valid?(name) and String.trim(name) != "" and
      is_binary(description) and is_map(parameters)
  end

  defp function_tool?(_), do: false

  defp forward(owner, owner_ref, token, handle, state, deadline, remaining) do
    if now() >= deadline do
      emit(owner, token, failed(Error.new(:timeout, "Provider attempt timed out")))
    else
      receive_provider(owner, owner_ref, token, handle, state, deadline, remaining)
    end
  end

  defp receive_provider(owner, owner_ref, token, handle, state, deadline, remaining) do
    receive do
      {:DOWN, ^owner_ref, :process, ^owner, _} ->
        :ok

      {:provider_chunk, event} ->
        remaining = remaining - :erlang.external_size(event)

        if remaining < 0 do
          emit(
            owner,
            token,
            failed(Error.new(:budget_exceeded, "Provider stream output limit exceeded"))
          )
        else
          case ProviderEvents.push(state, event) do
            {:ok, events, state} ->
              Enum.each(events, &emit(owner, token, &1))
              forward(owner, owner_ref, token, handle, state, deadline, remaining)

            {:error, error} ->
              emit(owner, token, failed(error))
          end
        end

      :provider_done ->
        case ProviderEvents.finish(state) do
          {:ok, event} ->
            if event[:usage], do: emit(owner, token, %{type: :usage_updated, usage: event.usage})
            emit(owner, token, event)

          {:error, error} ->
            emit(owner, token, failed(error))
        end

      {:provider_error, error} ->
        emit(owner, token, failed(error))

      {ref, _result} when ref == handle.ref ->
        forward(owner, owner_ref, token, handle, state, deadline, remaining)

      {:DOWN, ref, :process, _, _reason} when ref == handle.ref ->
        emit(
          owner,
          token,
          failed(Error.new(:execution_failure, "Provider ended without terminal event"))
        )
    after
      max(deadline - now(), 0) ->
        emit(owner, token, failed(Error.new(:timeout, "Provider attempt timed out")))
    end
  end

  defp emit(owner, token, event), do: send(owner, {__MODULE__, token, event})
  defp failed(error), do: %{type: :response_failed, error: error}
  defp now, do: System.monotonic_time(:millisecond)

  defp flush(token) do
    receive do
      {__MODULE__, ^token, _} -> flush(token)
    after
      0 -> :ok
    end
  end
end
