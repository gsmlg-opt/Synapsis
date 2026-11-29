defmodule SynapsisWeb.PluginMarketplaceLive do
  use SynapsisWeb, :live_view
  alias Synapsis.{Credentials, PluginMarketplace}

  @impl true
  def mount(_params, _session, socket) do
    {:ok, credentials} = Credentials.list()
    settings = PluginMarketplace.settings()

    socket =
      assign(socket,
        page_title: "Plugins",
        settings: settings,
        credentials: credentials,
        endpoint_form: to_form(settings, as: :marketplace),
        catalog: [],
        busy: nil,
        error: nil,
        installed: PluginMarketplace.installed()
      )

    {:ok, if(connected?(socket) and settings["url"] != "", do: refresh(socket), else: socket)}
  end

  @impl true
  def handle_event(_, _, %{assigns: %{busy: busy}} = socket) when not is_nil(busy),
    do: {:noreply, socket}

  def handle_event("configure", %{"marketplace" => attrs}, socket) do
    case PluginMarketplace.configure(attrs["url"], attrs["credential_id"] || "") do
      {:ok, settings} ->
        {:noreply,
         socket
         |> assign(
           settings: settings,
           endpoint_form: to_form(settings, as: :marketplace),
           catalog: []
         )
         |> refresh()}

      {:error, reason} ->
        {:noreply,
         assign(socket, endpoint_form: to_form(attrs, as: :marketplace), error: message(reason))}
    end
  end

  def handle_event("refresh", _, socket), do: {:noreply, refresh(socket)}

  def handle_event("install", %{"id" => id}, socket) do
    url = socket.assigns.settings["url"]

    case Enum.find(socket.assigns.catalog, &(&1["plugin_id"] == id)) do
      nil ->
        {:noreply, assign(socket, error: "Refresh the marketplace before installing.")}

      release ->
        {:noreply,
         socket
         |> assign(busy: :install, error: nil)
         |> start_async(:install, fn ->
           PluginMarketplace.install(url, id, release["release_id"], release["artifact_digest"])
         end)}
    end
  end

  def handle_event("uninstall", %{"id" => id}, socket) do
    {:noreply,
     socket
     |> assign(busy: :uninstall, error: nil)
     |> start_async(:uninstall, fn ->
       PluginMarketplace.uninstall(id)
     end)}
  end

  defp refresh(socket) do
    socket
    |> assign(busy: :catalog, error: nil)
    |> start_async(:catalog, &PluginMarketplace.catalog/0)
  end

  @impl true
  def handle_async(:catalog, {:ok, {:ok, catalog}}, socket),
    do: {:noreply, assign(socket, catalog: catalog, busy: nil, error: nil)}

  def handle_async(:install, {:ok, {:ok, _}}, socket),
    do:
      {:noreply,
       socket
       |> assign(installed: PluginMarketplace.installed(), busy: nil)
       |> put_flash(:info, "Plugin installed")}

  def handle_async(:uninstall, {:ok, :ok}, socket),
    do:
      {:noreply,
       socket
       |> assign(installed: PluginMarketplace.installed(), busy: nil)
       |> put_flash(:info, "Plugin uninstalled")}

  def handle_async(event, {:ok, {:error, reason}}, socket),
    do: failed(socket, event, message(reason))

  def handle_async(event, {:exit, _}, socket),
    do: failed(socket, event, "Marketplace operation failed.")

  defp failed(socket, event, error) do
    socket = if event == :catalog, do: assign(socket, :catalog, []), else: socket
    {:noreply, assign(socket, error: error, busy: nil)}
  end

  defp message({:http_status, status}) when status in [401, 403],
    do: "Marketplace access denied. Check the credential and its plugin::read scope."

  defp message({:http_status, status}), do: "The marketplace returned HTTP #{status}."
  defp message(:invalid_marketplace_url), do: "Enter a valid HTTP or HTTPS marketplace URL."
  defp message(:credential_unavailable), do: "The selected credential is unavailable."

  defp message(reason) when reason in [:digest_mismatch, :installed_content_changed],
    do: "Plugin integrity verification failed."

  defp message(:marketplace_unreachable), do: "The marketplace could not be reached."
  defp message(:release_changed), do: "The selected release changed. Refresh the marketplace."
  defp message(_), do: "The marketplace operation could not be completed."

  @impl true
  def render(assigns) do
    ~H"""
    <.settings_layout current_path="/settings/plugins">
      <div class="min-w-0 space-y-6">
        <h1 class="text-3xl font-bold">Plugins</h1>
        <section aria-labelledby="plugin-source" class="space-y-3">
          <h2 id="plugin-source" class="text-lg font-semibold">Marketplace</h2>
          <.form
            for={@endpoint_form}
            id="plugin-marketplace-settings"
            phx-submit="configure"
            class="space-y-3"
          >
            <.dm_input
              field={@endpoint_form[:url]}
              type="url"
              label="Marketplace URL"
              placeholder="https://backplane.example/marketplaces/backplane/synapsis"
              required
            />
            <.dm_select
              field={@endpoint_form[:credential_id]}
              label="Credential"
              options={[{"", "None"} | Enum.map(@credentials, &{&1.id, &1.name})]}
            />
            <.dm_btn type="submit" variant="primary" disabled={@busy != nil}>
              Save marketplace
            </.dm_btn>
          </.form>
        </section>
        <p :if={@error} role="alert" class="text-error">{@error}</p>
        <section :if={@settings["url"] != ""} aria-labelledby="marketplace-catalog" class="space-y-3">
          <div class="flex items-center gap-3">
            <h2 id="marketplace-catalog" class="text-lg font-semibold">Available plugins</h2>
            <.dm_btn
              type="button"
              variant="outline"
              size="sm"
              phx-click="refresh"
              disabled={@busy != nil}
            >
              Refresh
            </.dm_btn>
          </div>
          <p :if={@busy == :catalog} role="status">Loading plugins…</p>
          <p :if={@catalog == [] and @busy == nil and @error == nil}>
            This marketplace has no published plugins.
          </p>
          <div :if={@catalog != []} class="overflow-x-auto">
            <.dm_table id="plugin-marketplace-catalog" data={@catalog} hover>
              <:col :let={release} label="Plugin">
                <strong>{release["name"]}</strong><p class="text-sm">
                  {release["manifest"]["description"]}
                </p>
              </:col>
              <:col :let={release} label="Version">
                {release["upstream_version"] || String.slice(release["artifact_digest"], 0, 12)}
              </:col>
              <:col :let={release} label="Actions">
                <.dm_tooltip :let={attrs} content="Install">
                  <.dm_btn
                    {attrs}
                    type="button"
                    id={"install-plugin-#{release["plugin_id"]}"}
                    phx-click="install"
                    phx-value-id={release["plugin_id"]}
                    aria-label={"Install #{release["name"]}"}
                    disabled={
                      @busy != nil or
                        Enum.any?(
                          @installed,
                          &(&1["url"] == @settings["url"] and &1["plugin_id"] == release["plugin_id"] and
                              &1["release_id"] == release["release_id"])
                        )
                    }
                    size="sm"
                    variant="outline"
                    shape="circle"
                  >
                    <.dm_mdi name="download" />
                  </.dm_btn>
                </.dm_tooltip>
              </:col>
            </.dm_table>
          </div>
        </section>
        <section aria-labelledby="installed-plugins-heading" class="space-y-3">
          <h2 id="installed-plugins-heading" class="text-lg font-semibold">Installed plugins</h2>
          <p :if={@installed == []}>No plugins installed.</p>
          <div :if={@installed != []} class="overflow-x-auto">
            <.dm_table id="installed-plugins" data={@installed} hover>
              <:col :let={install} label="Plugin">{install["name"]}</:col>
              <:col :let={install} label="Version">
                {install["version"]}
                <details>
                  <summary>Package details</summary><p class="break-all">{install["url"]}</p><code class="break-all">SHA-256 {install[
                    "artifact_digest"
                  ]}</code><p :for={diagnostic <- install["diagnostics"]}>{diagnostic}</p>
                </details>
              </:col>
              <:col :let={install} label="Components">
                {Enum.map_join(install["skill"] ++ install["mcp"], ", ", & &1["name"])}
              </:col>
              <:col :let={install} label="Actions">
                <.dm_tooltip :let={attrs} content="Uninstall">
                  <.dm_btn
                    {attrs}
                    type="button"
                    size="sm"
                    variant="error"
                    shape="circle"
                    aria-label={"Uninstall #{install["name"]}"}
                    phx-click="uninstall"
                    phx-value-id={install["id"]}
                    data-confirm={"Uninstall #{install["name"]} and remove its components?"}
                    disabled={@busy != nil}
                  >
                    <.dm_mdi name="trash-can-outline" />
                  </.dm_btn>
                </.dm_tooltip>
              </:col>
            </.dm_table>
          </div>
        </section>
      </div>
    </.settings_layout>
    """
  end
end
