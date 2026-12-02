defmodule Synapsis.Session.Worker.Boot do
  @moduledoc "Handles Worker initialization: session loading and idle metadata."

  alias Synapsis.Session
  alias Synapsis.Session.Store
  alias Synapsis.Session.Worker.Config
  alias Synapsis.Agent.Graphs.CodingLoop
  alias Synapsis.Agent.WorkspaceFiles

  require Logger

  @transient_statuses ~w(streaming tool_executing)

  @doc """
  Load the session and initialize idle compatibility metadata.
  The graph slot is always nil; turn execution belongs to the native runtime.

  Returns `{session, agent, provider_config, graph, engine_state, engine_ctx, project_path}`
  or `{:stop, reason}`.
  """
  def load_and_boot(session_id, _opts \\ []) do
    # Queue updates that arrive while the initial title is being loaded.
    Phoenix.PubSub.subscribe(Synapsis.PubSub, "session:#{session_id}")

    case with(
           :ok <- Synapsis.Session.TitleStore.cancel_pending(session_id),
           {:ok, meta} <- Store.get_meta(session_id),
           do: Synapsis.Session.Titles.project(session_id, meta)
         ) do
      {:error, :not_found} -> {:stop, {:error, :session_not_found}}
      {:ok, meta} -> boot(reset_transient_status(Session.from_meta(meta)), session_id)
      {:error, reason} -> {:stop, reason}
    end
  end

  defp reset_transient_status(%Session{status: status, id: id} = session)
       when status in @transient_statuses do
    updated = %{session | status: "idle"}
    Store.put_meta(id, Session.to_meta(updated))
    updated
  end

  defp reset_transient_status(session), do: session

  defp boot(%Session{config: %{"agent_kind" => kind}}, _session_id)
       when kind in ["voice", "host_voice"],
       do: {:stop, :voice_session_required}

  defp boot(session, session_id) do
    Process.flag(:trap_exit, true)

    with {:ok, session, agent, provider, provider_config} <-
           resolve_boot_defaults(session),
         {:ok, workspace_path} <- ensure_workspace_path(agent[:workspace_path]) do
      engine_state =
        %{session_id: session_id, provider_config: provider_config, agent_config: agent}
        |> CodingLoop.initial_state()
        |> Map.put(:awaiting_input, true)

      engine_ctx = %{
        provider: provider,
        model: agent[:model] || session.model,
        project_path: workspace_path,
        memory_context: (session.config || %{})["memory_context"] != false,
        agent_id: session.agent || agent[:name] || "main"
      }

      Synapsis.Memory.Writer.subscribe_session(session_id)

      {session, agent, provider_config, nil, engine_state, engine_ctx, workspace_path}
    else
      {:error, {:workspace_unavailable, _path, _reason} = reason} ->
        {:stop, reason}

      {:error, reason} ->
        {:stop, {:graph_build_failed, reason}}
    end
  end

  # Keep an unavailable selection recoverable through the idle model selector.
  # Turn admission still rejects it in Config.refresh_agent_defaults/1.
  defp resolve_boot_defaults(session) do
    case Config.resolve_session_defaults(session) do
      {:error, reason} when reason in [:provider_unavailable, :model_unavailable] ->
        agent = Config.resolve_agent(session) |> Map.put(:model_unavailable, reason)
        {:ok, session, agent, session.provider, %{}}

      result ->
        result
    end
  end

  @doc false
  def ensure_workspace_path(path) when is_binary(path) and path != "" do
    root = Path.expand(path)

    case WorkspaceFiles.bootstrap(root) do
      {:ok, failures} ->
        Enum.each(failures, fn {name, reason} ->
          Logger.warning("agent_workspace_file_bootstrap_failed",
            workspace: root,
            file: name,
            reason: inspect(reason)
          )
        end)

        {:ok, root}

      {:error, reason} ->
        {:error, {:workspace_unavailable, root, reason}}
    end
  end

  def ensure_workspace_path(path), do: {:error, {:workspace_unavailable, path, :invalid_input}}
end
