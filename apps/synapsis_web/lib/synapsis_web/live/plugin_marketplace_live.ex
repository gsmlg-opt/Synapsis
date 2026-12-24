defmodule SynapsisWeb.PluginMarketplaceLive do
  use SynapsisWeb, :live_view
  alias Synapsis.{Credentials, PluginInventory, PluginMarketplace}

  @impl true
  def mount(_params, _session, socket) do
    {:ok, credentials} = Credentials.list()
    marketplaces = PluginMarketplace.marketplaces()

    socket =
      socket
      |> assign(
        marketplaces: marketplaces,
        credentials: credentials,
        marketplace_form: nil,
        catalog: [],
        busy: nil,
        error: nil,
        editing_installation: nil,
        binding_error: nil,
        selected_plugin_ids: MapSet.new()
      )
      |> reload_plugins()
      |> assign_route()

    {:ok,
     if(
       connected?(socket) and socket.assigns.active_tab == "plugins" and
         any_enabled?(marketplaces),
       do: refresh(socket),
       else: socket
     )}
  end

  @impl true
  def handle_params(_params, _uri, socket), do: {:noreply, assign_route(socket)}

  @impl true
  def handle_event("close_marketplace_form", _, socket),
    do: {:noreply, assign(socket, marketplace_form: nil)}

  def handle_event("new_marketplace", _, socket),
    do: {:noreply, assign(socket, marketplace_form: blank_marketplace_form(), error: nil)}

  def handle_event("edit_marketplace", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.marketplaces, &(&1["id"] == id)) do
      nil ->
        {:noreply, assign(socket, error: "Refresh the marketplace and try again.")}

      marketplace ->
        {:noreply, assign(socket, marketplace_form: marketplace_form(marketplace), error: nil)}
    end
  end

  def handle_event("select_plugins", %{"ids" => ids}, socket) when is_list(ids) do
    current_ids = MapSet.new(socket.assigns.plugin_rows, & &1.id)

    {:noreply,
     assign(socket, :selected_plugin_ids, MapSet.intersection(current_ids, MapSet.new(ids)))}
  end

  def handle_event(_, _, %{assigns: %{busy: busy}} = socket) when not is_nil(busy),
    do: {:noreply, socket}

  def handle_event("save_marketplace", %{"marketplace" => attrs}, socket) do
    result =
      case attrs["id"] do
        id when is_binary(id) and id != "" -> PluginMarketplace.update(id, attrs)
        _ -> PluginMarketplace.create(attrs)
      end

    case result do
      {:ok, _record} ->
        {:noreply,
         socket
         |> assign(marketplace_form: nil, error: nil)
         |> refresh_marketplaces()}

      {:error, reason} ->
        {:noreply,
         assign(socket,
           marketplace_form: to_form(attrs, as: :marketplace),
           error: message(reason)
         )}
    end
  end

  def handle_event("toggle_marketplace", %{"id" => id, "enabled" => enabled}, socket) do
    case PluginMarketplace.set_marketplace_enabled(id, enabled in [true, "true"]) do
      {:ok, _} -> {:noreply, refresh_marketplaces(socket)}
      {:error, reason} -> {:noreply, assign(socket, error: message(reason))}
    end
  end

  def handle_event("delete_marketplace", %{"id" => id}, socket) do
    case PluginMarketplace.delete(id) do
      :ok -> {:noreply, refresh_marketplaces(socket)}
      {:error, reason} -> {:noreply, assign(socket, error: message(reason))}
    end
  end

  def handle_event("refresh", _, socket), do: {:noreply, refresh(socket)}

  def handle_event("edit_mcp_credentials", %{"id" => id}, socket) do
    installed = PluginMarketplace.installed()
    {:ok, credentials} = Credentials.list()

    {:noreply,
     socket
     |> reload_plugins(installed)
     |> assign(
       editing_installation: Enum.find(installed, &(&1["id"] == id)),
       credentials: credentials,
       binding_error: nil
     )}
  end

  def handle_event("close_mcp_credentials", _, socket),
    do: {:noreply, assign(socket, editing_installation: nil, binding_error: nil)}

  def handle_event(
        "bind_mcp_credential",
        %{
          "component_id" => component_id,
          "expected_url" => url,
          "credential_id" => credential_id
        },
        %{assigns: %{editing_installation: %{"id" => installation_id}}} = socket
      ) do
    case PluginMarketplace.bind_mcp_credential(installation_id, component_id, url, credential_id) do
      {:ok, _} ->
        {:noreply,
         socket
         |> reload_plugins()
         |> assign(editing_installation: nil)
         |> put_flash(:info, "MCP credential saved.")}

      {:error, reason} ->
        {:noreply, assign(socket, binding_error: message(reason))}
    end
  end

  def handle_event("bulk_plugin_status", %{"action" => action}, socket)
      when action in ["enable", "disable"] do
    socket = reload_plugins(socket)
    target_enabled = action == "enable"
    rows = Enum.reject(selected_plugins(socket.assigns), &(&1.enabled == target_enabled))

    case rows do
      [] ->
        {:noreply, socket}

      rows ->
        {:noreply,
         socket
         |> assign(busy: :bulk_plugins, error: nil)
         |> start_async(:bulk_plugins, fn -> change_plugins(rows, action) end)}
    end
  end

  def handle_event(action, %{"id" => id}, socket)
      when action in ["enable", "disable", "update"] do
    case Enum.find(socket.assigns.plugin_rows, &(&1.id == id)) do
      nil ->
        {:noreply, assign(socket, error: "Refresh the marketplace and try again.")}

      row ->
        {:noreply,
         socket
         |> assign(busy: :plugin, error: nil)
         |> start_async(:plugin, fn -> change_plugin(row, action) end)}
    end
  end

  defp change_plugins(rows, action) do
    Enum.flat_map(rows, fn row ->
      case change_plugin(row, action) do
        {:ok, _} -> []
        {:error, reason} -> ["#{row.name}: #{message(reason)}"]
      end
    end)
  end

  defp change_plugin(%{installation: %{"id" => id}}, "disable"),
    do: PluginMarketplace.set_enabled(id, false)

  defp change_plugin(
         %{
           installation: %{"id" => id, "release_id" => release_id, "artifact_digest" => digest},
           release: %{"release_id" => release_id, "artifact_digest" => digest}
         },
         "enable"
       ),
       do: PluginMarketplace.set_enabled(id, true)

  defp change_plugin(%{release: release, url: url}, action)
       when is_map(release) and action in ["enable", "update"] do
    PluginMarketplace.install(
      url,
      release["plugin_id"],
      release["release_id"],
      release["artifact_digest"]
    )
  end

  defp change_plugin(%{installation: %{"id" => id}}, "enable"),
    do: PluginMarketplace.set_enabled(id, true)

  defp change_plugin(_, _), do: {:error, :not_found}

  defp selected_plugins(assigns) do
    Enum.filter(assigns.plugin_rows, &MapSet.member?(assigns.selected_plugin_ids, &1.id))
  end

  defp reload_plugins(socket, installed \\ PluginMarketplace.installed()) do
    rows = plugin_rows(socket.assigns.catalog, installed)
    socket = assign(socket, :plugin_rows, rows)
    if rows == [], do: assign(socket, :selected_plugin_ids, MapSet.new()), else: socket
  end

  defp plugin_rows(catalog, installed) do
    releases =
      Map.new(catalog, fn release ->
        {PluginInventory.component_id([release["url"], release["plugin_id"]]), release}
      end)

    installed = Map.new(installed, &{&1["id"], &1})

    (Map.keys(releases) ++ Map.keys(installed))
    |> Enum.uniq()
    |> Enum.map(fn id ->
      release = releases[id]
      installation = installed[id]
      name = (release || installation)["name"]
      enabled = installation != nil and PluginInventory.enabled?(installation)

      %{
        id: id,
        name: name,
        url: if(release, do: release["url"], else: installation["url"]),
        release: release,
        installation: installation,
        enabled: enabled,
        update: enabled and release != nil and installation["release_id"] != release["release_id"]
      }
    end)
    |> Enum.sort_by(&{String.downcase(&1.name), &1.id})
  end

  defp http_components(nil), do: []

  defp http_components(installation),
    do: Enum.filter(installation["mcp"], &(&1["transport"] == "streamable_http"))

  defp refresh(socket) do
    socket
    |> assign(busy: :catalog, error: nil)
    |> start_async(:catalog, &PluginMarketplace.catalog/0)
  end

  @impl true
  def handle_async(:catalog, {:ok, {:ok, catalog}}, socket),
    do: {:noreply, socket |> assign(catalog: catalog, busy: nil, error: nil) |> reload_plugins()}

  def handle_async(:catalog, {:ok, {:ok, catalog, errors}}, socket) do
    {:noreply,
     socket
     |> assign(catalog: catalog, busy: nil, error: Enum.map_join(errors, " ", &message/1))
     |> reload_plugins()}
  end

  def handle_async(:plugin, {:ok, {:ok, _}}, socket),
    do: {:noreply, socket |> reload_plugins() |> assign(busy: nil)}

  def handle_async(:bulk_plugins, {:ok, errors}, socket) do
    error = if errors != [], do: Enum.join(errors, " ")
    {:noreply, socket |> reload_plugins() |> assign(busy: nil, error: error)}
  end

  def handle_async(event, {:ok, {:error, reason}}, socket),
    do: failed(socket, event, message(reason))

  def handle_async(event, {:exit, _}, socket),
    do: failed(socket, event, "Marketplace operation failed.")

  defp failed(socket, event, error) do
    socket = if event == :catalog, do: assign(socket, :catalog, []), else: socket
    {:noreply, socket |> reload_plugins() |> assign(error: error, busy: nil)}
  end

  defp message({:http_status, status}) when status in [401, 403],
    do: "Marketplace access denied. Check the credential and its plugin::read scope."

  defp message({:http_status, status}), do: "The marketplace returned HTTP #{status}."

  defp message(:invalid_marketplace_url),
    do:
      "Enter an HTTP(S) Backplane marketplace or an HTTPS Git repository on GitHub, GitLab, or Gitea."

  defp message(:credential_unavailable), do: "The selected credential is unavailable."
  defp message(:duplicate_marketplace), do: "A marketplace with that URL already exists."
  defp message(:invalid_git_ref), do: "Enter a branch, tag, or commit name, or HEAD."
  defp message(:invalid_git_username), do: "Enter the Git username for this credential."
  defp message(:invalid_marketplace_name), do: "Enter a marketplace name."

  defp message(:marketplace_index_missing),
    do: "The repository has no .synapsis-plugin/marketplace.json."

  defp message(:git_not_found), do: "Git is not available on this machine."

  defp message(:unsupported_marketplace_source),
    do: "Only plugins stored in the marketplace repository can be installed."

  defp message(:snapshot_too_large), do: "The marketplace repository is too large."
  defp message(:builtin_marketplace), do: "The built-in marketplace cannot be deleted."

  defp message(:plugin_name_mismatch),
    do: "A plugin manifest name does not match the marketplace index."

  defp message(:missing_plugin_path),
    do: "A marketplace entry does not point at a plugin in the repository."

  defp message(:invalid_marketplace), do: "The marketplace index is invalid."
  defp message(:invalid_plugin), do: "A plugin in the marketplace could not be read."

  defp message(reason) when reason in [:digest_mismatch, :installed_content_changed],
    do: "Plugin integrity verification failed."

  defp message(:component_changed),
    do: "The endpoint changed. Reopen the dialog to review its URL."

  defp message(:marketplace_disabled), do: "The marketplace is disabled."
  defp message(:marketplace_timeout), do: "The marketplace request timed out."

  defp message(:plugin_download_timeout),
    do: "The marketplace did not respond to the download request in time."

  defp message(:plugin_download_too_slow),
    do: "The plugin download averaged less than 1 KiB/s for a minute. Try again."

  defp message(:invalid_download_range),
    do: "The marketplace returned an invalid or inconsistent byte range for this plugin."

  defp message(:plugin_download_interrupted),
    do: "The plugin download was interrupted. Try again."

  defp message(:response_too_large), do: "The marketplace response exceeds the 32 MiB limit."

  defp message(:connection_closed),
    do: "The marketplace connection closed before the request finished."

  defp message(:marketplace_unreachable), do: "The marketplace could not be reached."
  defp message(:release_changed), do: "The selected release changed. Refresh the marketplace."
  defp message(_), do: "The marketplace operation could not be completed."

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :selected_plugins, selected_plugins(assigns))

    ~H"""
    <.settings_layout current_path={@settings_path}>
      <div class="min-w-0 space-y-4">
        <h1 class="text-3xl font-bold">Plugins</h1>
        <p :if={@error && @marketplace_form == nil} role="alert" class="text-error">{@error}</p>
        <.dm_tab
          id="plugin-tabs"
          active_tab_name={@active_tab}
          variant="bordered"
          content_class="min-w-0 pt-4"
        >
          <:tab name="marketplace" phx_click={JS.navigate(~p"/settings/marketplaces")}>
            Marketplace
          </:tab>
          <:tab name="plugins" phx_click={JS.navigate(~p"/settings/plugins")}>
            Plugins
          </:tab>
          <:tab_content name="marketplace">
            <div class="space-y-3">
              <div class="flex flex-wrap items-center justify-between gap-3">
                <p class="max-w-3xl text-sm">
                  Backplane is built in and can be disabled. Add other Backplane registries, or HTTPS Git repositories on GitHub, GitLab, or Gitea. Synapsis reads
                  <code>.synapsis-plugin/marketplace.json</code>
                  from the repository. Deleting a marketplace does not uninstall its plugins.
                </p>
                <.dm_btn
                  type="button"
                  variant="primary"
                  phx-click="new_marketplace"
                  aria-label="Add marketplace"
                  disabled={@busy != nil}
                >
                  Add marketplace
                </.dm_btn>
              </div>
              <.data_grid
                id="plugin-marketplaces-grid"
                label="Marketplaces"
                data={@marketplaces}
                row_id={& &1["id"]}
              >
                <:col :let={marketplace} label="Name">
                  <strong>{marketplace["name"]}</strong>
                </:col>
                <:col :let={marketplace} label="URL" class="break-all">{marketplace["url"]}</:col>
                <:col :let={marketplace} label="Type">
                  {transport_label(marketplace["transport"])}
                </:col>
                <:col :let={marketplace} label="Status">
                  <.dm_badge
                    size="sm"
                    variant={if marketplace["enabled"], do: "success", else: "neutral"}
                  >
                    {if marketplace["enabled"], do: "Enabled", else: "Disabled"}
                  </.dm_badge>
                </:col>
                <:col :let={marketplace} label="Actions" searchable={false}>
                  <div class="flex gap-1">
                    <.dm_tooltip
                      :let={attrs}
                      id={"marketplace-#{marketplace["id"]}-edit"}
                      content="Edit marketplace"
                    >
                      <.dm_btn
                        {attrs}
                        type="button"
                        size="sm"
                        variant="outline"
                        shape="circle"
                        phx-click="edit_marketplace"
                        phx-value-id={marketplace["id"]}
                        aria-label={"Edit #{marketplace["name"]} marketplace"}
                        disabled={@busy != nil}
                      >
                        <.dm_icon name="ui:edit" />
                      </.dm_btn>
                    </.dm_tooltip>
                    <.dm_tooltip
                      :let={attrs}
                      id={"marketplace-#{marketplace["id"]}-toggle"}
                      content={if marketplace["enabled"], do: "Disable", else: "Enable"}
                    >
                      <.dm_btn
                        {attrs}
                        type="button"
                        size="sm"
                        variant="outline"
                        shape="circle"
                        phx-click="toggle_marketplace"
                        phx-value-id={marketplace["id"]}
                        phx-value-enabled={to_string(marketplace["enabled"] != true)}
                        aria-label={"#{if marketplace["enabled"], do: "Disable", else: "Enable"} #{marketplace["name"]} marketplace"}
                        disabled={@busy != nil}
                      >
                        <.dm_icon name={
                          if marketplace["enabled"], do: "ui:disable", else: "ui:enable"
                        } />
                      </.dm_btn>
                    </.dm_tooltip>
                    <.dm_tooltip
                      :let={attrs}
                      :if={not marketplace["builtin"]}
                      id={"marketplace-#{marketplace["id"]}-delete"}
                      content="Delete marketplace"
                    >
                      <.dm_btn
                        {attrs}
                        type="button"
                        size="sm"
                        variant="error"
                        shape="circle"
                        phx-click="delete_marketplace"
                        phx-value-id={marketplace["id"]}
                        aria-label={"Delete #{marketplace["name"]} marketplace"}
                        disabled={@busy != nil}
                      >
                        <.dm_icon name="ui:trash" />
                      </.dm_btn>
                    </.dm_tooltip>
                  </div>
                </:col>
              </.data_grid>
            </div>
          </:tab_content>
          <:tab_content name="plugins">
            <div class="space-y-3">
              <div class="flex flex-wrap items-center justify-end gap-2">
                <span :if={@selected_plugins != []} class="mr-auto text-sm" role="status">
                  {length(@selected_plugins)} selected
                </span>
                <.dm_btn
                  :if={@plugin_rows != []}
                  type="button"
                  size="sm"
                  variant="outline"
                  phx-click="bulk_plugin_status"
                  phx-value-action="enable"
                  disabled={@busy != nil or Enum.all?(@selected_plugins, & &1.enabled)}
                >
                  <.dm_icon name="ui:enable" /> Enable selected
                </.dm_btn>
                <.dm_btn
                  :if={@plugin_rows != []}
                  type="button"
                  size="sm"
                  variant="outline"
                  phx-click="bulk_plugin_status"
                  phx-value-action="disable"
                  disabled={@busy != nil or not Enum.any?(@selected_plugins, & &1.enabled)}
                >
                  <.dm_icon name="ui:disable" /> Disable selected
                </.dm_btn>
                <.dm_tooltip
                  :let={attrs}
                  :if={any_enabled?(@marketplaces)}
                  id="plugins-refresh"
                  content="Refresh plugins"
                >
                  <.dm_btn
                    {attrs}
                    type="button"
                    shape="circle"
                    variant="outline"
                    aria-label="Refresh plugins"
                    phx-click="refresh"
                    disabled={@busy != nil}
                  >
                    <.dm_icon name="ui:refresh" class="size-4" />
                  </.dm_btn>
                </.dm_tooltip>
              </div>
              <p :if={@busy == :catalog} role="status">Loading plugins…</p>
              <p :if={@busy == :plugin} role="status">Updating plugin…</p>
              <p :if={@busy == :bulk_plugins} role="status">Updating selected plugins…</p>
              <p :if={@plugin_rows == [] and @busy == nil and @error == nil}>
                {if any_enabled?(@marketplaces),
                  do: "These marketplaces have no published plugins.",
                  else: "The marketplace is disabled."}
              </p>
              <.data_grid
                :if={@plugin_rows != []}
                id="plugins-grid"
                label="Plugins"
                data={@plugin_rows}
                row_id={& &1.id}
                selection_event="select_plugins"
              >
                <:col :let={row} label="Plugin">
                  <strong>{row.name}</strong>
                  <p :if={row.release} class="text-sm">{row.release["manifest"]["description"]}</p>
                </:col>
                <:col :let={row} label="Version">
                  {plugin_version(row)}
                  <details :if={row.installation}>
                    <summary>Package details</summary>
                    <code class="break-all">SHA-256 {row.installation["artifact_digest"]}</code>
                    <p>
                      {Enum.map_join(
                        row.installation["skill"] ++ row.installation["mcp"],
                        ", ",
                        & &1["name"]
                      )}
                    </p>
                    <p :for={diagnostic <- row.installation["diagnostics"]}>{diagnostic}</p>
                  </details>
                </:col>
                <:col :let={row} label="Marketplace" class="break-all">{row.url}</:col>
                <:col :let={row} label="Status">
                  <.dm_badge size="sm" variant={if row.enabled, do: "success", else: "neutral"}>
                    {if row.enabled, do: "Enabled", else: "Disabled"}
                  </.dm_badge>
                </:col>
                <:col :let={row} label="Actions" searchable={false}>
                  <div class="flex gap-1">
                    <% {action, label, icon} =
                      if row.enabled,
                        do: {"disable", "Disable", "ui:disable"},
                        else: {"enable", "Enable", "ui:enable"} %>
                    <.dm_tooltip :let={attrs} id={"plugin-#{row.id}-#{action}"} content={label}>
                      <.dm_btn
                        {attrs}
                        type="button"
                        size="sm"
                        variant="outline"
                        shape="circle"
                        phx-click={action}
                        phx-value-id={row.id}
                        aria-label={"#{label} #{row.name}"}
                        disabled={@busy != nil}
                      >
                        <.dm_icon name={icon} />
                      </.dm_btn>
                    </.dm_tooltip>
                    <.dm_tooltip
                      :let={attrs}
                      :if={http_components(row.installation) != []}
                      id={"plugin-#{row.id}-mcp-credentials"}
                      content="Configure MCP credentials"
                    >
                      <.dm_btn
                        {attrs}
                        type="button"
                        size="sm"
                        variant="outline"
                        shape="circle"
                        phx-click="edit_mcp_credentials"
                        phx-value-id={row.id}
                        aria-label={"Configure MCP credentials for #{row.name}"}
                        disabled={@busy != nil}
                      >
                        <.dm_icon name="ui:key" />
                      </.dm_btn>
                    </.dm_tooltip>
                    <.dm_tooltip
                      :let={attrs}
                      :if={row.update}
                      id={"plugin-#{row.id}-update"}
                      content="Update"
                    >
                      <.dm_btn
                        {attrs}
                        type="button"
                        size="sm"
                        variant="outline"
                        shape="circle"
                        phx-click="update"
                        phx-value-id={row.id}
                        aria-label={"Update #{row.name}"}
                        disabled={@busy != nil}
                      >
                        <.dm_icon name="ui:sync" />
                      </.dm_btn>
                    </.dm_tooltip>
                  </div>
                </:col>
              </.data_grid>
            </div>
          </:tab_content>
        </.dm_tab>

        <.dm_modal
          :if={@marketplace_form}
          id="plugin-marketplace-modal"
          size="md"
          class="synapsis-mcp-modal"
          phx-hook="MCPFormModal"
          data-close-event="close_marketplace_form"
        >
          <:title>
            {if @marketplace_form[:id].value in [nil, ""],
              do: "Add marketplace",
              else: "Edit marketplace"}
          </:title>
          <:body>
            <p :if={@error} role="alert" class="mb-3 text-error">{@error}</p>
            <.form
              for={@marketplace_form}
              id="plugin-marketplace-form"
              phx-submit="save_marketplace"
              class="space-y-3"
            >
              <input type="hidden" name="marketplace[id]" value={@marketplace_form[:id].value} />
              <.dm_input field={@marketplace_form[:name]} label="Name" required />
              <.dm_input
                field={@marketplace_form[:url]}
                type="text"
                label="Marketplace URL"
                placeholder="https://github.com/org/plugins"
                required
              />
              <.dm_input field={@marketplace_form[:ref]} label="Git ref" placeholder="HEAD" />
              <.dm_input
                field={@marketplace_form[:git_username]}
                label="Git username"
                placeholder="x-access-token"
              />
              <.dm_select
                field={@marketplace_form[:credential_id]}
                label="Credential"
                options={[{"", "None"} | Enum.map(@credentials, &{&1.id, &1.name})]}
              />
              <.dm_checkbox field={@marketplace_form[:enabled]} label="Enabled" />
              <p class="text-sm">
                Git ref and username apply to a Git repository. Deleting a marketplace does not uninstall its plugins.
              </p>
              <div class="flex items-center gap-2">
                <.dm_btn type="submit" variant="primary" disabled={@busy != nil}>
                  Save marketplace
                </.dm_btn>
                <.dm_btn type="button" variant="ghost" phx-click="close_marketplace_form">
                  Cancel
                </.dm_btn>
              </div>
            </.form>
          </:body>
        </.dm_modal>

        <.dm_modal
          :if={@editing_installation}
          id="plugin-mcp-credentials"
          size="md"
          class="synapsis-mcp-modal"
          phx-hook="MCPFormModal"
          data-close-event="close_mcp_credentials"
        >
          <:title>MCP credentials for {@editing_installation["name"]}</:title>
          <:body>
            <p :if={@binding_error} role="alert" class="text-error">{@binding_error}</p>
            <.form
              :for={component <- http_components(@editing_installation)}
              for={%{}}
              id={"plugin-mcp-binding-#{component["id"]}"}
              class="mb-4 space-y-2"
              phx-submit="bind_mcp_credential"
            >
              <h3 class="font-semibold">{component["name"]}</h3>
              <p class="break-all text-sm">{component["url"]}</p>
              <input type="hidden" name="component_id" value={component["id"]} />
              <input type="hidden" name="expected_url" value={component["url"]} />
              <.dm_select
                id={"plugin-mcp-credential-#{component["id"]}"}
                name="credential_id"
                label={"Credential for #{component["name"]}"}
                value={get_in(component, ["config", "plugin_credential_id"]) || ""}
                options={[{"", "None"} | Enum.map(@credentials, &{&1.id, &1.name})]}
              />
              <.dm_btn type="submit" variant="primary">Save</.dm_btn>
            </.form>
          </:body>
          <:footer>
            <.dm_btn type="button" variant="ghost" phx-click="close_mcp_credentials">Close</.dm_btn>
          </:footer>
        </.dm_modal>
      </div>
    </.settings_layout>
    """
  end

  defp plugin_version(%{installation: %{"version" => version}}), do: version

  defp plugin_version(%{release: release}),
    do: release["upstream_version"] || String.slice(release["artifact_digest"], 0, 12)

  defp assign_route(socket) do
    marketplace? = socket.assigns.live_action == :marketplaces

    assign(socket,
      active_tab: if(marketplace?, do: "marketplace", else: "plugins"),
      page_title: if(marketplace?, do: "Marketplaces", else: "Plugins"),
      settings_path: if(marketplace?, do: "/settings/marketplaces", else: "/settings/plugins")
    )
  end

  defp any_enabled?(marketplaces), do: Enum.any?(marketplaces, &(&1["enabled"] == true))

  defp transport_label("git"), do: "Git"
  defp transport_label("registry"), do: "Backplane registry"
  defp transport_label(_), do: "Marketplace"

  defp blank_marketplace_form do
    to_form(
      %{
        "id" => "",
        "name" => "",
        "url" => "",
        "ref" => "HEAD",
        "git_username" => "x-access-token",
        "credential_id" => "",
        "enabled" => true
      },
      as: :marketplace
    )
  end

  defp marketplace_form(record) do
    to_form(
      Map.take(record, ["id", "name", "url", "ref", "git_username", "credential_id", "enabled"]),
      as: :marketplace
    )
  end

  defp refresh_marketplaces(socket) do
    marketplaces = PluginMarketplace.marketplaces()
    socket = assign(socket, marketplaces: marketplaces, error: nil)

    if any_enabled?(marketplaces) do
      push_navigate(socket, to: ~p"/settings/plugins")
    else
      socket =
        socket |> assign(catalog: [], busy: nil, active_tab: "marketplace") |> reload_plugins()

      if socket.assigns.live_action == :marketplaces do
        socket
      else
        push_navigate(socket, to: ~p"/settings/marketplaces")
      end
    end
  end
end
