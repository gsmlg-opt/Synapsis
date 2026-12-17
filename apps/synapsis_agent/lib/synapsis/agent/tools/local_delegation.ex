defmodule Synapsis.Agent.Tools.LocalDelegation do
  @moduledoc """
  Opt-in native tools for delegating everyday development work to a running
  Codex or Sigma instance (design §1). Project assignments stay in Samgita.
  """
  @behaviour Backplane.AgentRuntime.ToolEffects

  alias Backplane.AgentRuntime.{Error, InputSchema}
  alias Synapsis.Agent.LocalTasks
  alias Synapsis.Agent.Tools.CatalogBinding

  @list "synapsis::local_agents_list"
  @start "synapsis::local_task_start"
  @status "synapsis::local_task_status"
  @interrupt "synapsis::local_task_interrupt"
  @names [@list, @start, @status, @interrupt]
  @context_keys ~w(session_id run_id incarnation catalog_revision primary?)a
  @native_keys ~w(interact effect_deadline append_feedback emit catalog_snapshot stage_catalog
    request_new_context nested_dispatch nested_submit register_cancellation register_code_mode
    cancellation_coordinator resource_owner_pid goal goal_binding)a
  @uuid %{"type" => "string", "format" => "uuid"}
  @prompt_limit 16_384

  def names, do: @names
  def permission_level(name) when name in [@status, @list], do: :read
  def permission_level(@start), do: :execute
  def permission_level(@interrupt), do: :write

  def descriptors(context) do
    with :ok <- valid_context(context) do
      {:ok,
       Enum.map(@names, fn name ->
         read = permission_level(name) == :read

         %{
           tool_name: name,
           tool_revision: 1,
           description: description(name),
           schema: schema(name),
           safety: %{read_only: read, retry_safe: read, parallel_safe: read},
           backend: __MODULE__,
           backend_context: context
         }
       end)}
    end
  end

  def classify(context, %{tool_name: name, arguments: args} = operation) when name in @names do
    with :ok <- valid_context(context),
         true <- context.primary?,
         :ok <- CatalogBinding.host(context, operation, __MODULE__, 1, @native_keys),
         {:ok, _} <- InputSchema.validate(schema(name), args),
         true <- valid_input?(name, args) do
      {action, target} =
        case name do
          @list -> {"local_agents.list", "agents"}
          @start -> {"local_task.start", args["agent_id"]}
          @status -> {"local_task.status", args["task_id"] || "recent"}
          @interrupt -> {"local_task.interrupt", args["task_id"]}
        end

      {:ok, %{action: action, resource: "session:#{context.session_id}:local:#{target}"}}
    else
      {:error, reason} -> failure(reason)
      _ -> failure(:invalid_input)
    end
  end

  def classify(_, _), do: failure(:invalid_input)

  @impl true
  def execute(%{backend_context: enriched} = operation) when is_map(enriched) do
    context = Map.take(enriched, @context_keys)

    with true <- Map.keys(enriched) -- (@context_keys ++ @native_keys) == [],
         {:ok, _} <-
           classify(context, CatalogBinding.classification_operation(operation, context)),
         {:ok, result} <- run(context.session_id, operation) do
      {:ok, %{content: Formata.JSON.encode!(result), structured: result}}
    else
      {:error, reason} -> failure(reason)
      _ -> failure(:invalid_input)
    end
  catch
    :exit, _ -> failure(:unknown_outcome)
  end

  def execute(_), do: failure(:invalid_input)

  # An accepted task has its own lifetime. Interrupt it by its session receipt.
  @impl true
  def cancel(_), do: :ok

  defp run(_, %{tool_name: @list}), do: LocalTasks.agents()

  defp run(session, %{tool_name: @start, arguments: args, invocation_id: id} = op)
       when is_binary(id) and id != "" do
    LocalTasks.start(session, args["agent_id"], args["prompt"], {op.run_id, op.incarnation, id})
  end

  defp run(session, %{tool_name: @status, arguments: %{"task_id" => id}}),
    do: LocalTasks.status(session, id)

  defp run(session, %{tool_name: @status}), do: LocalTasks.recent(session)

  defp run(session, %{tool_name: @interrupt, arguments: args}),
    do: LocalTasks.interrupt(session, args["task_id"])

  defp run(_, _), do: {:error, :invalid_input}

  defp description(@list),
    do: "List up to 50 running local Codex and Sigma agents by agent_id, name and kind."

  defp description(@start),
    do:
      "Delegate a self-contained development prompt in a fresh thread on a running local Codex or Sigma agent. Returns a task_id before completion. The result is announced here. Check local_task_status after uncertainty and never automatically resubmit."

  defp description(@status),
    do:
      "Read this conversation's delegated task by task_id, including its confirmed public result. Omit task_id for the ten newest task receipts. A recovery_required or unknown_outcome task may still be running."

  defp description(@interrupt),
    do:
      "Request interruption of this conversation's exact delegated task. Only the terminal interrupted status confirms it stopped."

  defp schema(name) do
    {properties, required} =
      case name do
        @list ->
          {%{}, []}

        @start ->
          {%{
             "agent_id" => @uuid,
             "prompt" => %{"type" => "string", "minLength" => 1, "maxLength" => @prompt_limit}
           }, ~w(agent_id prompt)}

        @status ->
          {%{"task_id" => @uuid}, []}

        @interrupt ->
          {%{"task_id" => @uuid}, ["task_id"]}
      end

    %{
      "type" => "object",
      "properties" => properties,
      "required" => required,
      "additionalProperties" => false
    }
  end

  defp valid_input?(@start, args),
    do:
      uuid?(args["agent_id"]) and String.trim(args["prompt"]) != "" and
        byte_size(args["prompt"]) <= @prompt_limit

  defp valid_input?(_, %{"task_id" => id}), do: uuid?(id)
  defp valid_input?(_, _), do: true

  defp valid_context(context) when is_map(context) do
    if Enum.sort(Map.keys(context)) == Enum.sort(@context_keys) and
         uuid?(context[:session_id]) and is_boolean(context[:primary?]) and
         is_binary(context[:run_id]) and byte_size(context.run_id) in 1..4096 and
         is_integer(context[:incarnation]) and context.incarnation > 0 and
         is_integer(context[:catalog_revision]) and context.catalog_revision > 0,
       do: :ok,
       else: failure(:invalid_input)
  end

  defp valid_context(_), do: failure(:invalid_input)
  defp uuid?(id), do: is_binary(id) and Ecto.UUID.cast(id) == {:ok, id}
  defp failure(%Error{} = error), do: {:error, error}

  defp failure(reason) do
    {class, code} =
      case reason do
        :invalid_input -> {:validation, "invalid_input"}
        :scope_mismatch -> {:forbidden, "scope_mismatch"}
        :not_found -> {:not_found, "not_found"}
        :not_running -> {:execution_failure, "not_running"}
        :conflict -> {:resource_conflict, "conflict"}
        :unknown_outcome -> {:unknown_outcome, "unknown_outcome"}
        _ -> {:execution_failure, "unavailable"}
      end

    {:error,
     Error.new(class, "Local delegation request could not be confirmed", details: %{code: code})}
  end
end
