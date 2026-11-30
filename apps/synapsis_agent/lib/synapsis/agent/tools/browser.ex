defmodule Synapsis.Agent.Tools.Browser do
  @moduledoc "Native access to the host's Chrome DevTools browser."

  @behaviour Backplane.AgentRuntime.ToolEffects
  alias Backplane.AgentRuntime.{Error, InputSchema, ToolCatalog, ToolEffects, ToolRegistry}
  alias Backplane.AgentRuntime.Codex.Session
  alias Synapsis.Agent.Tools.CatalogBinding
  alias Synapsis.Browser.{Actions, Host}

  @name "synapsis::browser"
  @revision 2
  @keys ~w(identity session_binding config)a
  @runtime_keys ~w(interact effect_deadline append_feedback emit catalog_snapshot stage_catalog
    request_new_context nested_dispatch nested_submit register_cancellation register_code_mode
    cancellation_coordinator resource_owner_pid goal goal_binding)a
  @read ~w(status doctor tabs snapshot screenshot text console requests errors)

  def names, do: [@name]
  def revision, do: @revision
  def permission_level(@name), do: :execute

  def bundles(identity, authority, selection, binding) do
    cond do
      @name not in selection ->
        {:ok, []}

      @name not in authority.grants ->
        failure(:forbidden, "Browser exceeds the parent authority ceiling")

      true ->
        context = %{
          identity: identity,
          session_binding: binding,
          config: config_fingerprint()
        }

        ceiling = %{
          authority
          | grants: [@name],
            tool_revisions: Map.take(authority.tool_revisions, [@name])
        }

        with {:ok, bundle} <-
               ToolCatalog.admit_batch([descriptor(context)], authority: ceiling, mode: :strict),
             do: {:ok, [bundle]}
    end
  end

  def classify(%{backend: __MODULE__, backend_context: context}, identity, operation) do
    with true <- identity === context.identity,
         {:ok, args, _command} <- invocation(context, operation) do
      resource =
        :crypto.hash(
          :sha256,
          :erlang.term_to_binary({context.session_binding.owner_id, context.config, args}, [
            :deterministic
          ])
        )
        |> Base.encode16(case: :lower)

      action = args["action"]

      {:ok,
       %{
         action: "browser." <> action,
         resource: "browser:" <> resource,
         permission_level: if(action in @read, do: :read, else: :execute)
       }}
    else
      false -> failure(:forbidden, "Browser invocation scope changed")
      error -> error
    end
  end

  def classify(_, _, _), do: failure(:validation, "Browser descriptor is unavailable")

  def tool_effect_timeout(%{tool_name: @name, tool_revision: @revision, arguments: arguments}, %{
        catalog_snapshot: %{registry: registry}
      }) do
    with {:ok, %{backend: __MODULE__, tool_revision: @revision}} <-
           ToolRegistry.lookup(registry, @name),
         {:ok, args} <- InputSchema.validate(schema(), arguments) do
      {:ok, Map.get(args, "timeout_ms", 30_000) + 5_000}
    else
      _ -> failure(:validation, "Invalid Browser action or timeout")
    end
  end

  def tool_effect_timeout(%{tool_name: @name}, _),
    do: failure(:validation, "Browser descriptor is unavailable")

  def tool_effect_timeout(_, _), do: :default

  @impl true
  def execute(%{backend_context: enriched} = operation) do
    context = Map.take(enriched, @keys)

    with {:ok, args, command} <- invocation(context, operation) do
      timeout = Map.get(args, "timeout_ms", 30_000)
      key = {context.session_binding.owner_pid, operation.invocation_id}

      with {:ok, result} <- Host.run(key, command, timeout, context.config),
           {:ok, payload} <- output(result) do
        {:ok, payload}
      end
    else
      {:error, %Error{} = error} -> ToolEffects.reject(operation, error)
    end
  end

  def execute(_), do: failure(:validation, "Browser context is unavailable")

  @impl true
  def cancel(%{backend_context: enriched} = operation) do
    context = Map.take(enriched, @keys)

    with :ok <- scoped(context, operation),
         {:ok, _owner} <- Session.validate(context.session_binding, operation),
         do: Host.cancel({context.session_binding.owner_pid, operation.invocation_id})
  end

  def cancel(_), do: failure(:validation, "Browser context is unavailable")

  def config_fingerprint(config \\ Synapsis.BuiltInTools.get()["browser"]),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(config, [:deterministic]))

  defp scoped(context, operation) do
    if operation[:tool_name] == @name and Map.keys(context) -- @keys == [] and
         Map.has_key?(context, :identity) and
         CatalogBinding.host(
           context,
           operation,
           __MODULE__,
           @revision,
           @runtime_keys,
           context.identity
         ) ==
           :ok,
       do: :ok,
       else: failure(:forbidden, "Browser invocation scope changed")
  end

  defp invocation(context, operation) do
    with :ok <- scoped(context, operation),
         {:ok, _owner} <- Session.validate(context.session_binding, operation),
         true <- context.config == config_fingerprint(),
         {:ok, args} <- InputSchema.validate(schema(), operation.arguments),
         {:ok, command} <- Actions.prepare(args["action"], Map.get(args, "args", %{})) do
      {:ok, args, command}
    else
      false -> failure(:forbidden, "Host Browser settings changed; prepare a new turn")
      error -> error
    end
  end

  defp descriptor(context) do
    %{
      tool_name: @name,
      tool_revision: @revision,
      description:
        "Control the host browser using Chrome DevTools Protocol. Browsing starts the configured browser on demand. " <>
          "tabs lists numeric page IDs. Use pageId for page operations; snapshot returns element UIDs for act. " <>
          "stop closes a browser launched by this host service.",
      schema: schema(),
      safety: %{read_only: false, retry_safe: false, parallel_safe: false},
      codex_exposure: :direct_model_only,
      backend: __MODULE__,
      backend_context: context
    }
  end

  defp schema do
    %{
      "type" => "object",
      "properties" => %{
        "action" => %{"type" => "string", "enum" => Actions.names()},
        "args" => %{
          "type" => "object",
          "additionalProperties" => true,
          "description" => Actions.instructions()
        },
        "timeout_ms" => %{"type" => "integer", "minimum" => 1, "maximum" => 120_000}
      },
      "required" => ["action"],
      "additionalProperties" => false
    }
  end

  defp output(blocks) when is_list(blocks) do
    content =
      Enum.map(blocks, fn
        %{"type" => "image", "data" => bytes, "mimeType" => mime} ->
          %{
            "type" => "image",
            "data" => %{"source" => "base64", "media_type" => mime, "data" => bytes}
          }

        other ->
          other
      end)

    bounded(%{content: content})
  end

  defp output(result) when is_map(result) do
    with {:ok, text} <- Synapsis.JSON.encode(result),
         do: bounded(%{content: text, structured: result})
  end

  defp bounded(payload) do
    case ToolEffects.validate_output(%{payload: payload}) do
      {:ok, _} ->
        {:ok, payload}

      {:error, _} ->
        {:ok,
         %{
           is_error: true,
           error:
             Error.new(
               :budget_exceeded,
               "Browser completed but its result exceeds the tool output budget"
             )
         }}
    end
  end

  defp failure(class, message), do: {:error, Error.new(class, message)}
end
