defmodule SynapsisWeb.SettingsLive do
  @moduledoc "Appearance settings for the application."
  use SynapsisWeb, :live_view

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Appearance",
       title_settings: Synapsis.Provider.TitleClient.settings(),
       title_connections: Synapsis.Provider.TitleClient.connections(),
       title_error: nil
     )}
  end

  @impl true
  def handle_event("save_title_settings", params, socket) do
    case Synapsis.Provider.TitleClient.configure(params) do
      :ok ->
        {:noreply,
         socket
         |> assign(title_settings: Synapsis.Provider.TitleClient.settings(), title_error: nil)
         |> put_flash(:info, "Session title settings saved")}

      {:error, _} ->
        {:noreply,
         assign(socket, title_error: "Choose a Backplane connection and a valid endpoint slug.")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.settings_layout current_path="/settings" content_class="max-w-4xl">
      <h1 class="text-3xl font-bold mb-3">Appearance</h1>
      <p id="theme-description" class="text-lg text-on-surface-variant mb-8">
        Choose system theme preference: automatic, light, or dark.
      </p>

      <div
        id="appearance-theme"
        phx-hook="ThemeSwitcher"
        class="theme-controller theme-controller-lg w-full"
        role="radiogroup"
        aria-label="Theme"
        aria-describedby="theme-description"
      >
        <input
          id="theme-auto"
          type="radio"
          name="theme-mode"
          value="auto"
          class="theme-controller-item"
          checked
        />
        <label for="theme-auto" class="theme-controller-label">
          <.dm_mdi name="monitor" class="w-6 h-6" aria-hidden="true" /> Auto
        </label>
        <input
          id="theme-light"
          type="radio"
          name="theme-mode"
          value="sunshine"
          class="theme-controller-item"
        />
        <label for="theme-light" class="theme-controller-label">
          <.dm_mdi name="white-balance-sunny" class="w-6 h-6" aria-hidden="true" /> Light
        </label>
        <input
          id="theme-dark"
          type="radio"
          name="theme-mode"
          value="moonlight"
          class="theme-controller-item"
        />
        <label for="theme-dark" class="theme-controller-label">
          <.dm_mdi name="weather-night" class="w-6 h-6" aria-hidden="true" /> Dark
        </label>
      </div>
      <section class="mt-10 max-w-xl" aria-labelledby="session-titles-heading">
        <h2 id="session-titles-heading" class="text-xl font-semibold mb-4">Session titles</h2>
        <.dm_form
          for={%{}}
          id="session-title-settings"
          phx-submit="save_title_settings"
          class="space-y-4"
        >
          <.dm_input
            type="checkbox"
            id="title-enabled"
            name="enabled"
            label="Generate titles automatically"
            value={@title_settings["enabled"]}
          />
          <.dm_input
            type="select"
            id="title-provider"
            name="provider_id"
            label="Backplane connection"
            value={@title_settings["provider_id"]}
            options={[{"Select a connection", ""}] ++ Enum.map(@title_connections, &{&1.name, &1.id})}
          />
          <.dm_input
            id="title-endpoint"
            name="endpoint"
            label="Named endpoint (optional)"
            value={@title_settings["endpoint"] || ""}
          />
          <p :if={@title_error} role="alert" class="text-error">{@title_error}</p>
          <.dm_btn type="submit" variant="primary">Save title settings</.dm_btn>
        </.dm_form>
      </section>
    </.settings_layout>
    """
  end
end
