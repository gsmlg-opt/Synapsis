defmodule SynapsisWeb.AgentLive.Agents do
  @moduledoc "Agent module page for managing agent configurations."
  use SynapsisWeb, :live_view
  use SynapsisWeb.ReactFormEvents, submitter: true

  import SynapsisWeb.AgentLive.Components

  alias Synapsis.{AgentConfig, AgentConfigs, Image, Providers, Toolsets}
  alias Synapsis.Agent.{ModelOptions, WorkspaceFiles}
  alias Synapsis.Config.Store
  alias SynapsisWeb.AgentLive.ModelSettings
  alias Synapsis.Provider.Realtime.Catalog, as: RealtimeCatalog
  alias Synapsis.Provider.OpenAILive
  alias DuskmoonPhoenix.Component.DataEntry.ReactForm

  @config_tabs ~w(overview model audio workspace tools skills prompt management)
  @wizard_steps ~w(overview model workspace tools skills prompt)
  @voice_wizard_steps ~w(overview model audio tools prompt workspace skills)
  @audio_fields for mode <- ["host", "browser"],
                    {key, field} <- AgentConfig.audio_fields(mode),
                    do: {field, "agent-voice-#{mode}-#{key}"}
  @agent_types [
    {:standard, "Standard Agent", "Text conversations"},
    {:voice, "Voice Agent", "Browser microphone and speakers"},
    {:host_voice, "Device Voice Agent", "Server microphone and speakers"}
  ]
  @overview_fields ~w(assistant_name assistant_profile)
  @portrait_types ~w(.png .jpg .jpeg .webp .gif)
  @portrait_max_bytes 1_048_576
  @standard_model_fields ~w(provider model provider_model_state reasoning_effort)
  @voice_model_fields ~w(voice_api voice_provider voice_model replacement_voice)
  @live_provider_prompt "Select an OpenAI or Backplane connection with an API key."
  @direct_live_model_error "Use a native model ID without a provider prefix for direct OpenAI, such as gpt-live-1.1."
  @tools_fields ~w(permission_mode toolset_id toolset_ids)
  @voice_fields [
                  name: "agent-voice-name",
                  voice_api: "agent-voice-api",
                  provider: "agent-voice-provider",
                  voice_model: "agent-voice-model"
                ] ++ @audio_fields

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Providers.subscribe()

    {:ok,
     socket
     |> assign(
       page_title: "Agents",
       agent: nil,
       agents: [],
       backplane_skill_sources: [],
       toolsets: [],
       providers: [],
       model_catalog: [],
       voice_providers: %{},
       realtime_models: [],
       realtime_catalog_status: :not_loaded,
       voice_field_validation: %{},
       voice_devices: nil,
       voice_device_test: nil,
       active_config_tab: "overview",
       config_kind: nil,
       config_drafts: %{},
       workspace_setup: nil,
       wizard_mode: false,
       form_revision: 0,
       portrait_change: :keep,
       portrait_error: nil
     )
     |> allow_upload(:portrait,
       accept: @portrait_types,
       max_entries: 1,
       max_file_size: @portrait_max_bytes,
       auto_upload: true,
       progress: &handle_portrait_progress/3
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket =
      socket
      |> assign_common()
      |> apply_action(socket.assigns.live_action, params)
      |> maybe_discover_host_devices()

    {:noreply, socket}
  end

  @impl true
  def handle_event(
        "switch_config_tab",
        %{"tab" => tab},
        %{assigns: %{live_action: :new, agent: %AgentConfig{kind: kind}}} = socket
      )
      when tab in @config_tabs do
    if Enum.any?(config_tabs(socket.assigns.live_action, kind), fn
         {_, key, _} -> key == tab
       end) do
      {:noreply,
       socket
       |> assign(
         active_config_tab: tab,
         wizard_mode: socket.assigns.wizard_mode && tab != "management"
       )
       |> maybe_discover_host_devices()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("start_wizard", _params, socket) do
    {:noreply, go_to_wizard_tab(socket, "overview", true)}
  end

  def handle_event("wizard_next", _params, socket) do
    {:noreply, socket |> move_wizard(1) |> maybe_discover_host_devices()}
  end

  def handle_event("wizard_back", _params, socket) do
    {:noreply, socket |> move_wizard(-1) |> maybe_discover_host_devices()}
  end

  def handle_event("finish_wizard", _params, socket) do
    {:noreply, go_to_wizard_tab(socket, "management", false)}
  end

  def handle_event(
        "review_workspace_setup",
        _params,
        %{assigns: %{workspace_setup: %{} = setup}} = socket
      ) do
    {:noreply, assign(socket, workspace_setup: %{setup | reviewing: true, message: nil})}
  end

  def handle_event(
        "cancel_workspace_setup",
        _params,
        %{assigns: %{workspace_setup: %{} = setup}} = socket
      ) do
    {:noreply, assign(socket, workspace_setup: %{setup | reviewing: false})}
  end

  def handle_event(
        action,
        _params,
        %{
          assigns: %{
            live_action: :config,
            active_config_tab: "management",
            workspace_setup: setup
          }
        } =
          socket
      )
      when (action == "initialize_workspace_files" and setup.reviewing) or
             (action == "finish_workspace_setup" and setup.status == :pending and
                is_binary(setup.guide)) do
    case AgentConfigs.get(socket.assigns.agent.id) do
      %AgentConfig{} = agent ->
        root = Path.expand(workspace_path(agent))

        message =
          cond do
            root != setup.root ->
              {:error, "The workspace directory changed. Review the current directory first."}

            action == "finish_workspace_setup" ->
              case WorkspaceFiles.complete_onboarding(root, setup.guide) do
                :ok ->
                  {:info, "Setup finished. Your four workspace files are ready."}

                {:error, :conflict} ->
                  {:error, "BOOTSTRAP.md changed. Review it before finishing setup."}

                {:error, _reason} ->
                  {:error, "Could not finish workspace setup in #{root}."}
              end

            true ->
              case WorkspaceFiles.initialize(root) do
                {:ok, []} ->
                  {:info, "Workspace files initialized."}

                {:ok, failures} ->
                  files = Enum.map_join(failures, ", ", fn {name, _reason} -> name end)
                  {:error, "Could not initialize these files: #{files}."}

                {:error, _reason} ->
                  {:error, "Unable to initialize workspace files in #{root}."}
              end
          end

        {:noreply, assign(socket, agent: agent, workspace_setup: workspace_setup(agent, message))}

      nil ->
        {:noreply, socket |> assign(workspace_setup: nil) |> put_flash(:error, "Agent not found")}
    end
  end

  def handle_event(action, _, socket)
      when action in ~w(review_workspace_setup cancel_workspace_setup initialize_workspace_files finish_workspace_setup),
      do: {:noreply, socket}

  def handle_event("set_agent_enabled", %{"enabled" => enabled}, socket) do
    case socket.assigns.agent do
      %AgentConfig{} = agent ->
        enabled? = enabled in ["true", true]

        case AgentConfigs.update(agent, %{enabled: enabled?}) do
          {:ok, %AgentConfig{} = updated_agent} ->
            {:noreply,
             socket
             |> assign(agent: updated_agent, agents: AgentConfigs.list())
             |> put_flash(:info, if(enabled?, do: "Agent enabled", else: "Agent disabled"))}

          {:error, _changeset} ->
            {:noreply, put_flash(socket, :error, "Failed to update agent")}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("change_agent_form", params, socket),
    do: handle_event("validate", params, socket)

  def handle_event("change_portrait", _params, socket),
    do: {:noreply, assign(socket, portrait_error: nil)}

  def handle_event("reset_portrait", _params, socket),
    do: {:noreply, reset_portrait(socket)}

  def handle_event("use_default_portrait", _params, socket),
    do: {:noreply, socket |> reset_portrait() |> assign(portrait_change: :remove)}

  def handle_event("validate", params, %{assigns: %{live_action: :config}} = socket) do
    params =
      config_form_params(params, socket.assigns.active_config_tab, socket.assigns.config_kind)

    {:noreply, preview_config_form(socket, params)}
  end

  def handle_event(
        "validate",
        %{"agent" => _} = params,
        %{assigns: %{live_action: :new}} = socket
      ) do
    {:noreply, preview_config_form(socket, params)}
  end

  def handle_event(
        "refresh_realtime_models",
        _params,
        %{
          assigns: %{
            agent: %AgentConfig{kind: kind, voice_api: "backplane_realtime", provider: provider}
          }
        } = socket
      )
      when kind in [:voice, :host_voice] and is_binary(provider) and provider != "" do
    {:noreply,
     socket
     |> assign(realtime_catalog_status: :loading)
     |> start_async(:realtime_catalog, fn ->
       result =
         with {:ok, config} <- Synapsis.Provider.Registry.get(provider) do
           RealtimeCatalog.list(config)
         end

       {provider, result}
     end)}
  end

  def handle_event("refresh_realtime_models", _params, socket), do: {:noreply, socket}

  def handle_event("refresh_voice_devices", _params, socket) do
    {:noreply, discover_host_devices(socket)}
  end

  def handle_event(
        "test_voice_audio",
        %{"request" => request, "kind" => kind, "device" => device, "volume" => volume},
        %{assigns: %{agent: %AgentConfig{kind: :host_voice}, voice_device_test: nil}} = socket
      )
      when is_binary(request) and byte_size(request) <= 128 and kind in ["microphone", "speaker"] and
             (is_nil(device) or (is_binary(device) and byte_size(device) <= 512)) and
             (is_nil(volume) or (is_integer(volume) and volume in 0..150)) do
    if Enum.any?(
         AgentConfigs.list(),
         &(AgentConfig.host?(&1) and &1.id != socket.assigns.agent.id)
       ) do
      {:reply, %{status: "error", reason: "host_agent_exists"}, socket}
    else
      {:reply, %{status: "testing"},
       socket
       |> assign(:voice_device_test, request)
       |> start_async(:voice_device_test, fn ->
         Synapsis.Voice.AudioEndpoint.Host.test_device(kind, device, volume)
       end)}
    end
  end

  def handle_event("test_voice_audio", _params, socket),
    do: {:reply, %{status: "error", reason: "invalid_audio_test"}, socket}

  def handle_event(
        "save_agent",
        %{"_submitter" => %{"id" => "agent-backup-" <> action}},
        %{assigns: %{agent: %AgentConfig{kind: :standard}, active_config_tab: "model"}} = socket
      ) do
    draft = react_form_draft(socket.assigns, "agent-config-form") || %{}
    options = draft["model_options"] || %{}
    draft = Map.put(draft, "model_options", ModelSettings.change_rows(options, action))

    {:noreply,
     socket
     |> update(:react_form_drafts, &Map.put(&1, "agent-config-form", draft))
     |> update(:form_revision, &(&1 + 1))}
  end

  def handle_event(
        "save_agent",
        %{"_submitter" => %{"id" => "agent-backup-" <> _action}},
        socket
      ),
      do: {:noreply, socket}

  def handle_event("save_agent", params, %{assigns: %{live_action: :config}} = socket) do
    tab = socket.assigns.active_config_tab
    params = config_form_params(params, tab, socket.assigns.config_kind)

    # Re-read and merge config keys under the same lock as persistence.
    result =
      Store.with_write_lock(fn ->
        case AgentConfigs.get(socket.assigns.agent.id) do
          %AgentConfig{kind: kind} = agent when kind == socket.assigns.config_kind ->
            save_config_tab(tab, agent, params, socket)

          %AgentConfig{} ->
            {:error, :kind_changed}

          nil ->
            {:error, :not_found}
        end
      end)

    handle_agent_save_result(socket, result)
  end

  def handle_event(
        "save_agent",
        %{"agent" => attrs} = params,
        %{assigns: %{live_action: :new}} = socket
      ) do
    attrs =
      attrs
      |> normalize_agent_attrs(socket.assigns.agent)
      |> Map.put("tool_contract_version", socket.assigns.agent.tool_contract_version)
      |> Map.put("tools", socket.assigns.agent.tools || [])
      |> Map.update!("config", &put_backplane_skill_sources(&1, params))

    result =
      with {:ok, attrs} <-
             portrait_attrs(Map.drop(attrs, ~w(id portrait label icon description)), socket) do
        create_agent(attrs, params, socket)
      end

    handle_agent_save_result(socket, result)
  end

  def handle_event("delete_agent", %{"confirmation" => confirmation}, socket) do
    case socket.assigns.agent do
      %AgentConfig{} = agent ->
        delete_agent(socket, agent, confirmation)

      _ ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_async(:realtime_catalog, {:ok, {provider, result}}, socket) do
    if AgentConfig.voice?(socket.assigns.agent) and
         socket.assigns.agent.voice_api == "backplane_realtime" and
         socket.assigns.agent.provider == provider do
      case result do
        {:ok, models} ->
          {:noreply, assign(socket, realtime_models: models, realtime_catalog_status: :loaded)}

        {:error, reason} ->
          {:noreply,
           assign(socket, realtime_models: [], realtime_catalog_status: {:error, reason})}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_async(
        :realtime_catalog,
        {:exit, _reason},
        %{assigns: %{realtime_catalog_status: :loading}} = socket
      ) do
    {:noreply,
     assign(socket, realtime_models: [], realtime_catalog_status: {:error, :unavailable})}
  end

  def handle_async(:realtime_catalog, {:exit, _reason}, socket), do: {:noreply, socket}

  def handle_async(:voice_devices, {:ok, {:ok, devices}}, socket) do
    {:noreply,
     socket
     |> assign(voice_devices: devices)
     |> push_event("voice_host_devices", Map.put(devices, "status", "ready"))}
  end

  def handle_async(:voice_devices, _result, socket) do
    {:noreply,
     socket
     |> assign(voice_devices: :unavailable)
     |> push_event("voice_host_devices", %{status: "unavailable"})}
  end

  def handle_async(:voice_device_test, result, socket) do
    reply =
      case result do
        {:ok, {:ok, info}} ->
          %{status: "ok", peak: info["peak"]}

        {:ok, {:error, reason}} when is_binary(reason) or is_atom(reason) ->
          %{status: "error", reason: reason}

        _ ->
          %{status: "error", reason: "audio_test_failed"}
      end

    {:noreply,
     socket
     |> push_event(
       "voice_audio_test_result",
       Map.put(reply, :request, socket.assigns.voice_device_test)
     )
     |> assign(:voice_device_test, nil)}
  end

  @impl true
  def handle_info({:provider_catalog_changed}, socket) do
    socket = assign_common(socket)

    {:noreply,
     push_event(socket, "agent:model-options", %{
       options: provider_model_cascader_options(socket.assigns.providers)
     })}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.agent_shell>
      <div>
        <div class="flex flex-col gap-4 md:flex-row md:items-start md:justify-between mb-6">
          <div>
            <h1 class="text-2xl font-bold">Agents</h1>
            <p class="text-sm text-on-surface-variant">
              Agent workspace, models, tools, and identities.
            </p>
          </div>
          <.dm_link
            :if={@live_action == :index}
            navigate={~p"/agent/agents/new"}
            class="btn btn-primary btn-sm"
          >
            <.dm_mdi name="plus" class="w-4 h-4" /> New Agent
          </.dm_link>
        </div>

        <.agent_type_picker :if={@live_action == :select_type} />

        <.agent_form
          :if={@live_action in [:new, :config]}
          socket={@socket}
          agent={@agent}
          agents={@agents}
          toolsets={@toolsets}
          backplane_skill_sources={@backplane_skill_sources}
          providers={@providers}
          model_catalog={@model_catalog}
          voice_providers={@voice_providers}
          realtime_models={@realtime_models}
          realtime_catalog_status={@realtime_catalog_status}
          voice_field_validation={@voice_field_validation}
          voice_devices={@voice_devices}
          action={@live_action}
          active_tab={@active_config_tab}
          workspace_setup={@workspace_setup}
          config_kind={@config_kind}
          wizard_mode={@wizard_mode}
          form_revision={@form_revision}
          portrait_upload={@uploads.portrait}
          portrait_change={@portrait_change}
          portrait_error={@portrait_error}
          draft={react_form_draft(assigns, "agent-config-form")}
          delete_draft={react_form_draft(assigns, "agent-delete-form")}
        />

        <div :if={@live_action == :index} class="grid grid-cols-1 md:grid-cols-2 gap-4">
          <.dm_card
            :for={agent <- @agents}
            variant="bordered"
            class="min-h-40 flex flex-col hover:border-primary/40 transition-colors"
            data-agent-card={agent.name}
          >
            <div class="flex items-start justify-between gap-3">
              <div class="min-w-0">
                <div class="flex items-center gap-2">
                  <.agent_portrait src={agent.portrait} class="size-8" />
                  <h2 class="font-semibold truncate">
                    {agent_label(agent)}
                  </h2>
                  <.dm_badge :if={agent.is_default} variant="primary" size="sm">default</.dm_badge>
                  <.dm_badge :if={!agent.enabled} variant="ghost" size="sm">disabled</.dm_badge>
                  <.dm_badge :if={AgentConfig.voice?(agent)} variant="secondary" size="sm">
                    {agent_kind_label(agent.kind)}
                  </.dm_badge>
                </div>
                <div class="flex flex-wrap gap-2 text-xs text-on-surface-variant mt-3">
                  <span>{model_summary(agent)}</span>
                </div>
              </div>
              <div class="shrink-0 flex items-center gap-2">
                <.dm_link navigate={~p"/agent/agents/#{agent.name}/sessions"}>
                  <.dm_btn variant="secondary" size="xs">
                    <.dm_mdi name="message-text-outline" class="w-3.5 h-3.5" />
                    {if agent.kind == :host_voice, do: "Open conversation", else: "Sessions"}
                  </.dm_btn>
                </.dm_link>
                <.dm_link navigate={~p"/agent/agents/#{agent.id}/config"}>
                  <.dm_btn variant="ghost" size="xs">
                    <.dm_mdi name="cog-outline" class="w-3.5 h-3.5" /> Config
                  </.dm_btn>
                </.dm_link>
              </div>
            </div>
          </.dm_card>
        </div>
      </div>
    </.agent_shell>
    """
  end

  attr :socket, Phoenix.LiveView.Socket, required: true
  attr :agent, :map, required: true
  attr :agents, :list, required: true
  attr :action, :atom, required: true
  attr :workspace_setup, :map, default: nil
  attr :toolsets, :list, required: true
  attr :backplane_skill_sources, :list, required: true
  attr :providers, :list, required: true
  attr :model_catalog, :list, required: true
  attr :voice_providers, :map, required: true
  attr :realtime_models, :list, required: true
  attr :realtime_catalog_status, :any, required: true
  attr :voice_field_validation, :map, required: true
  attr :voice_devices, :any, required: true
  attr :active_tab, :string, required: true
  attr :config_kind, :atom, required: true
  attr :wizard_mode, :boolean, required: true
  attr :form_revision, :integer, required: true
  attr :portrait_upload, :map, required: true
  attr :portrait_change, :any, required: true
  attr :portrait_error, :string, default: nil
  attr :draft, :map, default: nil
  attr :delete_draft, :map, default: nil

  defp agent_form(assigns) do
    selected_toolset_ids = selected_toolset_ids(assigns.agent)
    missing_toolset_ids = selected_toolset_ids -- Enum.map(assigns.toolsets, & &1.id)
    workspace_path = workspace_path(assigns.agent)

    files_root =
      if assigns.action == :config and assigns.active_tab == "workspace" do
        Enum.find_value(assigns.agents, fn agent ->
          if agent.id == assigns.agent.id, do: Path.expand(workspace_path(agent))
        end)
      end

    permission_mode = permission_mode(assigns.agent)

    kind = assigns.agent.kind
    tab_kind = assigns.config_kind || kind
    wizard_steps = wizard_steps(tab_kind)
    tabs = config_tabs(assigns.action, tab_kind)

    form_values = agent_form_values(assigns.agent)

    form_values =
      if kind == :standard do
        Map.put(
          form_values,
          "model_options",
          ModelSettings.form_values(assigns.agent, assigns.model_catalog)
        )
      else
        form_values
      end

    {form_values, draft} =
      if assigns.action == :config do
        tab = assigns.active_tab
        values = config_form_params(form_values, tab, kind)
        draft = assigns.draft && config_form_params(assigns.draft, tab, kind)
        {values, draft}
      else
        {form_values, assigns.draft}
      end

    model_options = (draft || %{})["model_options"] || form_values["model_options"]

    form_structure = [
      if(kind == :standard and render_tab?(assigns.action, assigns.active_tab, "model"),
        do:
          {assigns.model_catalog, assigns.agent.provider, assigns.agent.model,
           backup_model_ids(model_options)}
      ),
      assigns.active_tab,
      assigns.wizard_mode,
      Enum.map(assigns.toolsets, & &1.id),
      Enum.map(assigns.backplane_skill_sources, &{&1.id, &1.enabled}),
      assigns.form_revision,
      kind,
      if(kind in [:voice, :host_voice],
        do: {
          assigns.agent.voice_api,
          voice_provider_options(assigns.voice_providers, assigns.agent),
          voice_delegate_options(assigns.agents, assigns.agent.voice_delegate)
        }
      )
    ]

    assigns =
      assigns
      |> assign(:draft, draft)
      |> assign(:portrait, staged_portrait(assigns.agent.portrait, assigns.portrait_change))
      |> assign(:form_values, form_values)
      |> assign(:model_options, model_options)
      |> assign(:form_structure, form_structure)
      |> assign(:selected_toolset_ids, selected_toolset_ids)
      |> assign(:missing_toolset_ids, missing_toolset_ids)
      |> assign(:native_tool_selection, native_tool_selection?(assigns.agent, assigns.toolsets))
      |> assign(:permission_mode, permission_mode)
      |> assign(:workspace_path, workspace_path)
      |> assign(:files_root, files_root)
      |> assign(:delete_confirmation, delete_confirmation(assigns.agent))
      |> assign(:tabs, tabs)
      |> assign(:wizard_steps, wizard_steps)
      |> assign(:wizard_step_index, Enum.find_index(wizard_steps, &(&1 == assigns.active_tab)))

    ~H"""
    <div class="space-y-5" data-agent-editor={@agent.kind}>
      <p
        :if={show_tool_notice?(@agent, @active_tab) and !@native_tool_selection}
        class="text-sm text-warning"
      >
        Legacy selection or unavailable linked Toolset. Explicit migration required for legacy
        selections before native runtime use. Ordinary edits preserve saved tools, links and versions.
      </p>
      <p
        :if={show_tool_notice?(@agent, @active_tab) and @native_tool_selection}
        class="text-sm text-on-surface-variant"
      >
        Native contract v1. Tool metadata and saved selections do not establish runtime readiness
        or grant permission. Runtime checks still apply.
      </p>
      <section class="rounded-lg border border-outline-variant bg-surface-container p-5">
        <div class="flex flex-wrap items-center gap-2">
          <.agent_portrait src={@agent.portrait} class="size-9" />
          <h2 class="text-xl font-bold truncate">
            {editor_title(@action, @agent)}
          </h2>
          <.dm_badge :if={@agent.is_default} variant="primary" size="sm">default</.dm_badge>
          <.dm_badge :if={!@agent.enabled} variant="ghost" size="sm">disabled</.dm_badge>
          <.dm_badge :if={@action == :config} variant="secondary" size="sm">
            {agent_kind_label(@agent.kind)}
          </.dm_badge>
        </div>
        <p :if={@agent.kind == :standard} class="text-sm text-on-surface-variant mt-1">
          Agent workspace for memory files, notes, tools, and skills.
        </p>

        <.dm_link
          :if={@action == :config and @agent.kind == :standard}
          navigate={~p"/agent/agents/#{@agent.name}/sessions"}
          class="btn btn-secondary btn-sm mt-4"
        >
          <.dm_mdi name="message-text-outline" class="w-3.5 h-3.5" /> Sessions
        </.dm_link>
      </section>

      <section
        :if={@wizard_mode and @active_tab in @wizard_steps}
        class="rounded-lg border border-primary bg-primary-container text-on-primary-container p-4"
      >
        <div class="flex flex-col gap-3 md:flex-row md:items-center md:justify-between">
          <div>
            <div class="text-sm font-semibold">
              Wizard step {@wizard_step_index + 1} of {length(@wizard_steps)}
            </div>
            <div class="text-xs opacity-80">
              {Enum.find_value(@tabs, fn {label, key, _} -> if key == @active_tab, do: label end)}
            </div>
          </div>
          <div class="flex flex-wrap items-center gap-2">
            <.dm_btn
              type="button"
              variant="ghost"
              size="sm"
              phx-click="wizard_back"
              disabled={@wizard_step_index == 0}
            >
              Back
            </.dm_btn>
            <.dm_btn
              :if={@wizard_step_index < length(@wizard_steps) - 1}
              type="button"
              variant="primary"
              size="sm"
              phx-click="wizard_next"
            >
              Next Step
            </.dm_btn>
            <.dm_btn
              :if={@wizard_step_index == length(@wizard_steps) - 1}
              type="button"
              variant="primary"
              size="sm"
              phx-click="finish_wizard"
            >
              Finish Wizard
            </.dm_btn>
          </div>
        </div>
      </section>

      <div class="grid grid-cols-1 lg:grid-cols-[13rem_minmax(0,1fr)] gap-5 items-start">
        <nav
          aria-label="Agent settings"
          class={[
            "rounded-lg border border-outline-variant bg-surface-container p-2",
            AgentConfig.voice?(@agent) && "grid grid-cols-2 gap-1 sm:grid-cols-3 lg:block"
          ]}
        >
          <.config_tab_link
            :for={{label, key, icon} <- @tabs}
            action={@action}
            agent_id={@agent.id}
            label={label}
            tab={key}
            icon={icon}
            current={@active_tab == key}
          />
        </nav>

        <div class="min-w-0">
          <div
            :if={AgentConfig.voice?(@agent)}
            id="agent-voice-test-events"
            phx-hook="VoiceAudioTest"
            phx-update="ignore"
            data-active-tab={@active_tab}
            hidden
          >
          </div>
          <.realtime_catalog
            :if={
              AgentConfig.voice?(@agent) and @agent.voice_api == "backplane_realtime" and
                @active_tab == "model"
            }
            models={@realtime_models}
            status={@realtime_catalog_status}
            provider={@agent.provider}
          />
          <section
            :if={@active_tab == "overview" && @agent.kind == :standard}
            class="rounded-t-lg border border-b-0 border-outline-variant bg-surface-container p-5"
          >
            <h3 class="text-lg font-semibold mb-4">Overview</h3>
            <div class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
              <.overview_metric label="Agent ID" value={@agent.id || "pending"} mono />
              <.overview_metric label="Default model" value={model_summary(@agent)} mono />
            </div>
          </section>
          <.react_form
            :if={@active_tab not in ["automation", "management"]}
            for={%{}}
            as={:agent}
            id="agent-config-form"
            values={@form_values}
            draft={@draft}
            structure={@form_structure}
            novalidate={AgentConfig.voice?(@agent)}
            phx-submit="save_agent"
            phx-change={if AgentConfig.voice?(@agent), do: "validate", else: "change_agent_form"}
            data-native-field-errors={
              if AgentConfig.voice?(@agent),
                do:
                  Formata.JSON.encode!(
                    Map.reject(@voice_field_validation, fn {_, error} -> is_nil(error) end)
                  )
            }
            class={[
              "space-y-5 border border-outline-variant bg-surface-container p-5",
              if(@active_tab == "overview" && @agent.kind == :standard,
                do: "rounded-b-lg border-t-0",
                else: "rounded-lg"
              )
            ]}
          >
            <%!-- # WORKAROUND(upstream): duskmoon-dev/phoenix-duskmoon-ui#191 - retain native fields with required, placeholder, min, rows and resize attributes. --%>
            <section
              :if={@agent.kind == :standard and render_tab?(@action, @active_tab, "overview")}
              class={tab_panel_class(@active_tab, "overview")}
            >
              <div class="space-y-4 border-t border-outline-variant pt-5">
                <.dm_input
                  :if={@action == :new}
                  id="agent-key"
                  type="text"
                  name="agent[name]"
                  value={@agent.name}
                  required
                  label="Agent key"
                  placeholder="researcher"
                  class="max-w-sm"
                />
                <.assistant_name_row agent={@agent} portrait={@portrait} />
                <.assistant_profile_field profile={@agent.assistant_profile} />
              </div>
            </section>

            <section
              :if={@agent.kind == :standard and render_tab?(@action, @active_tab, "model")}
              class={tab_panel_class(@active_tab, "model")}
            >
              <div class="mb-5 flex flex-wrap items-center justify-between gap-2">
                <h3 class="text-lg font-semibold">Model</h3>
                <.dm_link navigate={~p"/settings/models"}>Model settings</.dm_link>
              </div>
              <div class="mb-5 grid grid-cols-1 gap-4 sm:grid-cols-2 xl:grid-cols-[2fr_1fr_1fr_1fr]">
                <div class="form-group">
                  <label for="agent-provider-model-picker-provider" class="form-label">
                    <span>Primary model</span>
                  </label>
                  <div
                    id="agent-provider-model-picker"
                    phx-hook="AgentModelPicker"
                    phx-update="ignore"
                    data-agent-id={@agent.id || "new"}
                    data-options={Formata.JSON.encode!(provider_model_cascader_options(@providers))}
                    data-provider={@agent.provider || ""}
                    data-model={@agent.model || ""}
                    data-provider-input="agent-provider-hidden"
                    data-model-input="agent-model-hidden"
                    data-state-input="agent-provider-model-state"
                  >
                    <input
                      id="agent-provider-hidden"
                      type="hidden"
                      name="agent[provider]"
                      value={@agent.provider || ""}
                    />
                    <input
                      id="agent-model-hidden"
                      type="hidden"
                      name="agent[model]"
                      value={@agent.model || ""}
                    />
                    <input
                      id="agent-provider-model-state"
                      type="hidden"
                      name="agent[provider_model_state]"
                      value={provider_model_state_value(@agent)}
                    />
                  </div>
                </div>
                <.dm_select
                  name="agent[reasoning_effort]"
                  label="Think level"
                  options={ModelSettings.think_levels()}
                  value={@agent.reasoning_effort || "medium"}
                />
                <.dm_select
                  name="model_options[context_window]"
                  value={to_string(@model_options["context_window"] || "")}
                  label="Context size (tokens)"
                  options={
                    primary_context_choices(@model_catalog, @agent, @model_options["context_window"])
                  }
                />
                <ModelSettings.compact_ratio_input
                  name="model_options[compact_ratio]"
                  value={@model_options["compact_ratio"]}
                />
              </div>
              <ModelSettings.backups_editor
                agent={@agent}
                catalog={@model_catalog}
                options={@model_options}
              />
            </section>

            <.voice_settings
              :if={AgentConfig.voice?(@agent) and render_tab?(@action, @active_tab, "overview")}
              agent={@agent}
              action={@action}
              active_tab={@active_tab}
              portrait={@portrait}
            />

            <.voice_model_settings
              :if={AgentConfig.voice?(@agent) and render_tab?(@action, @active_tab, "model")}
              agent={@agent}
              active_tab={@active_tab}
              editing={@action == :config}
              providers={@voice_providers}
            />

            <.voice_audio_settings
              :if={AgentConfig.voice?(@agent) and render_tab?(@action, @active_tab, "audio")}
              agent={@agent}
              active_tab={@active_tab}
              devices={@voice_devices}
            />

            <section
              :if={render_tab?(@action, @active_tab, "workspace")}
              class={tab_panel_class(@active_tab, "workspace")}
            >
              <div class="mb-5">
                <h3 class="text-lg font-semibold">Workspace</h3>
                <p class="text-sm text-on-surface-variant">
                  Agent-owned directory for memory files, notes, scratch files, and working artifacts.
                </p>
              </div>

              <div class="grid grid-cols-1 lg:grid-cols-[minmax(0,1fr)_18rem] gap-5">
                <div>
                  <.dm_input
                    type="text"
                    name="agent[workspace_path]"
                    value={@workspace_path}
                    label="Workspace directory"
                    placeholder="~/.synapsis/agents/main"
                  />
                  <p class="text-xs text-on-surface-variant mt-2">
                    The agent owns this directory. Store long-lived memory, notes, and local work files here.
                  </p>
                </div>

                <div class="rounded-lg border border-outline-variant bg-surface-container-high p-4 text-sm">
                  <div class="text-xs text-on-surface-variant mb-3">Suggested Layout</div>
                  <div class="space-y-2 font-mono text-xs">
                    <div>{@workspace_path}/memory</div>
                    <div>{@workspace_path}/notes</div>
                    <div>{@workspace_path}/work</div>
                  </div>
                </div>
              </div>
            </section>

            <section
              :if={render_tab?(@action, @active_tab, "tools")}
              class={tab_panel_class(@active_tab, "tools")}
            >
              <div class="flex flex-col gap-3 md:flex-row md:items-start md:justify-between mb-5">
                <h3 class="text-lg font-semibold">
                  {if AgentConfig.voice?(@agent), do: "Tools & delegation", else: "Tools"}
                </h3>
                <.dm_link navigate={~p"/settings/tools"}>
                  <.dm_btn type="button" variant="ghost" size="sm">Manage Toolsets</.dm_btn>
                </.dm_link>
              </div>

              <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
                <.dm_select
                  :if={AgentConfig.voice?(@agent)}
                  name="agent[voice_delegate]"
                  value={@agent.voice_delegate || ""}
                  label="Default task Agent"
                  options={voice_delegate_options(@agents, @agent.voice_delegate)}
                />
                <.permission_mode_control mode={@permission_mode} />
              </div>

              <div class="mt-5">
                <div class="mb-2 flex items-center justify-between gap-3">
                  <h4 class="text-sm font-medium">Toolsets</h4>
                  <.dm_link navigate={~p"/settings/tools/new"}>
                    <.dm_btn type="button" variant="ghost" size="xs">New Toolset</.dm_btn>
                  </.dm_link>
                </div>

                <%!-- A native submission still includes the group when the last option is cleared. --%>
                <input type="checkbox" name="agent[toolset_ids][]" value="" hidden checked />

                <div
                  :if={@toolsets != [] or @missing_toolset_ids != []}
                  class="grid grid-cols-1 md:grid-cols-2 gap-2"
                  data-testid="agent-toolset-list"
                >
                  <label
                    :for={toolset <- @toolsets}
                    data-toolset-id={toolset.id}
                    class="flex items-start gap-2 rounded border border-outline-variant bg-surface-container-high p-3 text-sm"
                  >
                    <input
                      type="checkbox"
                      name="agent[toolset_ids][]"
                      value={toolset.id}
                      checked={toolset.id in @selected_toolset_ids}
                    />
                    <span class="min-w-0">
                      <span class="font-medium">{toolset.name}</span>
                      <span class="block text-xs text-on-surface-variant">
                        {if toolset.tool_contract_version == 1,
                          do: "Native contract v1",
                          else: "Legacy contract v0"}
                        <span
                          :if={toolset.tool_contract_version != 1}
                          class="text-warning"
                        >
                          · incompatible version; migration required
                        </span>
                      </span>
                      <span class="block text-xs text-on-surface-variant">
                        {toolset.description || "#{length(toolset.tool_names || [])} tools"}
                      </span>
                    </span>
                  </label>
                  <label
                    :for={id <- @missing_toolset_ids}
                    data-unavailable-toolset={id}
                    class="flex items-start gap-2 rounded border border-outline-variant bg-surface-container-high p-3 text-sm"
                  >
                    <input
                      type="checkbox"
                      name="agent[toolset_ids][]"
                      value={id}
                      checked
                    />
                    <span class="min-w-0">
                      <span class="font-medium">Toolset unavailable</span>
                      <span class="block break-all font-mono text-xs text-on-surface-variant">{id}</span>
                    </span>
                  </label>
                </div>

                <div :if={@toolsets == []} class="text-sm text-on-surface-variant">
                  No toolsets are available. Create one in Settings → Tools.
                </div>
              </div>
            </section>

            <section
              :if={render_tab?(@action, @active_tab, "skills")}
              class={tab_panel_class(@active_tab, "skills")}
            >
              <div class="flex flex-col gap-3 md:flex-row md:items-start md:justify-between mb-5">
                <div>
                  <h3 class="text-lg font-semibold">Skills</h3>
                  <p class="text-sm text-on-surface-variant">
                    Enabled skills in Settings are shared by all agents.
                  </p>
                </div>
                <.dm_link navigate={~p"/settings/skills"}>
                  <.dm_btn type="button" variant="ghost" size="sm">Manage Skills</.dm_btn>
                </.dm_link>
              </div>

              <fieldset class="mb-5 space-y-3">
                <legend class="font-medium mb-2">Backplane discovery sources</legend>
                <p class="text-sm text-on-surface-variant">
                  Load each selected source’s always-returned summaries and search its catalog.
                </p>
                <input type="checkbox" name="backplane_skill_source_ids[]" value="" hidden checked />
                <label
                  :for={source <- @backplane_skill_sources}
                  class="flex items-start gap-3 text-sm"
                >
                  <input
                    type="checkbox"
                    name="backplane_skill_source_ids[]"
                    value={source.id}
                    checked={
                      source.id in ((@agent.config || %{})["backplane_skill_source_ids"] || [])
                    }
                  />
                  <span>{source.name}<span :if={!source.enabled} class="ml-2 text-warning">Disabled</span></span>
                </label>
                <p :if={@backplane_skill_sources == []} class="text-sm text-on-surface-variant">
                  Add a remote source in Settings → Skills.
                </p>
              </fieldset>
            </section>

            <section
              :if={render_tab?(@action, @active_tab, "prompt")}
              class={tab_panel_class(@active_tab, "prompt")}
            >
              <div class="mb-5">
                <h3 class="text-lg font-semibold">System Prompt</h3>
                <p class="text-sm text-on-surface-variant">
                  Base identity and behavior instructions for every conversation using this agent.
                </p>
              </div>

              <.dm_textarea
                name="agent[system_prompt]"
                value={@agent.system_prompt}
                rows={10}
                label="System Prompt"
                resize="vertical"
              />
            </section>

            <div class="flex items-center justify-end gap-2">
              <.dm_link navigate={~p"/agent/agents"} class="btn btn-ghost">Cancel</.dm_link>
              <.dm_btn type="submit" variant="primary">
                {if @action == :config and @active_tab == "workspace",
                  do: "Save workspace path",
                  else: "Save"}
              </.dm_btn>
            </div>
          </.react_form>

          <.live_component
            :if={@files_root}
            module={SynapsisWeb.AgentLive.Files}
            id={"agent-files-#{@agent.id}:#{@files_root}"}
            root={@files_root}
            management_path={config_path(@agent.id, "management")}
          />

          <p
            :if={@action == :config and @active_tab == "workspace" and is_nil(@files_root)}
            role="alert"
          >
            Agent unavailable.
          </p>

          <.portrait_dialog
            :if={@active_tab == "overview"}
            upload={@portrait_upload}
            portrait={@portrait}
            change={@portrait_change}
            error={@portrait_error}
          />

          <%= if @active_tab == "automation" do %>
            {live_render(@socket, SynapsisWeb.AgentLive.Automation,
              id: "agent-automation-#{@agent.id}",
              session: %{"agent_id" => @agent.id}
            )}
          <% end %>

          <section
            :if={@active_tab == "management"}
            class="rounded-lg border border-outline-variant bg-surface-container p-5"
          >
            <div class="mb-5">
              <h3 class="text-lg font-semibold">Management</h3>
              <p class="text-sm text-on-surface-variant">
                Guided setup, availability, and destructive controls for this agent.
              </p>
            </div>

            <div class="space-y-5">
              <div class="rounded-lg border border-outline-variant bg-surface-container-high p-4">
                <div class="flex flex-col gap-3 md:flex-row md:items-center md:justify-between">
                  <div>
                    <h4 class="font-semibold">Configuration Wizard</h4>
                    <p class="text-sm text-on-surface-variant mt-1">
                      {if AgentConfig.voice?(@agent),
                        do: "Walk through voice setup, delegation, and shared Agent settings.",
                        else:
                          "Walk through identity, model, workspace, tools, skills, and prompt setup."}
                    </p>
                  </div>
                  <.dm_btn type="button" variant="primary" size="sm" phx-click="start_wizard">
                    Start Wizard
                  </.dm_btn>
                </div>
              </div>

              <SynapsisWeb.AgentLive.WorkspaceSetup.panel
                :if={@workspace_setup}
                setup={@workspace_setup}
                agent={@agent}
              />

              <div class="rounded-lg border border-outline-variant bg-surface-container-high p-4">
                <div class="flex flex-col gap-3 md:flex-row md:items-center md:justify-between">
                  <div>
                    <h4 class="font-semibold">Availability</h4>
                    <p class="text-sm text-on-surface-variant mt-1">
                      Disabled agents stay configured but cannot be selected for new chat sessions.
                    </p>
                  </div>
                  <.dm_btn
                    :if={@agent.enabled}
                    type="button"
                    variant="ghost"
                    size="sm"
                    phx-click="set_agent_enabled"
                    phx-value-enabled="false"
                  >
                    Disable Agent
                  </.dm_btn>
                  <.dm_btn
                    :if={!@agent.enabled}
                    type="button"
                    variant="primary"
                    size="sm"
                    phx-click="set_agent_enabled"
                    phx-value-enabled="true"
                  >
                    Enable Agent
                  </.dm_btn>
                </div>
              </div>

              <.react_form
                :if={deletable_agent?(@agent)}
                for={%{}}
                id="agent-delete-form"
                draft={@delete_draft}
                phx-submit="delete_agent"
                class="space-y-4"
              >
                <div class="rounded-lg border border-error bg-error-container text-on-error-container p-4">
                  <div class="font-medium">Delete Agent</div>
                  <p class="text-sm mt-1">
                    Permanently remove this agent configuration. Type
                    <span class="font-mono">{@delete_confirmation}</span>
                    to confirm.
                  </p>
                </div>

                <.dm_input
                  type="text"
                  name="confirmation"
                  value=""
                  label="Confirmation"
                  placeholder={@delete_confirmation}
                />

                <div class="flex justify-end">
                  <.dm_btn type="submit" variant="error">
                    Delete Agent
                  </.dm_btn>
                </div>
              </.react_form>

              <div
                :if={!deletable_agent?(@agent)}
                class="rounded-lg border border-outline-variant bg-surface-container-high p-4 text-sm text-on-surface-variant"
              >
                Default agent cannot be deleted.
              </div>
            </div>
          </section>
        </div>
      </div>
    </div>
    """
  end

  attr :action, :atom, required: true
  attr :agent_id, :string, required: true
  attr :label, :string, required: true
  attr :tab, :string, required: true
  attr :icon, :string, required: true
  attr :current, :boolean, required: true

  defp config_tab_link(assigns) do
    assigns =
      assign(assigns, :class, [
        "w-full flex items-center gap-2 rounded-md px-3 py-2 text-left text-sm font-medium transition-colors",
        if(assigns.current,
          do: "bg-primary text-primary-content",
          else: "text-on-surface-variant hover:bg-surface-container-high"
        )
      ])

    ~H"""
    <.link
      :if={@action == :config}
      patch={config_path(@agent_id, @tab)}
      aria-current={@current && "page"}
      class={@class}
    >
      <.dm_mdi name={@icon} class="w-4 h-4 shrink-0" />
      <span>{@label}</span>
    </.link>
    <button
      :if={@action == :new}
      type="button"
      phx-click="switch_config_tab"
      phx-value-tab={@tab}
      aria-current={@current && "true"}
      class={@class}
    >
      <.dm_mdi name={@icon} class="w-4 h-4 shrink-0" />
      <span>{@label}</span>
    </button>
    """
  end

  defp agent_type_picker(assigns) do
    assigns = assign(assigns, :types, @agent_types)

    ~H"""
    <section class="max-w-xl rounded-lg border border-outline-variant bg-surface-container p-5">
      <h2 class="text-xl font-bold mb-1">Agent type</h2>
      <p class="text-sm text-on-surface-variant mb-4">The type is permanent once created.</p>
      <ul class="grid gap-2">
        <li :for={{kind, label, description} <- @types}>
          <.dm_link
            navigate={~p"/agent/agents/new/type/#{kind}"}
            class="flex items-center justify-between gap-3 rounded-lg border border-outline-variant p-3 focus-visible:outline-2 focus-visible:outline-primary"
          >
            <div>
              <div class="font-semibold">{label}</div>
              <div class="text-sm text-on-surface-variant">{description}</div>
            </div>
            <.dm_mdi name="chevron-right" class="w-5 h-5 shrink-0" />
          </.dm_link>
        </li>
      </ul>
      <.dm_link navigate={~p"/agent/agents"} class="btn btn-ghost btn-sm mt-4">Cancel</.dm_link>
    </section>
    """
  end

  attr :agent, :map, required: true
  attr :portrait, :string, default: nil

  defp assistant_name_row(assigns) do
    ~H"""
    <div class="flex max-w-sm items-end gap-3">
      <button
        type="button"
        data-edit-agent-portrait
        aria-label="Edit portrait"
        aria-haspopup="dialog"
        aria-controls="agent-portrait-dialog"
        title="Edit portrait"
        class="shrink-0 cursor-pointer select-none touch-manipulation rounded-full ring-1 ring-outline-variant hover:ring-2 hover:ring-primary focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary"
      >
        <.agent_portrait src={@portrait} class="size-14" draggable="false" />
      </button>
      <.dm_input
        id="agent-assistant-name"
        name="agent[assistant_name]"
        value={form_assistant_name(@agent)}
        label="Name"
        maxlength="80"
        class="min-w-0 flex-1"
      />
    </div>
    """
  end

  attr :profile, :string, default: nil

  defp assistant_profile_field(assigns) do
    ~H"""
    <.dm_textarea
      id="agent-assistant-profile"
      name="agent[assistant_profile]"
      value={@profile}
      rows={4}
      label="Assistant profile"
      helper="After saving, the model receives the Name and Assistant profile in its system context on the next text or voice turn."
    />
    """
  end

  attr :upload, :map, required: true
  attr :portrait, :string, default: nil
  attr :change, :any, required: true
  attr :error, :string, default: nil

  defp portrait_dialog(assigns) do
    ~H"""
    <.dm_modal id="agent-portrait-dialog" size="sm">
      <:title>Edit portrait</:title>
      <:body>
        <form id="agent-portrait-form" phx-change="change_portrait" class="space-y-4">
          <.agent_portrait
            id="agent-portrait-preview"
            src={@portrait}
            class="mx-auto size-28"
            phx-hook="AgentPortraitEditor"
          />
          <div class="min-w-0">
            <label for={@upload.ref} class="form-label block mb-2">Upload a portrait</label>
            <.live_file_input
              upload={@upload}
              class="file-input w-full"
              aria-describedby="agent-portrait-help"
            />
            <p id="agent-portrait-help" class="mt-1 text-xs text-on-surface-variant">
              PNG, JPEG, WebP, or GIF, up to 1 MiB.
            </p>
          </div>
          <p
            :for={entry <- @upload.entries}
            :if={upload_errors(@upload, entry) == []}
            class="text-sm"
            role="status"
          >
            Uploading {entry.client_name} ({entry.progress}%)
          </p>
          <p :if={@error || portrait_upload_error?(@upload)} class="text-sm text-error" role="alert">
            {@error || "Choose one PNG, JPEG, WebP, or GIF image up to 1 MiB."}
          </p>
          <div class="flex flex-wrap gap-2">
            <.dm_btn
              :if={@portrait && @upload.entries == []}
              type="button"
              variant="ghost"
              size="sm"
              phx-click="use_default_portrait"
            >
              Use default
            </.dm_btn>
            <.dm_btn
              :if={
                @change != :keep || @error || @upload.entries != [] || portrait_upload_error?(@upload)
              }
              type="button"
              variant="ghost"
              size="sm"
              phx-click="reset_portrait"
            >
              Discard portrait change
            </.dm_btn>
          </div>
        </form>
      </:body>
      <:footer>
        <.dm_btn type="button" variant="primary" command="close" commandfor="agent-portrait-dialog">
          Done
        </.dm_btn>
      </:footer>
    </.dm_modal>
    """
  end

  defp staged_portrait(_saved, {:replace, uri}), do: uri
  defp staged_portrait(_saved, :remove), do: nil
  defp staged_portrait(saved, :keep), do: saved

  attr :agent, :map, required: true
  attr :action, :atom, required: true
  attr :active_tab, :string, required: true
  attr :portrait, :string, default: nil

  defp voice_settings(assigns) do
    ~H"""
    <section class={tab_panel_class(@active_tab, "overview")} data-voice-settings>
      <h3 class="text-lg font-semibold mb-5">Voice setup</h3>
      <p :if={@agent.kind == :host_voice} class="mb-5 text-sm text-on-surface-variant">
        One Device Voice Agent owns this server’s microphone and speaker and uses one fixed conversation.
      </p>

      <fieldset :if={@action == :new} class="min-w-0" data-voice-required>
        <legend class="font-semibold mb-4">Required settings</legend>
        <div class="max-w-sm">
          <div :if={@action == :new}>
            <.dm_input
              id={voice_field_id(:name)}
              name="agent[name]"
              value={@agent.name}
              label="Agent key"
              placeholder="voice-assistant"
              helper="Use lowercase letters, digits, hyphens, or underscores."
              required
            />
            <.native_field_error id={voice_field_id(:name)} />
          </div>
        </div>
      </fieldset>
      <.overview_metric :if={@action == :config} label="Agent ID" value={@agent.id} mono />

      <div class="border-t border-outline-variant mt-6 pt-5">
        <h4 class="font-semibold mb-4">
          {if @agent.voice_api == "openai_live",
            do: "Live conversation",
            else: "Realtime conversation"}
        </h4>
        <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
          <.dm_select
            name="agent[voice]"
            label="Voice"
            value={@agent.voice}
            options={
              Enum.map(AgentConfig.valid_voices(@agent.voice_api), &{&1, String.capitalize(&1)})
            }
          />
          <.dm_select
            :if={@agent.voice_api != "openai_live"}
            name="agent[voice_turn_detection]"
            label="Turn detection"
            value={@agent.voice_turn_detection}
            options={[{"server_vad", "Server VAD"}, {"manual", "Manual (push to send)"}]}
          />
        </div>
      </div>

      <div class="border-t border-outline-variant mt-6 pt-5">
        <h4 class="font-semibold mb-4">Profile</h4>
        <div class="space-y-4">
          <.assistant_name_row agent={@agent} portrait={@portrait} />
          <.assistant_profile_field profile={@agent.assistant_profile} />
        </div>
      </div>
    </section>
    """
  end

  attr :agent, :map, required: true
  attr :active_tab, :string, required: true
  attr :editing, :boolean, required: true
  attr :providers, :map, required: true

  defp voice_model_settings(assigns) do
    live? = assigns.agent.voice_api == "openai_live"
    example = if live?, do: "gpt-live-1.1", else: "openai/gpt-realtime"
    assigns = assign(assigns, live?: live?, model_example: example)

    ~H"""
    <section class={tab_panel_class(@active_tab, "model")} data-voice-model-settings>
      <h3 class="text-lg font-semibold mb-5">Model</h3>
      <fieldset class="grid grid-cols-1 lg:grid-cols-2 gap-4 min-w-0">
        <legend class="font-semibold mb-4">Required settings</legend>
        <div>
          <.dm_select
            id={voice_field_id(:voice_api)}
            name="agent[voice_api]"
            label="Voice API"
            options={[{"backplane_realtime", "Backplane Realtime"}, {"openai_live", "OpenAI Live"}]}
            value={@agent.voice_api}
          />
          <.native_field_error id={voice_field_id(:voice_api)} />
        </div>
        <div>
          <.dm_select
            id={voice_field_id(:provider)}
            name="agent[voice_provider]"
            label={if @live?, do: "Live connection", else: "Backplane connection"}
            options={voice_provider_options(@providers, @agent)}
            value={@agent.provider || ""}
            aria-required="true"
          />
          <.native_field_error id={voice_field_id(:provider)} />
          <p
            :if={@live? and @providers["openai_live"] == []}
            role="status"
            class="mt-1 text-sm text-on-surface-variant"
          >
            No OpenAI or Backplane connection with an API key is available.
            <.dm_link navigate={~p"/settings/providers"} class="link">
              Configure a connection in Providers
            </.dm_link>
          </p>
        </div>
        <div>
          <.dm_input
            id={voice_field_id(:voice_model)}
            name="agent[voice_model]"
            value={@agent.voice_model}
            label={if @live?, do: "Live model", else: "Realtime model"}
            placeholder={@model_example}
            helper={
              if @live?,
                do:
                  "For direct OpenAI, enter a native model ID such as gpt-live-1.1. For Backplane, enter the gateway model ID, such as openai/gpt-live-1.1.",
                else: "Enter a full provider/model ID, such as #{@model_example}."
            }
            list={unless @live?, do: "agent-realtime-models"}
            required
          />
          <.native_field_error id={voice_field_id(:voice_model)} />
        </div>
        <.dm_select
          :if={@editing and @agent.voice not in AgentConfig.valid_voices(@agent.voice_api)}
          name="agent[replacement_voice]"
          label={"Replace unavailable voice (#{@agent.voice})"}
          options={Enum.map(AgentConfig.valid_voices(@agent.voice_api), &{&1, String.capitalize(&1)})}
          value="marin"
        />
      </fieldset>
      <p :if={@live? and @agent.kind == :host_voice} class="mt-4 text-sm text-on-surface-variant">
        OpenAI bills for the time this device is connected. Muting the microphone or closing
        this page keeps the call active. Hang up to end the session and its duration charges.
      </p>
    </section>
    """
  end

  attr :agent, :map, required: true
  attr :active_tab, :string, required: true
  attr :devices, :any, required: true

  defp voice_audio_settings(assigns) do
    ~H"""
    <section
      id="agent-voice-audio-settings"
      class={tab_panel_class(@active_tab, "audio")}
      data-voice-audio-settings
    >
      <input type="hidden" name="agent[audio_mode]" value={voice_audio_mode(@agent.kind)} />

      <div class="space-y-6">
        <section
          :for={{mode, title} <- [voice_audio_profile(@agent.kind)]}
          id={"agent-voice-#{mode}-audio"}
          aria-labelledby={"agent-voice-#{mode}-heading"}
          data-voice-audio-profile={mode}
          class="border-t border-outline-variant pt-4"
        >
          <div class="mb-3 flex flex-wrap items-center justify-between gap-x-3 gap-y-2">
            <h3 id={"agent-voice-#{mode}-heading"} class="font-semibold">{title}</h3>
            <.dm_btn
              :if={mode == "host"}
              type="button"
              variant="ghost"
              size="sm"
              phx-click="refresh_voice_devices"
            >
              <.dm_mdi name="refresh" class="size-4" /> Refresh host devices
            </.dm_btn>
            <.dm_btn
              :if={mode == "browser"}
              type="button"
              variant="ghost"
              size="sm"
              data-voice-discover-browser
            >
              <.dm_mdi name="refresh" class="size-4" /> Discover browser devices
            </.dm_btn>
          </div>
          <p
            :if={mode == "host"}
            data-host-device-status
            class="mb-3 text-sm text-on-surface-variant empty:hidden data-[state=error]:text-error"
            role="status"
          >
            {if @devices == :unavailable, do: "Could not load host audio devices."}
          </p>
          <div
            :if={mode == "browser"}
            id="agent-browser-device-status"
            phx-update="ignore"
            role="status"
          >
            <p data-browser-device-status class="mb-3 text-sm text-on-surface-variant empty:hidden">
            </p>
          </div>
          <div class="grid grid-cols-[repeat(auto-fit,minmax(min(100%,21rem),1fr))] gap-4">
            <.voice_device_settings
              :for={
                {kind, label, icon, direction, list} <- [
                  {"microphone", "Microphone", "microphone-outline", :input, "inputs"},
                  {"speaker", "Speaker", "volume-high", :output, "outputs"}
                ]
              }
              mode={mode}
              kind={kind}
              label={label}
              icon={icon}
              list={list}
              device={
                AgentConfig.audio_fields(mode)[
                  if(direction == :input, do: :input_device, else: :output_device)
                ]
              }
              level={
                AgentConfig.audio_fields(mode)[
                  if(direction == :input, do: :input_volume, else: :output_volume)
                ]
              }
              agent={@agent}
              devices={
                if(mode == "host" and is_map(@devices), do: Map.get(@devices, list, []), else: [])
              }
              discovered={mode == "host" and is_map(@devices)}
            />
          </div>
        </section>
      </div>
      <p class="mt-4 text-sm text-on-surface-variant">
        Saved settings apply when you start a call.
      </p>
    </section>
    """
  end

  attr :mode, :string, required: true
  attr :kind, :string, required: true
  attr :label, :string, required: true
  attr :icon, :string, required: true
  attr :list, :string, required: true
  attr :device, :atom, required: true
  attr :level, :atom, required: true
  attr :agent, :map, required: true
  attr :devices, :list, required: true
  attr :discovered, :boolean, required: true

  defp voice_device_settings(assigns) do
    assigns =
      assign(assigns,
        card_id: "agent-voice-#{assigns.mode}-#{assigns.kind}",
        selected: Map.get(assigns.agent, assigns.device) || "",
        volume: Map.get(assigns.agent, assigns.level)
      )

    ~H"""
    <section
      aria-labelledby={"#{@card_id}-heading"}
      data-voice-device-card
      class="min-w-0 rounded-lg border border-outline-variant bg-surface-container-low p-4"
    >
      <h4 id={"#{@card_id}-heading"} class="mb-4 flex items-center gap-2 font-semibold">
        <.dm_mdi name={@icon} class="size-5 text-primary" /> {@label}
      </h4>
      <.dm_select
        id={voice_field_id(@device)}
        name={"agent[#{@device}]"}
        value={@selected}
        label="Device"
        aria-label={"#{@label} device"}
        select_class="w-full"
        options={voice_device_options(@devices, @selected, @discovered)}
        data-voice-device
        data-voice-device-list={@list}
      />
      <.native_field_error id={voice_field_id(@device)} />

      <div class="mt-4">
        <div class="mb-2 flex items-center justify-between gap-2">
          <label for={voice_field_id(@level)} class="form-label">Volume</label>
          <span class="text-sm tabular-nums text-on-surface-variant" data-voice-volume-current>
            {if(@volume in [nil, ""], do: "Default", else: "#{@volume}%")}
          </span>
        </div>
        <input type="hidden" name={"agent[#{@level}]"} value={@volume} data-voice-volume-value />
        <.dm_slider
          id={voice_field_id(@level)}
          name={nil}
          value={if(@volume in [nil, ""], do: 100, else: @volume)}
          max={AgentConfig.max_audio_volume(@mode)}
          show_value={false}
          slider_class="range range-primary range-sm w-full"
          aria-label={"#{@label} volume"}
          data-voice-volume-range
        />
        <.native_field_error id={voice_field_id(@level)} />
      </div>
      <div class="mt-4 flex flex-wrap items-center gap-x-3 gap-y-2">
        <.dm_btn type="button" variant="secondary" size="sm" data-voice-test={@kind}>
          Test {@kind}
        </.dm_btn>
        <.dm_btn
          type="button"
          variant="ghost"
          size="sm"
          data-voice-volume-reset
          hidden={@volume in [nil, ""]}
        >
          Use default volume
        </.dm_btn>
      </div>
      <div id={"#{@card_id}-preview"} phx-update="ignore">
        <div role="status">
          <p
            data-voice-test-status
            class="mt-3 text-sm text-on-surface-variant empty:hidden data-[state=error]:text-error"
          >
          </p>
        </div>
        <progress
          :if={@kind == "microphone"}
          data-voice-test-meter
          class="progress progress-primary mt-1 h-2 w-full"
          max="100"
          value="0"
          aria-label="Microphone peak level"
          hidden
        ></progress>
      </div>
    </section>
    """
  end

  defp voice_device_options(devices, selected, discovered?) do
    options = for %{"id" => id, "label" => label} <- devices, id != "", do: {id, label}

    unavailable =
      if selected != "" and not List.keymember?(options, selected, 0) do
        [{selected, if(discovered?, do: "Saved device (unavailable)", else: "Saved device")}]
      else
        []
      end

    [{"", "System default"} | options ++ unavailable]
  end

  defp maybe_discover_host_devices(
         %{
           assigns: %{
             agent: %AgentConfig{kind: :host_voice},
             active_config_tab: "audio",
             voice_devices: nil
           }
         } = socket
       ) do
    if connected?(socket), do: discover_host_devices(socket), else: socket
  end

  defp maybe_discover_host_devices(socket), do: socket

  defp discover_host_devices(%{assigns: %{agent: %AgentConfig{kind: :host_voice}}} = socket) do
    socket
    |> assign(voice_devices: :loading)
    |> start_async(:voice_devices, fn -> Synapsis.VoiceSession.devices(:host) end)
    |> push_event("voice_host_devices", %{status: "loading"})
  end

  defp discover_host_devices(socket), do: socket

  attr :id, :string, required: true

  defp native_field_error(assigns) do
    ~H"""
    <p
      id={"#{@id}-error"}
      data-native-field-error={@id}
      class="text-sm text-error mt-1"
      aria-live="polite"
      hidden
    >
    </p>
    """
  end

  attr :models, :list, required: true
  attr :status, :any, required: true
  attr :provider, :string, required: true

  defp realtime_catalog(assigns) do
    ~H"""
    <%!-- Keep asynchronous results out of the React mount so a refresh preserves current input. --%>
    <datalist id="agent-realtime-models">
      <option :for={model <- @models} value={model.id}>{model.name}</option>
    </datalist>
    <div class="flex flex-wrap items-center gap-x-4 gap-y-2 mb-3">
      <.dm_btn
        size="sm"
        type="button"
        variant="ghost"
        phx-click="refresh_realtime_models"
        disabled={@provider in [nil, ""] or @status == :loading}
      >
        Refresh Realtime models
      </.dm_btn>
      <span role="status" class="text-sm text-on-surface-variant">
        {realtime_catalog_message(@status, @models)}
      </span>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :mono, :boolean, default: false

  defp overview_metric(assigns) do
    ~H"""
    <div>
      <div class="text-xs text-on-surface-variant mb-1">{@label}</div>
      <div class={["text-sm break-words", if(@mono, do: "font-mono", else: "font-medium")]}>
        {@value}
      </div>
    </div>
    """
  end

  defp assign_common(socket) do
    model_catalog = Providers.configured_models()

    assign(socket,
      model_catalog: model_catalog,
      agents: AgentConfigs.list(),
      toolsets: Toolsets.list(),
      backplane_skill_sources:
        Enum.filter(
          Synapsis.Backplane.Connection.list(),
          &Synapsis.Backplane.Connection.surface_enabled?(&1, "skills")
        ),
      providers: load_providers(model_catalog),
      voice_providers: voice_providers()
    )
  end

  defp apply_action(socket, :index, _params) do
    assign(socket, page_title: "Agents", agent: nil, wizard_mode: false)
  end

  defp apply_action(socket, :select_type, _params), do: assign(socket, page_title: "New Agent")

  defp apply_action(socket, :new, %{"kind" => selected}) do
    case Ecto.Enum.cast_value(AgentConfig, :kind, selected) do
      {:ok, kind} ->
        assign(socket,
          page_title: "New #{agent_kind_label(kind)}",
          agent: %AgentConfig{
            kind: kind,
            audio_mode: if(kind == :host_voice, do: "host", else: "browser"),
            tool_contract_version: 1,
            tools: [],
            enabled: true,
            config: %{"mcp_selection" => %{"default" => "all", "sources" => %{}}}
          },
          active_config_tab: "overview",
          voice_field_validation: %{},
          wizard_mode: false
        )

      :error ->
        push_navigate(socket, to: ~p"/agent/agents/new")
    end
  end

  defp apply_action(socket, :config, %{"id" => id, "tab" => "files"}) do
    push_navigate(socket, to: config_path(id, "workspace"), replace: true)
  end

  defp apply_action(socket, :config, %{"id" => id} = params) do
    tab = Map.get(params, "tab", "overview")

    case get_agent_config(id) do
      %AgentConfig{} = agent ->
        if Enum.any?(config_tabs(:config, agent.kind), fn {_, key, _} -> key == tab end) do
          open_config_tab(socket, agent, tab)
        else
          push_navigate(socket, to: config_path(agent.id, "overview"))
        end

      nil ->
        socket
        |> put_flash(:error, "Agent not found")
        |> push_navigate(to: ~p"/agent/agents")
    end
  end

  defp open_config_tab(socket, agent, tab) do
    same_agent = match?(%AgentConfig{id: id} when id == agent.id, socket.assigns.agent)
    same_kind = socket.assigns.config_kind == agent.kind
    socket = if same_agent and same_kind, do: socket, else: reset_portrait(socket)

    drafts =
      if same_agent and same_kind do
        case react_form_draft(socket.assigns, "agent-config-form") do
          %{} = values ->
            Map.put(socket.assigns.config_drafts, socket.assigns.active_config_tab, values)

          nil ->
            socket.assigns.config_drafts
        end
      else
        %{}
      end

    {draft, drafts} = Map.pop(drafts, tab)
    values = draft && config_form_params(draft, tab, agent.kind)

    socket =
      socket
      |> assign(
        page_title: "Agent Config",
        agent: agent,
        active_config_tab: tab,
        workspace_setup: if(tab == "management", do: workspace_setup(agent)),
        config_kind: agent.kind,
        config_drafts: drafts,
        voice_field_validation: %{},
        form_revision: socket.assigns.form_revision + 1,
        wizard_mode: same_agent and socket.assigns.wizard_mode and tab != "management"
      )
      |> update(:react_form_drafts, fn forms ->
        if values,
          do: Map.put(forms, "agent-config-form", values),
          else: Map.delete(forms, "agent-config-form")
      end)

    if values, do: preview_config_form(socket, values), else: socket
  end

  defp workspace_setup(agent, message \\ nil) do
    root = Path.expand(workspace_path(agent))

    {status, guide} =
      case WorkspaceFiles.onboarding_status(root) do
        {:ok, :pending} ->
          case WorkspaceFiles.read_bootstrap(root) do
            {:ok, guide} -> {:pending, guide}
            {:error, _reason} -> {:unavailable, nil}
          end

        {:ok, status} ->
          {status, nil}

        {:error, _reason} ->
          {:unavailable, nil}
      end

    %{root: root, status: status, guide: guide, reviewing: false, message: message}
  end

  defp config_path(id, tab), do: ~p"/agent/agents/#{id}/config/#{tab}"

  defp config_form_params(params, tab, kind) do
    attrs =
      case params["agent"] do
        %{} = attrs -> attrs
        _ -> %{}
      end

    fields =
      case tab do
        "overview" when kind == :standard ->
          @overview_fields

        "overview" ->
          @overview_fields ++ ~w(voice voice_turn_detection)

        "model" ->
          if kind == :standard, do: @standard_model_fields, else: @voice_model_fields

        "workspace" ->
          ["workspace_path"]

        "tools" ->
          if kind == :standard, do: @tools_fields, else: ["voice_delegate" | @tools_fields]

        "audio" when kind in [:voice, :host_voice] ->
          kind
          |> voice_audio_mode()
          |> AgentConfig.audio_fields()
          |> Keyword.values()
          |> Enum.map(&Atom.to_string/1)

        "prompt" ->
          ["system_prompt"]

        _ ->
          []
      end

    groups =
      case tab do
        "model" when kind == :standard -> ["model_options"]
        "skills" -> ["backplane_skill_source_ids"]
        _ -> []
      end

    params |> Map.take(groups) |> Map.put("agent", Map.take(attrs, fields))
  end

  defp get_agent_config(id_or_name) do
    case Ecto.UUID.cast(id_or_name) do
      {:ok, id} -> AgentConfigs.get(id)
      :error -> AgentConfigs.get_by_name(id_or_name)
    end
  end

  defp agent_form_values(agent) do
    values =
      agent
      |> Map.from_struct()
      |> Map.take(
        [
          :name,
          :assistant_profile,
          :provider,
          :model,
          :voice_api,
          :voice_model,
          :voice,
          :voice_turn_detection,
          :audio_mode,
          :voice_delegate,
          :reasoning_effort,
          :system_prompt
        ] ++ Keyword.keys(@audio_fields)
      )
      |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
      |> Map.put("assistant_name", form_assistant_name(agent))
      |> Map.put("provider", if(agent.kind == :standard, do: agent.provider))
      |> Map.put("voice_provider", if(AgentConfig.voice?(agent), do: agent.provider))
      |> Map.put("reasoning_effort", agent.reasoning_effort || "medium")
      |> Map.put("workspace_path", workspace_path(agent))
      |> Map.put("permission_mode", permission_mode(agent))
      |> Map.put("toolset_ids", selected_toolset_ids(agent))
      |> Map.put(
        "provider_model_state",
        if(agent.kind == :standard, do: provider_model_state_value(agent))
      )

    %{
      "agent" => values,
      "backplane_skill_source_ids" => (agent.config || %{})["backplane_skill_source_ids"] || []
    }
  end

  defp handle_agent_save_result(socket, {:ok, %AgentConfig{} = agent}) do
    Providers.notify_changed()

    socket = put_flash(socket, :info, "Agent saved")

    if socket.assigns.live_action == :new do
      {:noreply, push_navigate(socket, to: ~p"/agent/agents")}
    else
      socket =
        if socket.assigns.active_config_tab == "overview",
          do: reset_portrait(socket),
          else: socket

      drafts =
        if agent.kind == socket.assigns.config_kind, do: socket.assigns.config_drafts, else: %{}

      {:noreply,
       socket
       |> assign(
         agent: agent,
         config_kind: agent.kind,
         config_drafts: drafts,
         agents: AgentConfigs.list(),
         voice_field_validation: %{},
         form_revision: socket.assigns.form_revision + 1
       )
       |> reset_react_form("agent-config-form")}
    end
  end

  defp handle_agent_save_result(socket, {:error, {:model_settings, message}}),
    do: {:noreply, put_flash(socket, :error, message)}

  defp handle_agent_save_result(socket, {:error, %Ecto.Changeset{} = changeset}) do
    {:noreply,
     socket
     |> show_voice_save_errors(changeset)
     |> put_flash(:error, save_error(changeset))}
  end

  defp handle_agent_save_result(socket, {:error, reason}),
    do: {:noreply, put_flash(socket, :error, save_error(reason))}

  defp create_agent(attrs, params, socket) do
    with :ok <- validate_live_provider(socket.assigns.agent, attrs),
         {:ok, attrs} <-
           ModelSettings.put_config(
             attrs,
             params["model_options"],
             socket.assigns.agent,
             socket.assigns.model_catalog
           ) do
      AgentConfigs.create(attrs)
    end
  end

  defp portrait_attrs(attrs, socket) do
    upload = socket.assigns.uploads.portrait

    cond do
      socket.assigns.portrait_error || portrait_upload_error?(upload) ->
        {:error, :invalid_portrait}

      upload.entries != [] ->
        {:error, :portrait_upload_in_progress}

      true ->
        case socket.assigns.portrait_change do
          {:replace, uri} -> {:ok, Map.put(attrs, "portrait", uri)}
          :remove -> {:ok, Map.put(attrs, "portrait", nil)}
          :keep -> {:ok, attrs}
        end
    end
  end

  defp portrait_upload_error?(upload) do
    upload_errors(upload) != [] or Enum.any?(upload.entries, &(upload_errors(upload, &1) != []))
  end

  defp handle_portrait_progress(:portrait, %{done?: true} = entry, socket) do
    case consume_uploaded_entry(socket, entry, &read_portrait(&1.path, entry)) do
      {:ok, uri} ->
        {:noreply, assign(socket, portrait_change: {:replace, uri}, portrait_error: nil)}

      {:error, message} ->
        {:noreply, assign(socket, portrait_error: message)}
    end
  end

  defp handle_portrait_progress(:portrait, _entry, socket), do: {:noreply, socket}

  defp read_portrait(path, entry) do
    media_type = Image.media_type(entry.client_name |> Path.extname() |> String.downcase())

    result =
      with {:ok, bytes} when byte_size(bytes) <= @portrait_max_bytes <- File.read(path),
           data = Base.encode64(bytes),
           {:ok, [_]} <- Image.decode_payloads([%{"media_type" => media_type, "data" => data}]) do
        {:ok, "data:#{media_type};base64,#{data}"}
      else
        _ -> {:error, "Choose a valid PNG, JPEG, WebP, or GIF image up to 1 MiB."}
      end

    {:ok, result}
  end

  defp reset_portrait(socket) do
    Enum.reduce(socket.assigns.uploads.portrait.entries, socket, fn entry, acc ->
      cancel_upload(acc, :portrait, entry.ref)
    end)
    |> assign(portrait_change: :keep, portrait_error: nil)
  end

  defp save_config_tab("overview", agent, %{"agent" => attrs}, socket) do
    with {:ok, attrs} <- portrait_attrs(attrs, socket) do
      AgentConfigs.update(agent, attrs)
    end
  end

  defp save_config_tab("model", agent, %{"agent" => attrs} = params, socket) do
    {replacement, attrs} = Map.pop(attrs, "replacement_voice")
    api = Map.get(attrs, "voice_api", agent.voice_api)

    attrs =
      if replacement && api != agent.voice_api &&
           agent.voice not in AgentConfig.valid_voices(api),
         do: Map.put(attrs, "voice", replacement),
         else: attrs

    attrs =
      attrs
      |> Map.put("kind", Atom.to_string(agent.kind))
      |> normalize_model_attrs()

    with :ok <- validate_live_provider(agent, attrs),
         {:ok, attrs} <-
           ModelSettings.put_config(
             attrs,
             params["model_options"],
             agent,
             socket.assigns.model_catalog
           ) do
      AgentConfigs.update(agent, attrs)
    end
  end

  defp save_config_tab("workspace", agent, %{"agent" => %{"workspace_path" => path}}, _socket) do
    config =
      Map.put(
        agent_config_map(agent),
        "workspace_path",
        normalize_workspace_path(path, agent, %{})
      )

    AgentConfigs.update(agent, %{"config" => config})
  end

  defp save_config_tab("skills", agent, params, _socket) do
    config = put_backplane_skill_sources(agent_config_map(agent), params)

    AgentConfigs.update(agent, %{"config" => config})
  end

  defp save_config_tab("tools", agent, %{"agent" => attrs}, _socket) do
    attrs =
      attrs
      |> normalize_toolset_attrs(agent)
      |> normalize_blank("toolset_id")
      |> normalize_permission_mode(agent)

    AgentConfigs.update(agent, attrs)
  end

  defp save_config_tab(tab, agent, %{"agent" => attrs}, _socket)
       when tab in ["audio", "prompt", "workspace"] do
    AgentConfigs.update(agent, attrs)
  end

  defp save_config_tab(_tab, _agent, _params, _socket), do: {:error, :unsupported_action}

  defp validate_live_provider(%AgentConfig{kind: kind} = agent, attrs)
       when kind in [:voice, :host_voice] do
    if Map.get(attrs, "voice_api", agent.voice_api) == "openai_live" do
      changeset =
        agent
        |> AgentConfig.changeset(attrs)
        |> validate_live_connection(&Providers.runtime_config/1)

      if changeset.valid?, do: :ok, else: {:error, changeset}
    else
      :ok
    end
  end

  defp validate_live_provider(_agent, _attrs), do: :ok

  defp validate_live_connection(changeset, lookup) do
    provider = Ecto.Changeset.get_field(changeset, :provider)
    model = Ecto.Changeset.get_field(changeset, :voice_model)

    if Ecto.Changeset.get_field(changeset, :voice_api) == "openai_live" and is_binary(provider) do
      with {:ok, config} <- lookup.(provider),
           {:ok, _connection} <- OpenAILive.connection(config, model) do
        changeset
      else
        {:error, :invalid_live_model} when model in [nil, ""] ->
          changeset

        {:error, :invalid_live_model} ->
          Ecto.Changeset.add_error(changeset, :voice_model, @direct_live_model_error)

        {:error, _} ->
          Ecto.Changeset.add_error(changeset, :provider, @live_provider_prompt)
      end
    else
      changeset
    end
  end

  defp put_backplane_skill_sources(config, %{"backplane_skill_source_ids" => ids}) do
    ids = ids |> List.wrap() |> Enum.reject(&(&1 == "")) |> Enum.uniq()

    if ids == [] and not Map.has_key?(config, "backplane_skill_source_ids"),
      do: config,
      else: Map.put(config, "backplane_skill_source_ids", ids)
  end

  defp put_backplane_skill_sources(config, _params), do: config

  defp normalize_agent_attrs(attrs, agent) do
    {workspace_path, attrs} = Map.pop(attrs, "workspace_path")

    attrs
    |> Map.put("kind", Atom.to_string(agent.kind))
    |> normalize_model_attrs()
    |> normalize_toolset_attrs(agent)
    |> normalize_blank("toolset_id")
    |> normalize_permission_mode(agent)
    |> Map.put("config", workspace_config(agent, attrs, workspace_path))
    |> Map.delete("enabled")
  end

  defp normalize_model_attrs(attrs) do
    attrs
    |> merge_agent_model_state()
    |> Map.drop(~w(voice_provider provider_model_state))
    |> normalize_blank("provider")
    |> normalize_blank("model")
  end

  defp preview_config_form(socket, %{"agent" => attrs}) do
    agent = preview_agent(socket.assigns.agent, attrs, socket.assigns.providers)

    previous = socket.assigns.agent

    socket =
      if agent.provider != previous.provider or agent.voice_api != previous.voice_api do
        socket
        |> cancel_async(:realtime_catalog)
        |> assign(realtime_models: [], realtime_catalog_status: :not_loaded)
      else
        socket
      end

    socket |> assign(agent: agent) |> validate_voice_fields(agent)
  end

  defp preview_agent(%AgentConfig{} = agent, attrs, providers) do
    attrs = normalize_toolset_attrs(attrs, agent)
    kind = agent.kind
    provider = attrs |> agent_form_provider(kind, agent.provider) |> normalize_form_value()
    models = models_for_provider(providers, provider)
    model = normalize_form_value(Map.get(attrs, "model", agent.model))

    model =
      if kind in [:voice, :host_voice] or
           {provider, model} == {agent.provider, agent.model} or model_supported?(model, models) do
        model
      else
        nil
      end

    agent =
      Enum.reduce(@audio_fields, agent, fn {field, _}, draft ->
        Map.replace!(
          draft,
          field,
          Map.get(attrs, Atom.to_string(field), Map.fetch!(draft, field))
        )
      end)

    %{
      agent
      | name: Map.get(attrs, "name", agent.name),
        assistant_name: Map.get(attrs, "assistant_name", agent.assistant_name),
        assistant_profile: Map.get(attrs, "assistant_profile", agent.assistant_profile),
        provider: provider,
        model: model,
        voice_api: Map.get(attrs, "voice_api", agent.voice_api),
        voice_model: Map.get(attrs, "voice_model", agent.voice_model),
        voice: Map.get(attrs, "voice", agent.voice),
        voice_turn_detection: Map.get(attrs, "voice_turn_detection", agent.voice_turn_detection),
        audio_mode:
          if(kind in [:voice, :host_voice], do: voice_audio_mode(kind), else: agent.audio_mode),
        voice_delegate: Map.get(attrs, "voice_delegate", agent.voice_delegate),
        reasoning_effort: Map.get(attrs, "reasoning_effort", agent.reasoning_effort),
        toolset_ids: preview_toolset_ids(agent, attrs),
        toolset_id: preview_legacy_toolset_id(agent, attrs),
        permission_mode:
          permission_mode(Map.get(attrs, "permission_mode", agent.permission_mode)),
        config: workspace_config(agent, attrs, Map.get(attrs, "workspace_path"))
    }
  end

  defp preview_agent(agent, _attrs, _providers), do: agent

  defp agent_kind_label(kind), do: @agent_types |> List.keyfind(kind, 0) |> elem(1)
  defp voice_audio_mode(:host_voice), do: "host"
  defp voice_audio_mode(:voice), do: "browser"
  defp voice_audio_profile(:host_voice), do: {"host", "Host audio"}
  defp voice_audio_profile(:voice), do: {"browser", "Web audio"}

  defp agent_form_provider(%{"voice_provider" => provider}, kind, _default)
       when kind in [:voice, :host_voice],
       do: provider

  defp agent_form_provider(attrs, _kind, default), do: Map.get(attrs, "provider", default)

  defp merge_agent_model_state(%{"kind" => kind, "voice_provider" => provider} = attrs)
       when kind in ["voice", "host_voice"],
       do: Map.put(attrs, "provider", provider)

  defp merge_agent_model_state(%{"kind" => kind} = attrs) when kind in ["voice", "host_voice"],
    do: attrs

  defp merge_agent_model_state(attrs), do: merge_provider_model_state(attrs)

  defp normalize_form_value(value) when value in [nil, ""], do: nil
  defp normalize_form_value(value), do: value

  defp normalize_blank(attrs, key) do
    case Map.get(attrs, key) do
      "" -> Map.put(attrs, key, nil)
      _ -> attrs
    end
  end

  defp normalize_toolset_attrs(%{"toolset_ids" => raw_ids} = attrs, agent) do
    submitted = normalize_toolset_ids(raw_ids)
    previous = selected_toolset_ids(agent)

    {toolset_ids, toolset_id} =
      if MapSet.new(submitted) == MapSet.new(previous) do
        {agent.toolset_ids || [], agent.toolset_id}
      else
        ids = reconcile_selection(raw_toolset_ids(agent), submitted)
        {ids, List.first(ids)}
      end

    attrs
    |> Map.put("toolset_ids", toolset_ids)
    |> Map.put("toolset_id", toolset_id || "")
  end

  defp normalize_toolset_attrs(%{"toolset_id" => toolset_id} = attrs, _agent) do
    case normalize_form_value(toolset_id) do
      nil -> Map.put(attrs, "toolset_ids", [])
      id -> Map.put(attrs, "toolset_ids", [id])
    end
  end

  defp normalize_toolset_attrs(attrs, _agent), do: attrs

  defp normalize_toolset_ids(ids) do
    ids
    |> List.wrap()
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.uniq()
  end

  defp preview_toolset_ids(%AgentConfig{}, %{"toolset_ids" => ids}) do
    ids
  end

  defp preview_toolset_ids(%AgentConfig{toolset_ids: ids}, _attrs), do: ids

  defp preview_legacy_toolset_id(%AgentConfig{}, %{"toolset_id" => id}),
    do: normalize_form_value(id)

  defp preview_legacy_toolset_id(%AgentConfig{} = agent, _attrs), do: agent.toolset_id

  defp merge_provider_model_state(attrs) do
    case decode_provider_model_state(Map.get(attrs, "provider_model_state")) do
      {:ok, state} ->
        attrs
        |> merge_provider_model_value("provider", Map.get(state, "provider"))
        |> merge_provider_model_value("model", Map.get(state, "model"))

      :error ->
        attrs
    end
  end

  defp merge_provider_model_value(attrs, key, state_value) do
    case {normalize_form_value(Map.get(attrs, key)), normalize_form_value(state_value)} do
      {nil, nil} -> attrs
      {nil, value} -> Map.put(attrs, key, value)
      {_value, _state_value} -> attrs
    end
  end

  defp decode_provider_model_state(value) when is_binary(value) and value != "" do
    case Formata.JSON.decode(value) do
      {:ok, %{} = state} -> {:ok, state}
      _ -> :error
    end
  end

  defp decode_provider_model_state(_value), do: :error

  defp normalize_permission_mode(attrs, agent) do
    existing_mode = if match?(%AgentConfig{}, agent), do: agent.permission_mode, else: nil
    mode = permission_mode(Map.get(attrs, "permission_mode", existing_mode))
    Map.put(attrs, "permission_mode", mode)
  end

  defp delete_agent(socket, %AgentConfig{} = agent, confirmation) do
    expected = delete_confirmation(agent)

    cond do
      AgentConfigs.protected?(agent) ->
        {:noreply, put_flash(socket, :error, "Default agents cannot be removed")}

      confirmation != expected ->
        {:noreply, put_flash(socket, :error, "Type #{expected} to confirm")}

      true ->
        case AgentConfigs.delete(agent) do
          {:ok, _agent} ->
            {:noreply,
             socket
             |> put_flash(:info, "Agent removed")
             |> push_navigate(to: ~p"/agent/agents")}

          {:error, :protected} ->
            {:noreply, put_flash(socket, :error, "Default agents cannot be removed")}

          {:error, _changeset} ->
            {:noreply, put_flash(socket, :error, "Failed to remove agent")}
        end
    end
  end

  defp move_wizard(socket, offset) do
    active_tab = socket.assigns.active_config_tab
    steps = wizard_steps(socket.assigns.config_kind || socket.assigns.agent.kind)
    current_index = Enum.find_index(steps, &(&1 == active_tab)) || 0
    next_index = current_index + offset
    bounded_index = max(0, min(next_index, length(steps) - 1))

    go_to_wizard_tab(socket, Enum.at(steps, bounded_index), true)
  end

  defp go_to_wizard_tab(socket, tab, wizard?) do
    socket
    |> assign(wizard_mode: wizard?)
    |> push_patch(to: config_path(socket.assigns.agent.id, tab))
  end

  defp config_tabs(:new, :standard) do
    [
      {"Overview", "overview", "view-dashboard-outline"},
      {"Model", "model", "brain"},
      {"Workspace", "workspace", "folder-outline"},
      {"Tools", "tools", "tools"},
      {"Skills", "skills", "lightning-bolt"},
      {"Prompt", "prompt", "text-box-outline"}
    ]
  end

  defp config_tabs(:new, kind) when kind in [:voice, :host_voice] do
    [
      {"Voice setup", "overview", "microphone-outline"},
      {"Model", "model", "brain"},
      {"Audio", "audio", "tune-variant"},
      {"Tools & delegation", "tools", "tools"},
      {"Prompt", "prompt", "text-box-outline"},
      {"Workspace", "workspace", "folder-outline"},
      {"Skills", "skills", "lightning-bolt"}
    ]
  end

  defp config_tabs(_action, kind),
    do:
      config_tabs(:new, kind) ++
        [
          {"Automation", "automation", "calendar-clock"},
          {"Management", "management", "cog-outline"}
        ]

  defp wizard_steps(:standard), do: @wizard_steps
  defp wizard_steps(kind) when kind in [:voice, :host_voice], do: @voice_wizard_steps

  defp editor_title(:new, agent), do: "New #{agent_kind_label(agent.kind)}"
  defp editor_title(:config, agent), do: agent_label(agent)

  defp show_tool_notice?(agent, tab), do: agent.kind == :standard or tab == "tools"

  defp deletable_agent?(%AgentConfig{} = agent), do: !AgentConfigs.protected?(agent)
  defp deletable_agent?(_agent), do: false

  defp render_tab?(action, active_tab, tab), do: action == :new or active_tab == tab

  defp tab_panel_class(active_tab, tab), do: if(active_tab != tab, do: "hidden")

  defp workspace_config(agent, attrs, submitted_path) do
    agent
    |> agent_config_map()
    |> Map.put("workspace_path", normalize_workspace_path(submitted_path, agent, attrs))
  end

  defp normalize_workspace_path(path, agent, attrs) when path in [nil, ""] do
    default_workspace_path(agent, attrs)
  end

  defp normalize_workspace_path(path, _agent, _attrs), do: String.trim(path)

  defp workspace_path(%AgentConfig{} = agent) do
    case agent_config_map(agent)["workspace_path"] do
      path when is_binary(path) and path != "" -> path
      _ -> default_workspace_path(agent, %{})
    end
  end

  defp default_workspace_path(%AgentConfig{name: name}, _attrs) when name not in [nil, ""] do
    "~/.synapsis/agents/#{name}"
  end

  defp default_workspace_path(_agent, %{"name" => name}) when name not in [nil, ""] do
    "~/.synapsis/agents/#{name}"
  end

  defp default_workspace_path(_agent, _attrs), do: "~/.synapsis/agents/new-agent"

  defp agent_config_map(%AgentConfig{config: config}) when is_map(config) do
    Map.new(config, fn {key, value} -> {to_string(key), value} end)
  end

  defp agent_config_map(_agent), do: %{}

  defp delete_confirmation(%AgentConfig{name: name}) when name not in [nil, ""] do
    "delete agent #{name}"
  end

  defp delete_confirmation(_agent), do: "delete agent"

  defp load_providers(catalog) do
    catalog
    |> Enum.group_by(& &1.provider)
    |> Enum.map(fn {name, models} ->
      %{name: name, models: Enum.map(models, &%{id: &1.model, name: &1.name})}
    end)
    |> Enum.sort_by(& &1.name)
  end

  defp voice_providers do
    providers = Enum.sort_by(Synapsis.Provider.Registry.list(), &elem(&1, 0))

    backplane =
      for {name, config} <- providers,
          config[:type] in ["openai", "openai_responses", "openai_compat"],
          not OpenAILive.official_endpoint?(config[:base_url]),
          match?({:ok, _}, RealtimeCatalog.connection(config)),
          do: name

    live =
      for {name, config} <- providers, match?({:ok, _}, OpenAILive.connection(config)), do: name

    %{"backplane_realtime" => backplane, "openai_live" => live}
  end

  defp voice_provider_options(available, agent) do
    selected = agent.provider
    providers = Map.get(available, agent.voice_api, [])

    names =
      if agent.voice_api == "openai_live" or selected in [nil, ""] or selected in providers,
        do: providers,
        else: [selected | providers]

    [{"", "Select a connection"} | Enum.map(names, &{&1, &1})]
  end

  defp voice_delegate_options(agents, selected) do
    options =
      agents
      |> Enum.filter(&(&1.enabled && &1.kind == :standard))
      |> Enum.map(&{&1.name, agent_label(&1)})

    options =
      if selected not in [nil, ""] and not List.keymember?(options, selected, 0),
        do: [{selected, selected <> " (unavailable)"} | options],
        else: options

    [{"", "Choose when delegating"} | options]
  end

  defp realtime_catalog_message(:not_loaded, _),
    do: "Discover Realtime models or enter a qualified provider/model."

  defp realtime_catalog_message(:loading, _), do: "Loading Realtime models…"

  defp realtime_catalog_message(:loaded, []),
    do:
      "No configured Realtime models. A passthrough service may accept an explicit provider/model."

  defp realtime_catalog_message(:loaded, models),
    do: "#{length(models)} Realtime models available."

  defp realtime_catalog_message({:error, :forbidden}, _),
    do: "Realtime catalog access was denied."

  defp realtime_catalog_message({:error, :unauthorized}, _),
    do: "The connection needs authentication."

  defp realtime_catalog_message({:error, :realtime_not_configured}, _),
    do: "Realtime is unavailable on this connection."

  defp realtime_catalog_message({:error, :named_endpoint_unsupported}, _),
    do: "Realtime requires a root Backplane connection."

  defp realtime_catalog_message({:error, {:http_status, status}}, _),
    do: "Backplane returned HTTP #{status}. You can enter a known Realtime model ID to save."

  defp realtime_catalog_message({:error, _}, _),
    do: "Unable to load the Realtime catalog. Check the connection."

  defp provider_model_cascader_options(providers) do
    providers
    |> Enum.map(fn provider ->
      provider_id = provider_name(provider)

      %{
        value: provider_id,
        label: provider_label(provider),
        children:
          providers
          |> models_for_provider(provider_id)
          |> Enum.map(&%{value: model_id(&1), label: model_label(&1)})
      }
    end)
  end

  defp provider_model_state_value(%AgentConfig{} = agent) do
    Formata.JSON.encode!(%{
      provider: agent.provider || "",
      model: agent.model || ""
    })
  end

  defp primary_context_choices(catalog, agent, selected) do
    model = Enum.find(catalog, &(&1.provider == agent.provider and &1.model == agent.model))
    ModelSettings.context_choices(catalog, model && model.id, selected)
  end

  defp backup_model_ids(%{"backups" => backups}) when is_map(backups) do
    Map.new(backups, fn {key, row} -> {key, row["model_id"]} end)
  end

  defp backup_model_ids(_), do: %{}

  defp models_for_provider(_providers, nil), do: []
  defp models_for_provider(_providers, ""), do: []

  defp models_for_provider(providers, provider_name) do
    case Enum.find(providers, &(&1.name == provider_name)) do
      nil -> []
      provider -> provider.models
    end
  end

  defp model_supported?(nil, _models), do: true
  defp model_supported?("", _models), do: true
  defp model_supported?(model, models), do: Enum.any?(models, &(model_id(&1) == model))

  defp provider_name(%{name: name}), do: name
  defp provider_name(%{"name" => name}), do: name

  defp provider_label(provider), do: provider_name(provider)

  defp model_id(model) when is_binary(model), do: model
  defp model_id(%{id: id}), do: id
  defp model_id(%{"id" => id}), do: id
  defp model_id(model), do: to_string(model)

  defp model_label(%{name: name, id: id}) when name != id, do: "#{name} (#{id})"
  defp model_label(%{"name" => name, "id" => id}) when name != id, do: "#{name} (#{id})"
  defp model_label(%{name: name}), do: name
  defp model_label(%{"name" => name}), do: name
  defp model_label(model) when is_binary(model), do: model
  defp model_label(%{id: id}), do: id
  defp model_label(%{"id" => id}), do: id
  defp model_label(model), do: to_string(model)

  defp selected_toolsets(%AgentConfig{} = agent, toolsets) do
    ids = selected_toolset_ids(agent)
    by_id = Map.new(toolsets, &{&1.id, &1})

    Enum.flat_map(ids, fn id ->
      case Map.get(by_id, id) do
        nil -> []
        toolset -> [toolset]
      end
    end)
  end

  defp selected_toolset_ids(agent), do: agent |> raw_toolset_ids() |> normalize_toolset_ids()

  defp raw_toolset_ids(%AgentConfig{toolset_ids: ids}) when is_list(ids) and ids != [], do: ids

  defp raw_toolset_ids(%AgentConfig{toolset_id: id}) when not is_nil(id) and id != "",
    do: [id]

  defp raw_toolset_ids(_agent), do: []

  # Checkboxes express membership once per name. Retain the saved ordering and
  # occurrences for names still selected, and append genuinely new choices.
  defp reconcile_selection(previous, submitted) do
    submitted = normalize_toolset_ids(submitted)
    Enum.filter(previous, &(&1 in submitted)) ++ Enum.reject(submitted, &(&1 in previous))
  end

  # Linked Toolsets replace direct tools. Their saved contracts determine the
  # effective selection even when the Agent record itself is still version 0.
  # This is display provenance only; runtime admission still checks raw records.
  defp native_tool_selection?(%AgentConfig{} = agent, toolsets) do
    case selected_toolset_ids(agent) do
      [] ->
        agent.tool_contract_version == 1

      ids ->
        selected = selected_toolsets(agent, toolsets)
        length(selected) == length(ids) and Enum.all?(selected, &(&1.tool_contract_version == 1))
    end
  end

  defp native_tool_selection?(_agent, _toolsets), do: false

  attr :mode, :string, required: true

  defp permission_mode_control(assigns) do
    ~H"""
    <div class="space-y-2">
      <p class="text-sm font-medium">Permission mode</p>
      <input
        type="hidden"
        id="agent-permission-mode-value"
        name="agent[permission_mode]"
        value={@mode}
      />
      <.dm_segment_control id="agent-permission-mode" label="Permission mode" color="primary">
        <:item
          :for={{mode, label} <- permission_mode_options()}
          value={mode}
          active={@mode == mode}
          rest={
            %{"id" => "agent-permission-mode-#{mode}", "phx-click" => select_permission_mode(mode)}
          }
        >
          {label}
        </:item>
      </.dm_segment_control>
    </div>
    """
  end

  defp select_permission_mode(mode) do
    buttons = "#agent-permission-mode .segment-item"
    selected = "#agent-permission-mode-#{mode}"
    field = "#agent-permission-mode-value"

    JS.remove_class("segment-item-active", to: buttons)
    |> JS.set_attribute({"aria-pressed", "false"}, to: buttons)
    |> JS.add_class("segment-item-active", to: selected)
    |> JS.set_attribute({"aria-pressed", "true"}, to: selected)
    |> JS.set_attribute({"value", mode}, to: field)
    |> JS.dispatch("input", to: field)
  end

  defp permission_mode_options do
    [
      {"yolo", "Yolo"},
      {"ask", "Ask for bash"},
      {"restrict", "Restrict"}
    ]
  end

  defp permission_mode(%AgentConfig{permission_mode: mode}), do: permission_mode(mode)
  defp permission_mode(mode) when mode in ["yolo", "ask", "restrict"], do: mode
  defp permission_mode(mode) when mode in [nil, ""], do: "yolo"
  defp permission_mode(_mode), do: "ask"

  defp agent_label(agent), do: AgentConfig.display_name(agent)

  defp form_assistant_name(%AgentConfig{assistant_name: name}) when not is_nil(name), do: name
  defp form_assistant_name(%AgentConfig{id: nil}), do: nil
  defp form_assistant_name(agent), do: AgentConfig.display_name(agent)

  defp model_summary(%AgentConfig{kind: kind, voice_model: model})
       when kind in [:voice, :host_voice],
       do: model || "-"

  defp model_summary(%AgentConfig{provider: provider, model: model} = agent) do
    base =
      cond do
        provider not in [nil, ""] and model not in [nil, ""] -> "#{provider}/#{model}"
        model not in [nil, ""] -> model
        true -> "-"
      end

    backups =
      ModelOptions.backups(
        (agent.config || %{})["model_options"],
        agent.fallback_models,
        provider
      )

    case length(backups) do
      0 -> base
      count -> "#{base} (+#{count} backup)"
    end
  end

  defp voice_field_id(field), do: Keyword.fetch!(@voice_fields, field)

  defp validate_voice_fields(socket, %AgentConfig{kind: kind} = agent)
       when kind in [:voice, :host_voice] do
    attrs = Map.take(agent, [:kind, :audio_mode | Keyword.keys(@voice_fields)])

    changeset =
      %AgentConfig{}
      |> AgentConfig.changeset(attrs)
      |> validate_live_connection(&Synapsis.Provider.Registry.get/1)

    assign_voice_field_validation(socket, changeset, :validate)
  end

  defp validate_voice_fields(socket, _agent), do: assign(socket, voice_field_validation: %{})

  defp show_voice_save_errors(socket, changeset) do
    if Ecto.Changeset.get_field(changeset, :kind) in [:voice, :host_voice] do
      socket = assign_voice_field_validation(socket, changeset, :save)

      cond do
        socket.assigns.live_action == :config ->
          socket

        Keyword.has_key?(changeset.errors, :name) ->
          assign(socket, active_config_tab: "overview")

        Enum.any?([:voice_api, :provider, :voice_model], &Keyword.has_key?(changeset.errors, &1)) ->
          assign(socket, active_config_tab: "model")

        Enum.any?(
          Keyword.keys(@audio_fields),
          &Keyword.has_key?(changeset.errors, &1)
        ) ->
          assign(socket, active_config_tab: "audio")

        true ->
          socket
      end
    else
      socket
    end
  end

  defp assign_voice_field_validation(socket, changeset, mode) do
    errors = Keyword.take(changeset.errors, Keyword.keys(@voice_fields))
    %{errors: messages} = ReactForm.validation_reply(%{changeset | errors: errors})
    previous = socket.assigns.voice_field_validation

    validation =
      for {field, id} <- @voice_fields,
          field != :name or socket.assigns.live_action == :new,
          mode == :save or Map.has_key?(previous, id) or
            Ecto.Changeset.get_field(changeset, field) not in [nil, ""],
          into: %{} do
        error =
          case {field, errors[field]} do
            {:provider, {_, [validation: :required]}} ->
              voice_provider_prompt(changeset)

            {:voice_model, {_, [validation: :required]}} ->
              if Ecto.Changeset.get_field(changeset, :voice_api) == "openai_live",
                do: "Enter an OpenAI Live model.",
                else: "Enter a Realtime model."

            _ ->
              List.first(Map.get(messages, field, []))
          end

        {id, error}
      end

    assign(socket, voice_field_validation: validation)
  end

  defp voice_provider_prompt(changeset) do
    if Ecto.Changeset.get_field(changeset, :voice_api) == "openai_live",
      do: @live_provider_prompt,
      else: "Select a Backplane connection."
  end

  defp save_error(%Ecto.Changeset{errors: errors} = changeset) do
    voice? = Ecto.Changeset.get_field(changeset, :kind) in [:voice, :host_voice]

    cond do
      errors[:assistant_name] ->
        "Name #{elem(errors[:assistant_name], 0)}."

      voice? and errors[:kind] ->
        "Agent type #{elem(errors[:kind], 0)}."

      voice? and errors[:name] ->
        "Name #{elem(errors[:name], 0)}."

      voice? and errors[:provider] ->
        voice_provider_prompt(changeset)

      voice? and errors[:voice_model] ->
        if Ecto.Changeset.get_field(changeset, :voice_api) == "openai_live",
          do: "Check the Live model ID for the selected connection.",
          else: "Enter a Realtime model in provider/model format, such as openai/gpt-realtime."

      voice? and errors[:voice] ->
        "Choose a voice supported by the selected voice API in Voice setup."

      true ->
        "Failed to save agent"
    end
  end

  defp save_error(:invalid_portrait),
    do: "Choose a valid portrait or discard the portrait change."

  defp save_error(:portrait_upload_in_progress), do: "Wait for the portrait to finish uploading."
  defp save_error(:kind_changed), do: "Agent type changed. Reload this page before saving."
  defp save_error(:unsupported_action), do: "Unsupported agent action"
  defp save_error(_reason), do: "Failed to save agent"
end
