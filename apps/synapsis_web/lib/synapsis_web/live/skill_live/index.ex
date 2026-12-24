defmodule SynapsisWeb.SkillLive.Index do
  use SynapsisWeb, :live_view
  import SynapsisWeb.SkillComponents

  alias Synapsis.{Providers, SkillCatalog, SkillPreview, Skills}
  alias Synapsis.Backplane.{Connection, ProviderSource}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Providers.subscribe()

    {:ok,
     socket
     |> assign(
       page_title: "Skills",
       selected_skill_ids: MapSet.new(),
       source_feedback: nil,
       syncing_source: nil
     )
     |> load_catalog()}
  end

  @impl true
  def handle_event("select_skills", %{"ids" => ids}, socket) when is_list(ids) do
    selected = MapSet.intersection(current_skill_ids(socket), MapSet.new(ids))
    {:noreply, assign(socket, :selected_skill_ids, selected)}
  end

  def handle_event("set_skill_enabled", %{"id" => id, "enabled" => enabled}, socket)
      when enabled in ["true", "false"] do
    case Skills.set_enabled(id, enabled == "true") do
      {:ok, _skill} -> {:noreply, load_catalog(socket)}
      {:error, _reason} -> {:noreply, put_flash(socket, :error, "Failed to update skill status")}
    end
  end

  def handle_event("bulk_skill_status", %{"enabled" => enabled}, socket)
      when enabled in ["true", "false"] do
    case socket |> selected_skill_ids() |> MapSet.to_list() do
      [] ->
        {:noreply, socket}

      ids ->
        case Skills.set_many_enabled(ids, enabled == "true") do
          :ok ->
            action = if enabled == "true", do: "Enabled", else: "Disabled"

            {:noreply,
             socket
             |> load_catalog()
             |> put_flash(:info, "#{action} #{length(ids)} skills")}

          {:error, _reason} ->
            {:noreply,
             socket
             |> load_catalog()
             |> put_flash(:error, "Failed to update selected skills")}
        end
    end
  end

  def handle_event("retry_catalog", _params, socket), do: {:noreply, load_catalog(socket)}

  def handle_event("select_source", %{"provider_id" => id}, socket) do
    case Synapsis.Backplane.select_provider(id, "skills") do
      {:ok, _source} ->
        {:noreply,
         socket
         |> load_catalog()
         |> source_feedback(:info, "Remote skill source added. Refresh to discover skills.")}

      {:error, _} ->
        {:noreply,
         source_feedback(
           socket,
           :error,
           provider_issue(id) || "Provider connection is unavailable"
         )}
    end
  end

  def handle_event("refresh_source", %{"id" => id}, %{assigns: %{syncing_source: nil}} = socket) do
    with {:ok, source} <- Connection.get(id),
         true <- Connection.surface_enabled?(source, "skills") do
      {:noreply,
       socket
       |> assign(syncing_source: id, source_feedback: nil)
       |> start_async(:skill_source, fn -> Synapsis.Backplane.refresh(id) end)}
    else
      false -> {:noreply, source_feedback(socket, :error, skills_not_enabled_message())}
      _ -> {:noreply, source_feedback(socket, :error, "Remote skill source is unavailable")}
    end
  end

  def handle_event("refresh_source", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:skill_source, result, socket) do
    source_id = socket.assigns.syncing_source

    socket =
      socket
      |> assign(syncing_source: nil)
      |> load_catalog()

    case result do
      {:ok, {:ok, %{status: "ready"}}} ->
        {:noreply, source_feedback(socket, :info, "Remote skills refreshed")}

      {:ok, {:ok, source}} ->
        if Connection.surface_enabled?(source, "skills") and
             source.unavailable != [] and "skills" not in source.unavailable do
          {:noreply,
           source_feedback(
             socket,
             :info,
             "Remote skills refreshed. Check source status for #{Enum.join(source.unavailable, ", ")}."
           )}
        else
          reason = skill_auth_issue(source) || source.last_error || "Check source status."
          {:noreply, source_feedback(socket, :error, "Remote skill discovery failed. #{reason}")}
        end

      {:ok, {:error, :provider_unavailable}} ->
        reason =
          case Connection.get(source_id) do
            {:ok, source} -> provider_issue(source.provider_id)
            _ -> nil
          end || "Provider connection is unavailable"

        {:noreply, source_feedback(socket, :error, "Remote skill discovery failed. #{reason}")}

      _ ->
        {:noreply,
         source_feedback(socket, :error, "Remote skill discovery failed. Check source status.")}
    end
  end

  @impl true
  def handle_info({:provider_catalog_changed}, socket) do
    {:noreply, load_catalog(socket)}
  end

  defp load_catalog(socket) do
    assign_async(socket, :catalog, fn ->
      sources = Connection.list()
      source_names = Map.new(sources, &{&1.id, source_display_name(&1)})
      providers = Enum.map(ProviderSource.available(), &Map.take(&1, [:id, :name]))

      catalog = %{
        skills: Enum.map(Skills.list(), &skill_row(&1, source_names)),
        sources: sources,
        source_names: source_names,
        providers: providers,
        provider_issues: Map.new(sources, &{&1.id, provider_issue(&1.provider_id)})
      }

      {:ok, %{catalog: catalog}}
    end)
  end

  defp skill_row(skill, source_names) do
    source_id = (skill.config_overrides || %{})["backplane_source_id"]

    manual_only? =
      SkillCatalog.model_invocation_disabled?(skill) or
        (SkillPreview.file_backed_invocation_flag?(skill) and
           SkillPreview.local_model_invocation_disabled?(skill))

    skill
    |> Map.take([:id, :name, :description, :scope, :enabled, :is_builtin])
    |> Map.merge(%{
      manual_only?: manual_only?,
      source_name:
        if(source_id, do: Map.get(source_names, source_id, "Unavailable source"), else: "Local")
    })
  end

  defp source_display_name(%{provider_id: nil, name: name}), do: name

  defp source_display_name(%{provider_id: id}) do
    case Providers.get(id) do
      {:ok, provider} -> provider.name
      {:error, _} -> "Unavailable provider"
    end
  end

  defp current_skill_ids(%{assigns: %{catalog: %{result: %{skills: skills}}}}),
    do: MapSet.new(skills, & &1.id)

  defp current_skill_ids(_socket), do: MapSet.new()

  defp selected_skill_ids(socket),
    do: MapSet.intersection(socket.assigns.selected_skill_ids, current_skill_ids(socket))

  defp source_feedback(socket, kind, message),
    do: assign(socket, source_feedback: {kind, message})

  defp skill_auth_issue(source) do
    case get_in(source.metadata, ["surface_errors", "skills"]) do
      "{:skill_protocol, :unauthorized}" ->
        "Backplane requires a valid credential to list skills (HTTP 401)."

      "{:skill_protocol, :forbidden}" ->
        "Backplane denied access to skills (HTTP 403). Check the credential’s skill::read scope."

      _ ->
        nil
    end
  end

  defp provider_issue(nil), do: nil

  defp provider_issue(id) do
    case Providers.get(id) do
      {:ok, provider} ->
        cond do
          !provider.enabled ->
            "Provider #{provider.name} is disabled. Enable it in Providers."

          !Providers.credential_available?(provider) ->
            "Provider #{provider.name} credential is unavailable. Update it in Providers."

          is_nil(provider.base_url) || String.trim(provider.base_url) == "" ->
            "Provider #{provider.name} has no endpoint. Set its base URL in Providers."

          true ->
            nil
        end

      {:error, :not_found} ->
        "Provider #{id} no longer exists. Choose a provider and click Add remote source."
    end
  end

  defp skills_not_enabled_message do
    "Skills not enabled. Choose this provider and click Add remote source to enable skill discovery."
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(
        assigns,
        :bulk_enabled?,
        assigns.catalog.ok? and
          Enum.any?(
            assigns.catalog.result.skills,
            &MapSet.member?(assigns.selected_skill_ids, &1.id)
          )
      )

    ~H"""
    <.settings_layout current_path="/settings/skills">
      <.breadcrumb class="mb-4">
        <:crumb to={~p"/settings"}>Settings</:crumb>
        <:crumb>Skills</:crumb>
      </.breadcrumb>

      <div class="flex flex-wrap justify-between items-center gap-3 mb-6">
        <h1 class="text-2xl font-bold">Skills</h1>
        <div id="skill-actions" class="flex items-center gap-2">
          <.dm_tooltip :let={attrs} id="skills-enable-selected" content="Enable selected skills">
            <.dm_btn
              {attrs}
              type="button"
              shape="circle"
              variant="outline"
              aria-label="Enable selected skills"
              phx-click="bulk_skill_status"
              phx-value-enabled="true"
              disabled={!@bulk_enabled?}
            >
              <.dm_icon name="ui:enable" class="size-4" />
            </.dm_btn>
          </.dm_tooltip>
          <.dm_tooltip :let={attrs} id="skills-disable-selected" content="Disable selected skills">
            <.dm_btn
              {attrs}
              type="button"
              shape="circle"
              variant="outline"
              aria-label="Disable selected skills"
              phx-click="bulk_skill_status"
              phx-value-enabled="false"
              disabled={!@bulk_enabled?}
            >
              <.dm_icon name="ui:disable" class="size-4" />
            </.dm_btn>
          </.dm_tooltip>
          <.dm_tooltip :let={attrs} id="skills-remote-sources" content="Remote skill sources">
            <.dm_btn
              {attrs}
              type="button"
              shape="circle"
              variant="outline"
              aria-label="Remote skill sources"
              command="show-modal"
              commandfor="skill-sources-modal"
              disabled={!@catalog.ok?}
            >
              <.dm_icon name="ui:cloud" class="size-4" />
            </.dm_btn>
          </.dm_tooltip>
        </div>
      </div>

      <p :if={@catalog.loading && !@catalog.ok?} role="status">Loading skills…</p>
      <div :if={@catalog.failed} role="alert" class="flex items-center gap-3">
        Could not load skills.
        <.dm_btn type="button" size="sm" phx-click="retry_catalog">Retry</.dm_btn>
      </div>
      <.skills_table
        :if={@catalog.ok?}
        skills={@catalog.result.skills}
      >
        <:name :let={skill}>
          <.dm_link navigate={~p"/settings/skills/#{skill.id}"} class="font-medium">
            {skill.name}
          </.dm_link>
        </:name>
      </.skills_table>

      <.dm_modal :if={@catalog.ok?} id="skill-sources-modal" size="lg">
        <:title>Remote skill sources</:title>
        <:body>
          <.dm_form for={%{}} id="skill-source-form" phx-submit="select_source" class="space-y-3">
            <div class="form-group">
              <label for="skill-source-provider" class="form-label">Backplane provider</label>
              <select
                id="skill-source-provider"
                name="provider_id"
                class="select select-bordered w-full"
                required
              >
                <option value="">Select provider</option>
                <option :for={provider <- @catalog.result.providers} value={provider.id}>
                  {provider.name}
                </option>
              </select>
            </div>
            <.dm_btn type="submit" variant="primary" size="sm">Add remote source</.dm_btn>
          </.dm_form>
          <p :if={match?({:info, _}, @source_feedback)} role="status" class="mt-3 text-sm">
            {elem(@source_feedback, 1)}
          </p>
          <p :if={match?({:error, _}, @source_feedback)} role="alert" class="mt-3 text-sm text-error">
            {elem(@source_feedback, 1)}
          </p>
          <div
            :for={source <- @catalog.result.sources}
            :if={
              Connection.surface_enabled?(source, "skills") ||
                Enum.any?(@catalog.result.providers, &(&1.id == source.provider_id))
            }
            class="flex flex-wrap items-center gap-3 mt-3 min-w-0"
            data-source-id={source.id}
          >
            <% provider_issue = @catalog.result.provider_issues[source.id] %>
            <% auth_issue = skill_auth_issue(source) %>
            <% skills_enabled = Connection.surface_enabled?(source, "skills") %>
            <span class="break-all">{@catalog.result.source_names[source.id]}</span><.dm_badge size="sm">
              {source.status}
            </.dm_badge>
            <span :if={!source.enabled} class="text-error text-sm">Disabled</span>
            <span :if={provider_issue} class="min-w-0 break-words text-error text-sm">{provider_issue}</span>
            <.dm_link :if={provider_issue} navigate={~p"/settings/providers"}>Manage providers</.dm_link>
            <span :if={!skills_enabled && !provider_issue} class="min-w-0 break-words text-sm">{skills_not_enabled_message()}</span>
            <span :if={source.last_error} role="alert" class="min-w-0 break-words text-error text-sm">{auth_issue ||
              source.last_error}</span>
            <.dm_link
              :if={auth_issue && !provider_issue && source.provider_id}
              navigate={~p"/settings/providers/#{source.provider_id}"}
            >
              Configure provider credential
            </.dm_link>
            <.dm_btn
              size="sm"
              phx-click="refresh_source"
              phx-value-id={source.id}
              disabled={!is_nil(@syncing_source) || !source.enabled || !skills_enabled}
            >
              {if @syncing_source == source.id, do: "Refreshing…", else: "Refresh skills"}
            </.dm_btn>
          </div>
        </:body>
      </.dm_modal>
    </.settings_layout>
    """
  end
end
