defmodule SynapsisWeb.AgentLive.Files do
  use SynapsisWeb, :live_component

  alias Synapsis.Agent.WorkspaceFiles

  @impl true
  def update(%{root: root}, %{assigns: %{root: root}} = socket), do: {:ok, socket}

  def update(assigns, socket) do
    names = WorkspaceFiles.names()

    {:ok,
     socket
     |> assign(assigns)
     |> assign(names: names, drafts: %{}, name: hd(names))
     |> reload()}
  end

  @impl true
  def handle_event("select_file", %{"name" => name}, socket) do
    if name in socket.assigns.names and name != socket.assigns.name do
      drafts =
        if dirty?(socket.assigns.file),
          do: Map.put(socket.assigns.drafts, socket.assigns.name, socket.assigns.file),
          else: socket.assigns.drafts

      {draft, drafts} = Map.pop(drafts, name)
      socket = assign(socket, name: name, drafts: drafts, preview: false, message: nil)
      {:noreply, if(draft, do: assign(socket, file: draft), else: reload(socket))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("refresh_file", _, socket), do: {:noreply, reload(socket, socket.assigns.file)}

  def handle_event("reset_file", _, %{assigns: %{file: %{} = file}} = socket) do
    {:noreply, assign(socket, file: %{file | content: file.saved || ""}, message: nil)}
  end

  def handle_event("preview_file", _, socket) do
    {:noreply, update(socket, :preview, &(!&1))}
  end

  def handle_event(
        event,
        %{"file" => %{"name" => name, "content" => content}},
        %{assigns: %{name: name, file: %{} = file}} = socket
      )
      when event in ["change_file", "save_file"] and is_binary(content) do
    socket = assign(socket, file: %{file | content: content}, message: nil)

    if event == "save_file" do
      case WorkspaceFiles.write(socket.assigns.root, name, content, file.saved) do
        :ok ->
          {:noreply,
           assign(socket,
             file: %{saved: content, content: content},
             message: {:info, "#{name} saved."}
           )}

        {:error, reason} ->
          {:noreply, assign(socket, message: {:error, error_message(reason)})}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  defp reload(socket, previous_file \\ nil) do
    socket = assign(socket, preview: false, message: nil)

    case WorkspaceFiles.read(socket.assigns.root, socket.assigns.name) do
      {:ok, text} ->
        assign(socket, file: %{saved: text, content: text})

      {:error, :not_found} ->
        assign(socket, file: %{saved: nil, content: ""})

      {:error, reason} ->
        assign(socket, file: previous_file, message: {:error, error_message(reason)})
    end
  end

  defp dirty?(%{saved: saved, content: content}), do: content != (saved || "")
  defp dirty?(nil), do: false

  defp error_message(:conflict),
    do: "The file changed on disk. Copy your edits and refresh to load the current version."

  defp error_message(:file_limit), do: "The file exceeds the 64 KiB limit."
  defp error_message(:invalid_encoding), do: "This file must contain UTF-8 text."

  defp error_message(:save_uncertain),
    do: "The save could not be confirmed. Refresh to check the file."

  defp error_message(_reason), do: "Unable to access this workspace file."

  defp placeholder("AGENTS.md"), do: "Describe how this Agent should work in this workspace."
  defp placeholder("SOUL.md"), do: "Describe the Agent’s personality, tone, and values."
  defp placeholder("USER.md"), do: "Describe the user and their working preferences."
  defp placeholder("MEMORY.md"), do: "Record facts and decisions this Agent should remember."

  @impl true
  def render(assigns) do
    ~H"""
    <section
      id="agent-files"
      class="mt-5 min-w-0 space-y-4 rounded-lg border border-outline-variant bg-surface-container p-4 sm:p-5"
    >
      <div class="flex flex-wrap items-start justify-between gap-2">
        <div>
          <h3 class="text-lg font-semibold">Files</h3>
          <p class="text-sm text-on-surface-variant">
            Loaded automatically when the Agent runs. USER.md and MEMORY.md are used in private root conversations.
          </p>
        </div>
        <.dm_btn
          type="button"
          size="sm"
          phx-click="refresh_file"
          phx-target={@myself}
          data-confirm={dirty?(@file) && "Discard edits to #{@name} and reload from disk?"}
        >
          Refresh
        </.dm_btn>
      </div>

      <.dm_tab
        id="agent-file-tabs"
        active_tab_name={@name}
        header_class="max-w-full overflow-x-auto"
        variant="bordered"
        size="sm"
        content_class="min-w-0 pt-4"
      >
        <:tab
          :for={name <- @names}
          name={name}
          phx_click={JS.push("select_file", target: @myself, value: %{name: name})}
        >
          {Path.rootname(name)}
        </:tab>
        <:tab_content :for={name <- @names} name={name}>
          <p class="break-all font-mono text-xs text-on-surface-variant">{Path.join(@root, name)}</p>
          <p :if={match?(%{saved: nil}, @file)} class="mt-1 text-sm text-on-surface-variant">
            Save to create this file, or prepare the workspace and its first conversation in <.dm_link patch={
              @management_path
            }>Management</.dm_link>.
          </p>
          <p :if={match?({:info, _}, @message)} role="status" class="mt-2 text-sm">
            {elem(@message, 1)}
          </p>
          <p :if={match?({:error, _}, @message)} role="alert" class="mt-2 text-sm text-error">
            {elem(@message, 1)}
          </p>
          <.dm_form
            :if={@file}
            for={%{}}
            id="agent-file-form"
            phx-change="change_file"
            phx-submit="save_file"
            phx-target={@myself}
            class="mt-3 space-y-3"
          >
            <input type="hidden" name="file[name]" value={name} />
            <div class="flex flex-wrap justify-end gap-2">
              <.dm_btn type="button" size="sm" phx-click="preview_file" phx-target={@myself}>
                {if @preview, do: "Edit", else: "Preview"}
              </.dm_btn>
              <.dm_btn
                type="button"
                size="sm"
                phx-click="reset_file"
                phx-target={@myself}
                disabled={!dirty?(@file)}
              >
                Reset
              </.dm_btn>
              <.dm_btn
                type="submit"
                variant="primary"
                size="sm"
                disabled={!is_nil(@file.saved) and !dirty?(@file)}
              >
                Save file
              </.dm_btn>
            </div>
            <div :if={@preview} class="overflow-x-auto rounded-md border border-outline-variant p-4">
              <.dm_markdown_body
                id="agent-file-preview"
                source={@file.content}
                plugins={[MDExGFM]}
                options={[render: [unsafe: false], sanitize: [rm_tags: ["img"]]]}
              />
            </div>
            <div hidden={@preview}>
              <.dm_textarea
                id="agent-file-content"
                name="file[content]"
                value={@file.content}
                label="Content"
                placeholder={placeholder(name)}
                rows={16}
                textarea_class="w-full font-mono"
              />
            </div>
          </.dm_form>
        </:tab_content>
      </.dm_tab>
    </section>
    """
  end
end
