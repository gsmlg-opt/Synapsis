defmodule SynapsisWeb.SkillLive.Show do
  use SynapsisWeb, :live_view

  alias Synapsis.{SkillPreview, Skills}

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    if connected?(socket), do: Synapsis.Providers.subscribe()
    {:ok, load_skill(socket, id)}
  end

  @impl true
  def handle_info({:provider_catalog_changed}, socket) do
    {:noreply, load_skill(socket, socket.assigns.skill.id)}
  end

  defp load_skill(socket, id) do
    case Skills.get(id) do
      nil ->
        socket
        |> put_flash(:error, "Skill not found")
        |> push_navigate(to: ~p"/settings/skills")

      skill ->
        socket
        |> assign(skill: skill, page_title: skill.name, selected_file: nil)
        |> assign_async(
          :preview,
          fn ->
            with {:ok, preview} <- SkillPreview.load(skill), do: {:ok, %{preview: preview}}
          end,
          reset: true
        )
    end
  end

  @impl true
  def handle_event("view_file", %{"path" => path}, socket) do
    case socket.assigns.preview do
      %{ok?: true, result: preview} ->
        if Enum.any?(preview.files, &(&1.path == path)),
          do: {:noreply, assign(socket, :selected_file, path)},
          else: {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("retry_preview", _params, socket),
    do: {:noreply, load_skill(socket, socket.assigns.skill.id)}

  @impl true
  def render(assigns) do
    ~H"""
    <.settings_layout current_path="/settings/skills">
      <.breadcrumb class="mb-4">
        <:crumb to={~p"/settings"}>Settings</:crumb>
        <:crumb to={~p"/settings/skills"}>Skills</:crumb>
        <:crumb>{@skill.name}</:crumb>
      </.breadcrumb>

      <section id="skill-detail" class="min-w-0 space-y-5">
        <.dm_link navigate={~p"/settings/skills"} class="inline-flex items-center gap-2">
          <.dm_icon name="ui:arrow-left" class="size-4" /> Back to Skills
        </.dm_link>
        <h1 class="break-words text-2xl font-bold">{@skill.name}</h1>

        <.async_result :let={preview} assign={@preview}>
          <:loading>
            <p role="status">Loading skill…</p>
          </:loading>
          <:failed :let={_reason}>
            <div role="alert" class="flex flex-wrap items-center gap-3">
              <span>Could not load the skill contents.</span>
              <.dm_btn type="button" size="sm" phx-click="retry_preview">Retry</.dm_btn>
            </div>
          </:failed>
          <div class="grid min-w-0 gap-6 lg:grid-cols-[minmax(12rem,16rem)_minmax(0,1fr)]">
            <nav aria-label="Skill files" class="min-w-0">
              <h2 class="mb-2 font-semibold">Files</h2>
              <ul class="max-h-64 space-y-1 overflow-auto lg:max-h-[65vh]">
                <li :for={file <- preview.files}>
                  <button
                    type="button"
                    phx-click="view_file"
                    phx-value-path={file.path}
                    aria-current={file.path == (@selected_file || preview.entrypoint) && "true"}
                    class="w-full break-all rounded px-3 py-2 text-left font-mono text-sm hover:bg-surface-container aria-[current=true]:bg-primary-container aria-[current=true]:text-on-primary-container"
                  >
                    {file.path}
                  </button>
                </li>
              </ul>
            </nav>
            <article id="skill-file-preview" class="min-w-0 space-y-4">
              <h2 class="break-all font-mono text-lg font-semibold">
                {@selected_file || preview.entrypoint}
              </h2>
              <%= if @selected_file in [nil, preview.entrypoint] do %>
                <% {origin, yaml} = preview.frontmatter %>
                <section :if={yaml not in [nil, ""]} aria-labelledby="frontmatter-heading">
                  <h3 id="frontmatter-heading" class="mb-2 text-sm font-semibold">
                    {if origin == :original, do: "YAML front matter", else: "Stored metadata (YAML)"}
                  </h3>
                  <pre
                    id="skill-frontmatter"
                    class="overflow-auto rounded bg-surface-container p-4 text-sm"
                  ><code class="language-yaml">{yaml}</code></pre>
                </section>
                <.skill_markdown source={preview.body} />
              <% else %>
                <%= case SkillPreview.file(preview, @selected_file) do %>
                  <% {:markdown, content} -> %>
                    <.skill_markdown source={content} />
                  <% {:text, content, language} -> %>
                    <pre class="overflow-auto rounded bg-surface-container p-4 text-sm"><code class={"language-#{language}"}>{content}</code></pre>
                  <% {:image, uri} -> %>
                    <img src={uri} alt={@selected_file} class="max-w-full" />
                  <% :too_large -> %>
                    <p>This file is too large to preview.</p>
                  <% :binary -> %>
                    <p>Preview unavailable for this file type.</p>
                <% end %>
              <% end %>
            </article>
          </div>
        </.async_result>
      </section>
    </.settings_layout>
    """
  end

  defp skill_markdown(assigns) do
    ~H"""
    <.dm_markdown_body
      id="skill-markdown"
      class="min-w-0 overflow-x-auto"
      source={@source}
      plugins={[MDExGFM]}
      options={[render: [unsafe: false], sanitize: [rm_tags: ["img"]]]}
    />
    """
  end
end
