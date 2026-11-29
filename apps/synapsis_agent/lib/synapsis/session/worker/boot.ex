defmodule Synapsis.Session.Worker.Boot do
  @moduledoc "Handles Worker initialization: session loading and idle metadata."

  alias Synapsis.Session
  alias Synapsis.Session.Store
  alias Synapsis.Session.Worker.Config
  alias Synapsis.Agent.Graphs.CodingLoop

  @transient_statuses ~w(streaming tool_executing)

  @doc """
  Load the session and initialize idle compatibility metadata.
  The graph slot is always nil; turn execution belongs to the native runtime.

  Returns `{session, agent, provider_config, graph, engine_state, engine_ctx, project_path}`
  or `{:stop, reason}`.
  """
  def load_and_boot(session_id, _opts \\ []) do
    case with(
           :ok <- Synapsis.Session.TitleStore.cancel_pending(session_id),
           {:ok, meta} <- Store.get_meta(session_id),
           do: Synapsis.Session.Titles.project(meta)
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
    Phoenix.PubSub.subscribe(Synapsis.PubSub, "session:#{session_id}")

    with {:ok, session, agent, provider, provider_config} <-
           resolve_boot_defaults(session),
         workspace_path = normalize_workspace_path(agent[:workspace_path]),
         {:ok, workspace_path} <- ensure_workspace_path(workspace_path) do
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

  defp normalize_workspace_path(path) when is_binary(path) and path != "", do: Path.expand(path)
  defp normalize_workspace_path(_), do: File.cwd!()

  @doc false
  def ensure_workspace_path(path) when is_binary(path) do
    case File.mkdir_p(path) do
      :ok -> {:ok, path}
      {:error, reason} -> {:error, {:workspace_unavailable, path, reason}}
    end
  end
end
