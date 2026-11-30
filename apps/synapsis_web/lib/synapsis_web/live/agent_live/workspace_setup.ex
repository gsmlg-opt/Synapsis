defmodule SynapsisWeb.AgentLive.WorkspaceSetup do
  use SynapsisWeb, :html

  alias SynapsisWeb.AgentLive.Sessions

  attr :setup, :map, required: true
  attr :agent, :map, required: true

  def panel(assigns) do
    ~H"""
    <section
      id="agent-workspace-setup"
      class="space-y-3 rounded-lg border border-outline-variant bg-surface-container-high p-4"
    >
      <div>
        <h4 class="font-semibold">Workspace setup</h4>
        <code class="break-all text-xs text-on-surface-variant">{@setup.root}</code>
      </div>
      <p :if={match?({:info, _}, @setup.message)} role="status" class="text-sm">
        {elem(@setup.message, 1)}
      </p>
      <p :if={match?({:error, _}, @setup.message)} role="alert" class="text-sm text-error">
        {elem(@setup.message, 1)}
      </p>

      <%= if @setup.reviewing do %>
        <div id="workspace-initialization-preview" class="space-y-2 text-sm">
          <h5 class="font-medium">Review workspace initialization</h5>
          <p>
            Create missing files and update untouched starter templates. Custom content and intentionally empty files are preserved.
          </p>
          <dl class="grid grid-cols-[auto_1fr] gap-x-3 gap-y-1">
            <dt><code>AGENTS.md</code></dt><dd>Working instructions</dd>
            <dt><code>SOUL.md</code></dt><dd>Role, personality, and communication style</dd>
            <dt><code>USER.md</code></dt><dd>User preferences</dd>
            <dt><code>MEMORY.md</code></dt><dd>Long-term notes and decisions</dd>
          </dl>
          <p :if={@setup.status != :complete}>
            The temporary <code>BOOTSTRAP.md</code>
            guides the first private conversation and is retired when setup is complete.
          </p>
          <p :if={@setup.status == :complete}>The first conversation is already complete.</p>
        </div>
        <div class="flex flex-wrap gap-2">
          <.dm_btn
            id="confirm-workspace-initialization"
            type="button"
            variant="primary"
            size="sm"
            phx-click="initialize_workspace_files"
          >
            Confirm initialization
          </.dm_btn>
          <.dm_btn type="button" size="sm" phx-click="cancel_workspace_setup">Cancel</.dm_btn>
        </div>
      <% else %>
        <%= case @setup.status do %>
          <% :uninitialized -> %>
            <p class="text-sm">
              Initialize this workspace to prepare the Agent’s instructions and first private conversation.
            </p>
          <% :pending -> %>
            <div id="workspace-first-conversation" class="space-y-2 text-sm">
              <h5 class="font-medium">First private conversation pending</h5>
              <p>
                Say hello and work out the Agent’s role, communication style, and your preferences together.
              </p>
              <%= cond do %>
                <% !@agent.enabled -> %>
                  <p>Enable this Agent under Availability to start the conversation.</p>
                <% !Sessions.agent_model_ready?(@agent) -> %>
                  <p>
                    Choose an available model in
                    <.dm_link patch={~p"/agent/agents/#{@agent.id}/config"}>Agent settings</.dm_link>
                    to start the conversation.
                  </p>
                <% true -> %>
                  <p>{chat_help(@agent.kind)}</p>
                  <.dm_link
                    id="workspace-onboarding-chat"
                    navigate={~p"/agent/agents/#{@agent.name}/sessions"}
                    class="btn btn-primary btn-sm"
                  >
                    {if @agent.kind == :host_voice,
                      do: "Open device conversation",
                      else: "Open Agent sessions"}
                  </.dm_link>
              <% end %>
              <p>
                Review and save your agreed instructions and preferences in <.dm_link patch={
                  ~p"/agent/agents/#{@agent.id}/config/workspace"
                }>Workspace</.dm_link>. If you finish the files yourself, retire the setup guide here.
              </p>
              <details>
                <summary class="cursor-pointer">View BOOTSTRAP.md</summary>
                <pre class="mt-2 max-h-56 overflow-auto whitespace-pre-wrap break-words rounded-md border border-outline-variant p-3 text-xs">{@setup.guide}</pre>
              </details>
              <.dm_btn
                id="finish-workspace-setup"
                type="button"
                size="sm"
                phx-click="finish_workspace_setup"
              >
                Finish setup
              </.dm_btn>
            </div>
          <% :complete -> %>
            <p id="workspace-setup-complete" class="text-sm">
              Setup complete. You can edit the four files in <.dm_link patch={
                ~p"/agent/agents/#{@agent.id}/config/workspace"
              }>Workspace</.dm_link>.
            </p>
          <% :unavailable -> %>
            <p role="alert" class="text-sm text-error">
              The workspace setup status could not be read.
            </p>
        <% end %>
        <.dm_btn
          id="initialize-workspace-files"
          type="button"
          size="sm"
          phx-click="review_workspace_setup"
        >
          Initialize workspace files
        </.dm_btn>
      <% end %>
    </section>
    """
  end

  defp chat_help(:standard), do: "Choose New Session to start a private chat with this Agent."
  defp chat_help(:voice), do: "Choose New Session and then Start call to speak with this Agent."
  defp chat_help(:host_voice), do: "Open the device conversation and select Start call."
end
