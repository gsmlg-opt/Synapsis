defmodule Synapsis.Sessions do
  @moduledoc "Public API for session management."

  # Worker lives in synapsis_agent (compiled after synapsis_core)
  # DebugStore lives in synapsis_server (compiled after synapsis_core)
  @compile {:no_warn_undefined,
            [Synapsis.Session.Worker, Synapsis.VoiceSession, SynapsisServer.DebugStore]}

  # ADR-006 C4: sessions persist in the node-local Concord store (Session.Store),
  # not Postgres. `meta` holds the session fields; messages are durable turns.
  alias Synapsis.{Session, Message}
  alias Synapsis.Session.{Store, Titles}

  @transient_statuses ~w(streaming tool_executing)
  @stale_transient_status_after_seconds 120
  @wake_blank ~r/\A[\x{0009}-\x{000D}\x{0020}\x{00A0}\x{1680}\x{2000}-\x{200A}\x{2028}\x{2029}\x{202F}\x{205F}\x{3000}\x{FEFF}]*\z/u

  def create(agent_name \\ "main", opts \\ %{}) do
    agent = opts[:agent] || agent_name || "main"
    agent_config = Synapsis.Agent.Resolver.resolve(agent)
    config = opts[:config] || %{}
    voice? = agent_config.kind in [:voice, :host_voice]

    {provider, model, config} =
      if voice? do
        {agent_config.provider, agent_config.voice_model,
         config
         |> Map.drop(["provider_id", "model_id"])
         |> Map.put("agent_kind", to_string(agent_config.kind))}
      else
        provider = opts[:provider] || agent_config.provider || default_provider(config, agent)
        model = opts[:model] || agent_config.model || default_model(config, provider, agent)

        {provider, model,
         model_selection_config(Map.delete(config, "agent_kind"), provider, model)}
      end

    config = if opts[:interactive] == true, do: Map.put(config, "interactive", true), else: config

    attrs = %{
      provider: provider,
      model: model,
      agent: agent,
      title: opts[:title],
      config: config,
      debug: opts[:debug] || false
    }

    now = DateTime.utc_now()
    changeset = Session.changeset(%Session{}, attrs)

    if changeset.valid? and
         if(voice?, do: agent_config.enabled, else: creation_model_available?(provider, model)) do
      session =
        changeset
        |> Ecto.Changeset.apply_changes()
        |> then(&%{&1 | inserted_at: now, updated_at: now})

      if agent_config.kind == :host_voice do
        open_host_session(%{session | id: agent_config.id}, agent_config.permission_mode)
      else
        session_runtime = opts[:session_runtime] || Synapsis.Session.DynamicSupervisor
        persist_and_start_session(%{session | id: Ecto.UUID.generate()}, agent, session_runtime)
      end
    else
      if changeset.valid?, do: {:error, :model_unavailable}, else: {:error, changeset}
    end
  end

  # The Agent's immutable UUID is also its session key. The transaction only
  # initializes a fresh key, even when two callers arrive together.
  defp open_host_session(session, permission_mode) do
    case Store.get_meta(session.id) do
      {:ok, meta} ->
        existing_host_session(session, meta)

      {:error, :not_found} ->
        attrs =
          Synapsis.Tool.Permission.config_for_mode(permission_mode,
            interactive: interactive?(session)
          )

        permission =
          struct!(
            Synapsis.SessionPermission,
            Map.merge(attrs, %{session_id: session.id, tool_contract_version: 1})
          )

        case Store.initialize_session(
               session.id,
               Session.to_meta(session),
               Map.from_struct(permission)
             ) do
          :ok ->
            {:ok, session}

          {:error, :already_exists} ->
            with {:ok, meta} <- Store.get_meta(session.id),
                 do: existing_host_session(session, meta)

          error ->
            error
        end

      error ->
        error
    end
  end

  defp existing_host_session(session, meta) do
    existing = Session.from_meta(meta)

    if host_voice?(existing) and existing.agent == session.agent do
      with {:ok, projected} <- Titles.project(session.id, meta),
           do: {:ok, with_messages(Session.from_meta(projected))}
    else
      {:error, :session_identity_conflict}
    end
  end

  defp creation_model_available?(provider, model) do
    case Synapsis.Providers.get_runtime_by_name(provider) do
      {:ok, record} -> Synapsis.Providers.model_runtime_available?(record, model)
      {:error, :provider_unavailable} -> false
      {:error, :not_found} -> true
    end
  end

  defp model_selection_config(config, provider, model) do
    with {:ok, connection} <- Synapsis.Providers.get_by_name(provider),
         {:ok, record} <- Synapsis.Models.get_by_identity(connection.id, model) do
      config |> Map.put("provider_id", connection.id) |> Map.put("model_id", record.id)
    else
      _ -> config |> Map.delete("provider_id") |> Map.delete("model_id")
    end
  end

  def get(session_id) do
    with {:ok, meta} <- Store.get_meta(session_id),
         {:ok, meta} <- Titles.project(session_id, meta) do
      {:ok, with_messages(Session.from_meta(meta))}
    end
  end

  def recover_stale_transient_status(%Session{} = session, opts \\ []) do
    after_seconds = Keyword.get(opts, :after_seconds, @stale_transient_status_after_seconds)

    if stale_transient_status?(session, after_seconds) do
      with {:ok, attrs} <- stale_transient_recovery_attrs(session) do
        updated = persist_update(session, attrs)
        restart_session_worker(updated.id)
        {:ok, with_messages(updated)}
      end
    else
      {:ok, session}
    end
  end

  def recover_unsupported_provider_model(%Session{} = session) do
    with {:ok, {provider, model}} <- recoverable_provider_model(session) do
      if provider == session.provider and model == session.model do
        {:ok, session}
      else
        updated = persist_update(session, %{provider: provider, model: model})
        restart_session_worker(updated.id)
        {:ok, with_messages(updated)}
      end
    end
  end

  def list(agent_name, opts \\ []) do
    list_by_agent(agent_name, opts)
  end

  def list_by_agent(agent_name, opts \\ []) do
    limit = Keyword.get(opts, :limit, 20)

    with {:ok, sessions} <- all_sessions(&(&1 == agent_name)) do
      {:ok, sessions |> sort_recent() |> Enum.take(limit)}
    end
  end

  def list_sidebar(agent_name, limit) do
    with {:ok, metas} <- matching_metas(&(&1 == agent_name), with_archive: true),
         metas = Enum.reject(metas, &monitor_execution?/1),
         {:ok, metas} <- Titles.project_many(metas) do
      {archived, active} = Enum.split_with(metas, & &1[:archived])
      {:ok, sidebar_group(active, limit), sidebar_group(archived, limit)}
    end
  end

  # Monitor transcripts are opened from run history. Exclude them before
  # projecting titles and taking the most recent chats.
  defp monitor_execution?({_id, meta}) do
    match?(
      %{"daemon_run_id" => id, "daemon_run_delivery" => "on_change"} when is_binary(id),
      meta[:config] || meta["config"]
    )
  end

  @doc "Recent unarchived text chats, excluding detached runs before applying the limit."
  def notification_chats(agent_name) do
    with {:ok, metas} <- matching_metas(&(&1 == agent_name), with_archive: true) do
      chats =
        metas
        |> Enum.filter(fn {_id, meta} ->
          notification_chat?(Session.from_meta(meta)) and meta[:archived] != true
        end)
        |> Enum.sort_by(
          fn {_id, meta} ->
            meta[:updated_at] || meta["updated_at"] || ~U[1970-01-01 00:00:00Z]
          end,
          {:desc, DateTime}
        )
        |> Enum.take(50)

      with {:ok, projected} <- Titles.project_many(chats) do
        {:ok, Enum.map(projected, &Session.from_meta/1)}
      end
    end
  end

  @doc "Recheck a selected chat without scanning all sessions or loading the transcript."
  def notification_chat?(agent_name, id) when is_binary(id) do
    with {:ok, ^id} <- Ecto.UUID.cast(id),
         {:ok, meta} <- Store.get_meta(id, timeout: 5_000),
         true <- meta_agent(meta) == agent_name and notification_chat?(Session.from_meta(meta)),
         :not_found <- Store.value_snapshot(id, "archived") do
      true
    else
      _ -> false
    end
  end

  def notification_chat?(_, _), do: false

  defp notification_chat?(session) do
    interactive?(session) and not voice?(session) and is_nil(session.config["daemon_run_id"])
  end

  defp sidebar_group(metas, limit) do
    metas |> Enum.map(&Session.from_meta/1) |> sort_recent() |> Enum.take(limit)
  end

  def set_archived(%Session{id: id} = session, archived?) when is_boolean(archived?) do
    if host_voice?(session),
      do: {:error, :fixed_host_session},
      else: Store.set_archived(id, archived?)
  end

  def count_by_agent_names(agent_names) when is_list(agent_names) do
    with {:ok, metas} <- matching_metas(&(&1 in agent_names)) do
      Enum.frequencies_by(metas, fn {_id, meta} -> meta_agent(meta) end)
    end
  end

  def recent(opts \\ []) do
    limit = Keyword.get(opts, :limit, 10)
    agent = Keyword.get(opts, :agent)

    with {:ok, sessions} <- all_sessions(&(agent in [nil, false] or &1 == agent)) do
      sessions |> sort_recent() |> Enum.take(limit)
    end
  end

  def delete(session_id) do
    result =
      case Store.get_meta(session_id) do
        {:error, :not_found} ->
          {:error, :not_found}

        {:ok, meta} ->
          if host_voice?(Session.from_meta(meta)) do
            {:error, :fixed_host_session}
          else
            with :ok <- stop_before_delete(session_id),
                 :ok <- Store.delete_session(session_id),
                 do: {:ok, session_id}
          end

        {:error, reason} ->
          {:error, reason}
      end

    if match?({:ok, _}, result) do
      Synapsis.VoiceSession.delete(session_id)
      clear_debug_entries(session_id)
    end

    result
  end

  defp stop_before_delete(session_id) do
    Synapsis.VoiceSession.delete(session_id)

    case Synapsis.Session.DynamicSupervisor.stop_session(session_id) do
      :ok -> :ok
      {:error, :not_found} -> :ok
      error -> error
    end
  end

  def update_title(session_id, title) do
    with {:ok, _state} <- Titles.manual(session_id, title), do: get(session_id)
  end

  def update_debug(session_id, enabled) when is_boolean(enabled) do
    case update_meta_field(session_id, %{debug: enabled}) do
      {:ok, _session} = ok ->
        unless enabled, do: clear_debug_entries(session_id)
        ok

      other ->
        other
    end
  end

  # ── Concord-backed helpers ─────────────────────────────────────────────────

  defp all_sessions(agent_matches?) do
    with {:ok, metas} <- matching_metas(agent_matches?),
         {:ok, metas} <- Titles.project_many(metas) do
      {:ok, Enum.map(metas, &Session.from_meta/1)}
    end
  end

  defp matching_metas(agent_matches?, opts \\ []) do
    with {:ok, metas} <- Store.list_metas([{:with_ids, true} | opts]) do
      {:ok, Enum.filter(metas, fn {_id, meta} -> agent_matches?.(meta_agent(meta)) end)}
    end
  end

  defp meta_agent(meta), do: Map.get(meta, :agent, Map.get(meta, "agent"))

  defp sort_recent(sessions) do
    Enum.sort_by(sessions, & &1.updated_at, fn a, b ->
      DateTime.compare(a || ~U[1970-01-01 00:00:00Z], b || ~U[1970-01-01 00:00:00Z]) != :lt
    end)
  end

  defp with_messages(%Session{} = session),
    do: %{session | messages: get_messages(session.id)}

  # Ordinary creation retains its existing cleanup path. Suggested acceptance
  # uses the atomic fresh initialization helper above and never rolls back here.
  defp persist_and_start_session(session, agent, session_runtime) do
    result =
      protect_operation(fn ->
        with :ok <- Store.put_meta(session.id, Session.to_meta(session)),
             :ok <- Titles.initialize(session.id, session.title),
             {:ok, _permission} <- apply_agent_permission(session, agent),
             :ok <- start_session_runtime(session, session_runtime),
             {:ok, effective_session} <- get(session.id) do
          {:ok, effective_session}
        end
      end)

    case result do
      {:ok, _session} = success ->
        success

      {:error, reason} = error ->
        case cleanup_failed_create(session.id, session_runtime) do
          :ok ->
            error

          {:error, cleanup_reason} ->
            {:error, {:session_create_failed, reason, {:cleanup_failed, cleanup_reason}}}
        end
    end
  end

  def voice?(%Session{config: %{"agent_kind" => kind}}), do: kind in ["voice", "host_voice"]
  def voice?(_), do: false

  def host_voice?(%Session{config: %{"agent_kind" => "host_voice"}}), do: true
  def host_voice?(_), do: false

  @doc "Whether a former conversation can only be viewed under the current Agent configuration."
  def host_history?(%Session{id: session_id} = session, %{kind: :host_voice, id: agent_id}),
    do: session_id != agent_id or not host_voice?(session)

  def host_history?(session, _agent), do: host_voice?(session)

  defp start_session_runtime(session, runtime) do
    if voice?(session) do
      :ok
    else
      case runtime.start_session(session.id) do
        {:ok, _pid} -> :ok
        error -> error
      end
    end
  end

  defp protect_operation(fun) do
    fun.()
  rescue
    exception -> {:error, {:exception, exception.__struct__, Exception.message(exception)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp cleanup_failed_create(session_id, session_runtime) do
    stop_result = protect_operation(fn -> session_runtime.stop_session(session_id) end)
    delete_result = protect_operation(fn -> Store.delete_session(session_id) end)

    quarantine_result =
      protect_operation(fn -> Synapsis.Session.Quarantine.clear(session_id) end)

    case {stop_result, delete_result, quarantine_result} do
      {stop, :ok, :ok} when stop in [:ok, {:error, :not_found}] ->
        :ok

      results ->
        {:error, results}
    end
  end

  defp persist_update(%Session{} = session, attrs) do
    updated = session |> Map.merge(Map.new(attrs)) |> Map.put(:updated_at, DateTime.utc_now())
    Store.put_meta(updated.id, Session.to_meta(updated))
    updated
  end

  defp update_meta_field(session_id, attrs) do
    with {:ok, meta} <- Store.get_meta(session_id),
         updated = meta |> Map.merge(attrs) |> Map.put(:updated_at, DateTime.utc_now()),
         :ok <- Store.put_meta(session_id, updated) do
      get(session_id)
    end
  end

  defp clear_debug_entries(session_id) do
    if Code.ensure_loaded?(SynapsisServer.DebugStore) and
         Process.whereis(SynapsisServer.DebugStore) != nil do
      SynapsisServer.DebugStore.clear_entries(session_id)
    end
  end

  def send_message(session_id, %{content: content, images: images}) when is_list(images) do
    image_parts = encode_image_paths(images)

    ensure_session_running(session_id)
    Synapsis.Session.Worker.send_message(session_id, content, image_parts)
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  def send_message(session_id, %{content: content}) do
    send_message(session_id, content)
  end

  def send_message(session_id, content) when is_binary(content) do
    ensure_session_running(session_id)
    Synapsis.Session.Worker.send_message(session_id, content)
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  def send_message(session_id, %{content: content, images: images}, input_context)
      when is_list(images) and is_map(input_context) do
    send_message(session_id, content, encode_image_paths(images), input_context)
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  def send_message(session_id, %{content: content}, input_context) when is_map(input_context) do
    send_message(session_id, content, input_context)
  end

  def send_message(session_id, content, input_context)
      when is_binary(content) and is_map(input_context) do
    send_message(session_id, content, [], input_context)
  end

  def send_message(session_id, content, image_parts)
      when is_binary(content) and is_list(image_parts) do
    if Enum.all?(image_parts, &match?(%Synapsis.Part.Image{}, &1)) do
      with :ok <- ensure_session_running(session_id),
           do: Synapsis.Session.Worker.send_message(session_id, content, image_parts)
    else
      {:error, :invalid_image_parts}
    end
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  @doc "Send a prompt with explicit provenance captured by a trusted host ingress."
  def send_message(session_id, content, image_parts, input_context)
      when is_binary(content) and is_list(image_parts) do
    with :ok <- Synapsis.Session.InputContext.validate(input_context, session_id),
         true <- Enum.all?(image_parts, &match?(%Synapsis.Part.Image{}, &1)),
         :ok <- ensure_session_running(session_id) do
      Synapsis.Session.Worker.send_message(session_id, content, image_parts, input_context)
    else
      false -> {:error, :invalid_image_parts}
      error -> error
    end
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  def steer_message(session_id, content) when is_binary(content) do
    ensure_session_running(session_id)
    Synapsis.Session.Worker.steer_message(session_id, content)
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  @doc "Drop one queued prompt before it starts."
  def remove_queued_input(session_id, input_id) when is_binary(input_id) do
    ensure_session_running(session_id)
    Synapsis.Session.Worker.remove_queued_input(session_id, input_id)
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  @doc "Move one queued text prompt into the running turn as a steer."
  def steer_queued_input(session_id, input_id) when is_binary(input_id) do
    ensure_session_running(session_id)
    Synapsis.Session.Worker.steer_queued_input(session_id, input_id)
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  def cancel(session_id) do
    Synapsis.Session.Worker.cancel(session_id)
  end

  def retry(session_id) do
    ensure_session_running(session_id)
    Synapsis.Session.Worker.retry(session_id)
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  @doc """
  Regenerates the assistant message `message_id`: truncates the transcript
  back to before that reply and re-runs the agent loop. Valid only while the
  session is idle.
  """
  def regenerate(session_id, message_id) do
    ensure_session_running(session_id)
    Synapsis.Session.Worker.regenerate(session_id, message_id)
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  def switch_agent(session_id, agent_name) do
    ensure_session_running(session_id)
    Synapsis.Session.Worker.switch_agent(session_id, agent_name)
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  def switch_model(session_id, provider_name, model) do
    ensure_session_running(session_id)
    Synapsis.Session.Worker.switch_model(session_id, provider_name, model)
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  def approve_tool(session_id, tool_use_id) do
    Synapsis.Session.Worker.approve_tool(session_id, tool_use_id)
  end

  def deny_tool(session_id, tool_use_id) do
    Synapsis.Session.Worker.deny_tool(session_id, tool_use_id)
  end

  def get_messages(session_id, opts \\ []) do
    messages =
      session_id
      |> Message.list_by_session()
      |> Enum.with_index(&ensure_message_id(&1, session_id, &2))

    case Keyword.get(opts, :limit) do
      nil -> messages
      limit -> Enum.take(messages, limit)
    end
  end

  @doc "Read one durable message with the same identity as the full transcript."
  def get_message_at(session_id, index) do
    with {:ok, message} <- Message.get_by_index(session_id, index) do
      {:ok, ensure_message_id(message, session_id, index)}
    end
  end

  # Earlier forks and imports stored turns without IDs. Include the position
  # and content so repeated prompts are distinct and stale references fail.
  defp ensure_message_id(%Message{id: nil} = message, session_id, index) do
    key = :erlang.term_to_binary({session_id, index, message}, [:deterministic])
    id = Base.url_encode64(:crypto.hash(:sha256, key), padding: false)
    %{message | id: "legacy-" <> id}
  end

  defp ensure_message_id(message, _session_id, _index), do: message

  @doc "Return the newest bounded messages in chronological order."
  @spec get_recent_messages(String.t(), keyword()) :: [Message.t()]
  def get_recent_messages(session_id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 20)
    Message.list_recent_by_session(session_id, limit)
  end

  @doc "Read bounded role-and-text automation context from this exact source session."
  def automation_context(session_id, opts \\ []),
    do: Synapsis.Session.Worker.automation_context(session_id, opts)

  @doc """
  Append a completed assistant result through the original session owner.

  An active turn returns `:deferred` only after durable admission. Idle delivery
  awaits atomic transcript and receipt persistence and starts no provider turn.
  With `:run_id`, redelivery returns the same message UUID, including after restart;
  callers without a Run ID retain independent explicit append semantics.
  """
  def append_automation_result(session_id, text, opts \\ []) do
    with :ok <- ensure_session_running(session_id) do
      Synapsis.Session.Worker.append_automation_result(session_id, text, opts)
    end
  catch
    :exit, _ -> {:error, :unknown_outcome}
  end

  @doc """
  Admit one manual event to the exact existing conversation's next-turn lane.

  Acceptance means durable staging and live Worker ownership, not execution or
  completion. Trusted origin UUIDs are independent of the target's Agent. The
  shared requested deadline does not cancel an underlying dispatched store write.
  """
  def wake(session_id, text, opts \\ []) do
    now = System.monotonic_time(:millisecond)
    deadline = min(Keyword.get(opts, :deadline, now + 5_000), now + 5_000)
    mode = Keyword.get(opts, :mode, "next-heartbeat")

    with true <-
           is_binary(session_id) and is_binary(text) and not Regex.match?(@wake_blank, text) and
             mode in ["now", "next-heartbeat"],
         true <- deadline > System.monotonic_time(:millisecond),
         {:ok, meta} <-
           Store.get_meta(session_id,
             timeout: max(deadline - System.monotonic_time(:millisecond), 1)
           ),
         {:ok, agent} <-
           Synapsis.Agent.Resolver.resolve_configured(Session.from_meta(meta).agent),
         true <-
           is_nil(Keyword.get(opts, :target_agent_id)) or opts[:target_agent_id] == agent.id,
         :ok <- ensure_session_running(session_id) do
      captured = [
        target_agent_id: agent.id,
        source_session_id: Keyword.get(opts, :source_session_id, session_id),
        source_agent_id: Keyword.get(opts, :source_agent_id, agent.id),
        mode: mode,
        deadline: deadline
      ]

      Synapsis.Session.Worker.wake(session_id, text, captured)
    else
      false -> {:error, :invalid_input}
      error -> error
    end
  catch
    :exit, _ -> {:error, :unknown_outcome}
  end

  def fork(session_id, opts \\ []) do
    case Synapsis.Session.Fork.fork(session_id, opts) do
      {:ok, new_session} ->
        persist_and_start_session(
          new_session,
          new_session.agent,
          Synapsis.Session.DynamicSupervisor
        )

      error ->
        error
    end
  end

  def export(session_id) do
    Synapsis.Session.Sharing.export(session_id)
  end

  def export_to_file(session_id, path) do
    Synapsis.Session.Sharing.export_to_file(session_id, path)
  end

  def compact(session_id) do
    case get(session_id) do
      {:ok, session} ->
        failure_context = Synapsis.PromptBuilder.build_failure_context(session_id)

        failure_log_tokens =
          if failure_context, do: Synapsis.ContextWindow.estimate_tokens(failure_context), else: 0

        Synapsis.Session.Compactor.maybe_compact(session_id, session.model,
          extra_tokens: failure_log_tokens,
          provider: session.provider
        )

      error ->
        error
    end
  end

  def ensure_running(session_id), do: ensure_session_running(session_id)

  defp encode_image_paths(images) do
    images
    |> Enum.map(&Synapsis.Image.encode_file/1)
    |> Enum.filter(fn
      {:ok, _} -> true
      _ -> false
    end)
    |> Enum.map(fn {:ok, img} ->
      %Synapsis.Part.Image{
        media_type: img.media_type,
        data: img.data,
        path: nil
      }
    end)
  end

  defp ensure_session_running(session_id) do
    case Registry.lookup(Synapsis.Session.Registry, session_id) do
      [{_pid, _}] ->
        :ok

      [] ->
        case Store.get_meta(session_id) do
          {:ok, meta} ->
            if voice?(Session.from_meta(meta)),
              do: {:error, :voice_session_required},
              else: start_worker(session_id)

          error ->
            error
        end
    end
  end

  defp start_worker(session_id) do
    case Synapsis.Session.DynamicSupervisor.start_session(session_id) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _}} -> :ok
      error -> error
    end
  end

  defp restart_session_worker(session_id) do
    Synapsis.Session.DynamicSupervisor.stop_session(session_id)
    ensure_session_running(session_id)
  end

  defp interactive?(%Session{config: config}),
    do: is_map(config) and config["interactive"] == true

  defp apply_agent_permission(%Session{} = session, agent_name) do
    agent_name
    |> Synapsis.Agent.Resolver.resolve()
    |> Map.get(:permission_mode)
    |> Synapsis.Tool.Permission.config_for_mode(interactive: interactive?(session))
    |> Map.put(:tool_contract_version, 1)
    |> then(&Synapsis.Tool.Permission.update_config(session.id, &1))
  end

  defp default_provider(config, agent) do
    agent_config = agent_config(config, agent)
    providers = config["providers"] || %{}

    cond do
      present?(agent_config["provider"]) and
          provider_runtime_candidate?(agent_config["provider"], config) ->
        agent_config["provider"]

      Map.has_key?(providers, "anthropic") and
          provider_runtime_candidate?("anthropic", config) ->
        "anthropic"

      Map.has_key?(providers, "openai") and provider_runtime_candidate?("openai", config) ->
        "openai"

      Map.has_key?(providers, "google") and provider_runtime_candidate?("google", config) ->
        "google"

      provider_runtime_candidate?("anthropic", config) and
          Synapsis.Providers.env_configured?("anthropic") ->
        "anthropic"

      provider_runtime_candidate?("openai", config) and
          Synapsis.Providers.env_configured?("openai") ->
        "openai"

      provider_runtime_candidate?("google", config) and
          Synapsis.Providers.env_configured?("google") ->
        "google"

      provider = first_enabled_provider_name() ->
        provider

      true ->
        "anthropic"
    end
  end

  defp default_model(config, provider, agent) do
    agent_config = agent_config(config, agent)
    configured_model = agent_config["model"]

    env_model =
      if provider_runtime_candidate?(provider, config),
        do: Synapsis.Providers.env_default_model(provider)

    cond do
      present?(configured_model) and
          model_runtime_candidate?(provider, configured_model, config) ->
        configured_model

      present?(env_model) and model_runtime_candidate?(provider, env_model, config) ->
        env_model

      model = first_runtime_provider_model(provider) ->
        model

      true ->
        Synapsis.Providers.default_model(provider)
    end
  end

  defp agent_config(config, agent) do
    agents = config["agents"] || %{}
    agent_name = to_string(agent || "main")

    base =
      if agent_name == "main" do
        Map.get(agents, "default", %{})
      else
        %{}
      end

    exact = Map.get(agents, agent_name, %{})

    Map.merge(base, exact, fn _key, base_value, exact_value ->
      if blank?(exact_value), do: base_value, else: exact_value
    end)
  end

  defp first_enabled_provider_name do
    {:ok, providers} = Synapsis.Providers.list(enabled: true)

    providers
    |> Enum.filter(&Synapsis.Providers.runtime_available?/1)
    |> Enum.find_value(&provider_name/1)
  end

  defp provider_name(%{name: name}) when is_binary(name) do
    if present?(name), do: name
  end

  defp provider_name(_provider), do: nil

  defp first_runtime_provider_model(provider) when provider in [nil, ""], do: nil

  defp first_runtime_provider_model(provider) do
    case Synapsis.Providers.get_runtime_by_name(provider) do
      {:ok, provider_config} ->
        Synapsis.Providers.first_runtime_model(provider_config)

      {:error, _} ->
        nil
    end
  end

  defp stale_transient_recovery_attrs(session) do
    with {:ok, {provider, model}} <- recoverable_provider_model(session) do
      {:ok,
       %{
         status: "idle",
         provider: provider,
         model: model
       }}
    end
  end

  defp recoverable_provider_model(session) do
    {provider, model} = {session.provider, session.model}
    config = session.config || %{}

    if model_supported?(provider, model, config),
      do: {:ok, {provider, model}},
      else: {:error, :model_unavailable}
  end

  defp model_supported?(_provider, model, _config) when model in [nil, ""], do: false

  defp model_supported?(provider, model, config) do
    case Synapsis.Providers.get_runtime_by_name(provider) do
      {:ok, provider_config} ->
        Synapsis.Providers.model_runtime_available?(provider_config, model)

      {:error, :provider_unavailable} ->
        false

      {:error, :not_found} ->
        fallback_configured?(provider, config)
    end
  end

  defp model_runtime_candidate?(provider, model, config) do
    case Synapsis.Providers.get_runtime_by_name(provider) do
      {:ok, provider_config} ->
        Synapsis.Providers.model_runtime_available?(provider_config, model)

      {:error, :provider_unavailable} ->
        false

      {:error, :not_found} ->
        fallback_configured?(provider, config)
    end
  end

  defp stale_transient_status?(%Session{status: status, updated_at: updated_at}, after_seconds)
       when status in @transient_statuses do
    stale_updated_at?(updated_at, after_seconds)
  end

  defp stale_transient_status?(_session, _after_seconds), do: false

  defp stale_updated_at?(nil, _after_seconds), do: true

  defp stale_updated_at?(%DateTime{} = updated_at, after_seconds) do
    DateTime.diff(DateTime.utc_now(), updated_at, :second) >= after_seconds
  end

  defp blank?(value), do: value in [nil, ""]
  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp provider_runtime_candidate?(provider, config) do
    case Synapsis.Providers.get_runtime_by_name(provider) do
      {:ok, _provider} -> true
      {:error, :provider_unavailable} -> false
      {:error, :not_found} -> fallback_configured?(provider, config)
    end
  end

  defp fallback_configured?(provider, config) do
    auth = Synapsis.Config.load_auth()

    Synapsis.Providers.fallback_configured?(provider, auth) or
      Synapsis.Providers.fallback_configured?(provider, config)
  end

  defp exit_reason({:timeout, _}), do: :worker_timeout
  defp exit_reason({:noproc, _}), do: :worker_not_running
  defp exit_reason(_), do: :worker_unavailable
end
