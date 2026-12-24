defmodule SynapsisWeb.CoreComponents do
  @moduledoc """
  Provides core UI components for the Synapsis web interface.

  Most components come from `duskmoon_phoenix` via `use DuskmoonPhoenix.Component`.
  This module holds app-specific components only.
  """
  use Phoenix.Component
  use DuskmoonPhoenix.Component

  import SynapsisWeb.MessageHelpers

  use Phoenix.VerifiedRoutes,
    endpoint: SynapsisServer.Endpoint,
    router: SynapsisServer.Router,
    statics: SynapsisWeb.static_paths()

  @doc """
  Dashboard statistic card with icon, value, and label.
  """
  attr :icon, :string, required: true
  attr :value, :string, required: true
  attr :label, :string, required: true
  attr :color, :string, default: "primary"
  attr :to, :string, default: nil
  attr :class, :string, default: nil

  def stat_card(assigns) do
    ~H"""
    <.dm_card variant="bordered" class={@class}>
      <div class="flex items-center gap-4">
        <div class={"text-#{@color}"}>
          <.dm_icon name={@icon} class="w-8 h-8" />
        </div>
        <div>
          <div class={"text-2xl font-bold text-#{@color}"}>{@value}</div>
          <div class="text-sm text-on-surface-variant">{@label}</div>
        </div>
      </div>
    </.dm_card>
    """
  end

  @doc """
  Empty state placeholder with icon, message, and optional CTA.
  """
  attr :icon, :string, required: true
  attr :title, :string, required: true
  attr :description, :string, default: nil
  attr :class, :string, default: nil
  slot :action

  def empty_state(assigns) do
    ~H"""
    <div class={["text-center py-12", @class]}>
      <.dm_icon name={@icon} class="w-12 h-12 text-on-surface-variant/50 mx-auto mb-3" />
      <h3 class="text-lg font-medium text-on-surface-variant">{@title}</h3>
      <p :if={@description} class="text-sm text-on-surface-variant mt-1">{@description}</p>
      <div :if={@action != []} class="mt-4">
        {render_slot(@action)}
      </div>
    </div>
    """
  end

  @doc """
  Chat message bubble — right-aligned for user, left-aligned for assistant/system.
  """
  attr :role, :string, required: true, values: ~w(user assistant system)
  attr :label, :string, default: nil
  attr :avatar, :string, default: nil
  attr :time, :string, default: nil
  attr :status, :string, default: nil
  attr :class, :string, default: nil

  slot :inner_block, required: true

  def chat_bubble(assigns) do
    assigns =
      assigns
      |> assign(:align, if(assigns.role == "user", do: "end", else: "start"))
      |> assign(:color, if(assigns.role == "user", do: "primary", else: nil))
      |> assign(:variant, if(assigns.role == "user", do: "filled", else: "tonal"))
      |> assign(:author, chat_author(assigns.role, assigns.label))
      |> assign(:display_avatar, chat_avatar(assigns.role, assigns.avatar, assigns.label))

    ~H"""
    <.dm_chat
      align={@align}
      color={@color}
      variant={@variant}
      size="sm"
      author={@author}
      avatar={@display_avatar}
      time={@time}
      status={@status}
      class={@class}
    >
      {render_slot(@inner_block)}
    </.dm_chat>
    """
  end

  defp chat_author("user", _label), do: "You"
  defp chat_author("assistant", label) when label not in [nil, ""], do: label
  defp chat_author("assistant", _label), do: "Assistant"
  defp chat_author("system", _label), do: "System"

  defp chat_avatar(_role, avatar, _label) when avatar not in [nil, ""], do: avatar
  defp chat_avatar("user", _avatar, _label), do: "U"
  defp chat_avatar("assistant", _avatar, nil), do: "AI"
  defp chat_avatar("assistant", _avatar, ""), do: "AI"
  defp chat_avatar("assistant", _avatar, label), do: initials(label, "AI")
  defp chat_avatar("system", _avatar, _label), do: "S"

  defp initials(value, fallback) when is_binary(value) do
    initials =
      value
      |> String.split(~r/\s+/, trim: true)
      |> Enum.map(&String.first/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.take(2)
      |> Enum.join()

    if initials == "", do: fallback, else: String.upcase(initials)
  end

  defp initials(_value, fallback), do: fallback

  @doc """
  Compaction marker — visual indicator that messages were compacted/summarized.
  Shows a collapsible summary of the compacted content.
  """
  attr :count, :integer, required: true
  attr :summary, :string, required: true
  attr :class, :string, default: nil

  def compaction_marker(assigns) do
    ~H"""
    <div class={["flex justify-center my-3", @class]}>
      <details class="group w-full max-w-[90%]">
        <summary class="flex items-center gap-2 cursor-pointer text-xs text-on-surface-variant hover:text-on-surface-variant py-2">
          <div class="flex-1 border-t border-outline-variant" />
          <.dm_icon name="ui:archive" class="w-4 h-4 shrink-0" />
          <span class="shrink-0">{@count} messages compacted</span>
          <.dm_icon
            name="ui:chevron-down"
            class="w-3.5 h-3.5 transition-transform group-open:rotate-180 shrink-0"
          />
          <div class="flex-1 border-t border-outline-variant" />
        </summary>
        <div class="mt-2 mx-4 p-3 rounded-lg bg-surface-container text-xs text-on-surface-variant max-h-48 overflow-y-auto whitespace-pre-wrap">
          {@summary}
        </div>
      </details>
    </div>
    """
  end

  @doc """
  Heartbeat notification card — displayed when a heartbeat runs and produces results.
  """
  attr :name, :string, required: true
  attr :timestamp, :string, default: nil
  attr :class, :string, default: nil

  slot :inner_block, required: true

  def heartbeat_card(assigns) do
    ~H"""
    <div class={["flex justify-start", @class]}>
      <div class="rounded-lg px-3 py-2 max-w-[80%] text-sm bg-secondary/10 border border-secondary/20">
        <div class="flex items-center gap-2 mb-1 text-xs text-secondary">
          <.dm_icon name="ui:activity" class="w-3.5 h-3.5" />
          <span class="font-medium">{@name}</span>
          <span :if={@timestamp} class="text-on-surface-variant">{@timestamp}</span>
        </div>
        <div class="text-on-surface whitespace-pre-wrap">
          {render_slot(@inner_block)}
        </div>
      </div>
    </div>
    """
  end

  @doc """
  Embedded Code Agent panel — shown inline in chat when an agent spawns a sub-agent.
  Displays task description, live tool calls, and completion summary.
  """
  attr :prompt, :string, required: true
  attr :status, :string, default: "running", values: ~w(running complete error)
  attr :tool_calls, :list, default: []
  attr :completion, :string, default: nil
  attr :class, :string, default: nil

  def code_agent_panel(assigns) do
    ~H"""
    <details
      class={["border border-primary/20 rounded-lg overflow-hidden text-sm", @class]}
      open={@status == "running"}
    >
      <summary class="bg-surface-container px-3 py-2 flex items-center gap-2 cursor-pointer select-none list-none">
        <.dm_icon name="ui:agent" class="w-4 h-4 text-primary shrink-0" />
        <span class="font-medium text-xs text-primary">Code Agent</span>
        <span class="flex-1 text-xs text-on-surface-variant italic truncate pl-1" title={@prompt}>
          {String.slice(@prompt, 0, 60)}{if String.length(@prompt) > 60, do: "…", else: ""}
        </span>
        <span :if={@status == "running"} class="text-xs text-on-surface-variant animate-pulse">
          Running…
        </span>
        <.dm_badge :if={@status == "complete"} variant="success" size="sm">done</.dm_badge>
        <.dm_badge :if={@status == "error"} variant="error" size="sm">failed</.dm_badge>
      </summary>
      <div class="p-3 space-y-2">
        <details :if={@tool_calls != []}>
          <summary class="text-xs cursor-pointer text-on-surface-variant hover:text-on-surface-variant select-none">
            {length(@tool_calls)} tool call{if length(@tool_calls) != 1, do: "s", else: ""}
          </summary>
          <div class="mt-2 space-y-1">
            <div :for={tc <- @tool_calls}>
              <.tool_call_display name={tc.name} status={tc.status} />
            </div>
          </div>
        </details>
        <div
          :if={@completion}
          class="text-xs text-on-surface border-t border-outline-variant pt-2 whitespace-pre-wrap"
        >
          {@completion}
        </div>
      </div>
    </details>
    """
  end

  @doc """
  Memory indicator — shows when context was recalled from a previous session or workspace.
  """
  attr :source, :string, default: "previous session"
  attr :class, :string, default: nil

  def memory_indicator(assigns) do
    ~H"""
    <div class={["flex items-center gap-1.5 text-xs text-info/70 py-1", @class]}>
      <.dm_icon name="ui:brain" class="w-3.5 h-3.5" />
      <span class="italic">Recalled from {@source}</span>
    </div>
    """
  end

  @doc """
  Tool invocation display with status indicator.
  """
  attr :name, :string, required: true
  attr :status, :string, required: true, values: ~w(pending running complete error)
  attr :class, :string, default: nil

  slot :params
  slot :result

  def tool_call_display(assigns) do
    ~H"""
    <.dm_chat_tool
      name={@name}
      status={chat_tool_status(@status)}
      open={@status in ~w(running error)}
      class={@class}
    >
      <:name_slot>
        <span class="inline-flex items-center gap-2">
          <.dm_icon name="ui:wrench" class="h-4 w-4 text-on-surface-variant" />
          <span class="font-medium">{@name}</span>
        </span>
      </:name_slot>
      <:call :if={@params != []}>
        <div class="text-xs text-on-surface-variant">
          {render_slot(@params)}
        </div>
      </:call>
      <:result :if={@result != []}>
        <div class="text-xs">
          {render_slot(@result)}
        </div>
      </:result>
    </.dm_chat_tool>
    """
  end

  defp chat_tool_status("complete"), do: "success"
  defp chat_tool_status("completed"), do: "success"
  defp chat_tool_status(status) when status in ~w(pending running success error), do: status
  defp chat_tool_status(_), do: "pending"

  @doc """
  Read-only form field with label and value display.
  """
  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :monospace, :boolean, default: false
  attr :class, :string, default: nil

  def readonly_field(assigns) do
    ~H"""
    <div class={@class}>
      <.dm_label>{@label}</.dm_label>
      <div class={[
        "bg-surface-container-high text-on-surface-variant rounded px-3 py-2 border border-outline-variant",
        if(@monospace, do: "font-mono text-sm whitespace-pre-wrap")
      ]}>
        {@value}
      </div>
    </div>
    """
  end

  @doc """
  Shared layout for settings pages with consistent left navigation.
  """
  attr :current_path, :string, required: true
  attr :class, :string, default: nil

  slot :inner_block, required: true

  def settings_layout(assigns) do
    items = general_settings_items()

    assigns =
      assign(assigns,
        general_items: items,
        general_path: active_menu_id(assigns.current_path, items)
      )

    ~H"""
    <div class={["flex h-full min-h-0 flex-col md:flex-row", @class]} data-testid="settings-layout">
      <.settings_sidebar current_path={@current_path} />
      <main class="flex-1 min-h-0 min-w-0 overflow-y-auto p-6">
        <%= if @general_path do %>
          <div class="mb-6 border-b border-outline-variant pb-4">
            <h1 class="text-3xl font-bold">Settings</h1>
          </div>
          <div class="grid min-w-0 gap-4 lg:grid-cols-[12rem_minmax(0,1fr)]">
            <nav
              aria-label="General settings navigation"
              data-testid="general-settings-nav"
              class="self-start border border-outline-variant bg-surface-container-low p-2"
            >
              <ul class="flex flex-wrap gap-1 lg:flex-col">
                <li :for={item <- @general_items}>
                  <.dm_link
                    navigate={item.to}
                    aria-current={if @general_path == item.to, do: "page"}
                    class={[
                      "flex items-center gap-2 rounded px-3 py-2 text-sm",
                      if(@general_path == item.to,
                        do: "bg-primary text-primary-content",
                        else: "text-on-surface-variant hover:bg-surface-container-high"
                      )
                    ]}
                  >
                    <.dm_icon name={item.icon} class="size-4 shrink-0" /> {item.label}
                  </.dm_link>
                </li>
              </ul>
            </nav>
            <section class="min-w-0 border border-outline-variant bg-surface-container-low p-4 md:p-6">
              {render_slot(@inner_block)}
            </section>
          </div>
        <% else %>
          {render_slot(@inner_block)}
        <% end %>
      </main>
    </div>
    """
  end

  @doc """
  Settings navigation sidebar with active state.
  """
  attr :current_path, :string, required: true
  attr :class, :string, default: nil

  def settings_sidebar(assigns) do
    items = [
      %{to: ~p"/settings", icon: "ui:settings", label: "General"},
      %{to: ~p"/settings/plugins", icon: "ui:puzzle", label: "Plugins"},
      %{to: ~p"/settings/skills", icon: "ui:book-open", label: "Skills"},
      %{to: ~p"/settings/tools", icon: "ui:tool", label: "Tools"}
    ]

    assigns =
      assigns
      |> assign(:items, items)
      |> assign(
        :active_path,
        if(active_menu_id(assigns.current_path, general_settings_items()),
          do: ~p"/settings",
          else: active_menu_id(assigns.current_path, items)
        )
      )

    ~H"""
    <nav
      class="flex shrink-0 gap-2 overflow-x-auto border-b border-outline-variant px-6 py-3 md:hidden"
      aria-label="Settings navigation"
      data-testid="settings-mobile-nav"
    >
      <.dm_link
        :for={item <- @items}
        navigate={item.to}
        aria-current={if(@active_path == item.to, do: "page")}
        class={[
          "shrink-0 rounded px-3 py-2 text-sm font-medium",
          @active_path == item.to && "bg-primary-container text-on-primary-container"
        ]}
      >
        {item.label}
      </.dm_link>
    </nav>
    <.dm_left_menu
      id="settings-sidebar"
      collapsible
      storage_key="synapsis:settings-sidebar-collapsed"
      nav_label="Settings navigation"
      collapse_label="Collapse settings navigation"
      expand_label="Expand settings navigation"
      active={@active_path}
      size="lg"
      class={[
        "app-left-menu hidden h-full border-r border-outline-variant bg-secondary py-6 text-secondary-content md:flex",
        @class
      ]}
      data-testid="settings-sidebar"
    >
      <:title>Settings</:title>
      <:menu :for={item <- @items}>
        <.dm_link
          navigate={item.to}
          aria-current={if(@active_path == item.to, do: "page")}
          title={item.label}
          class={settings_sidebar_item_class(@active_path == item.to)}
        >
          <.dm_icon name={item.icon} class="w-5 h-5 shrink-0" />
          <span data-left-menu-label>{item.label}</span>
        </.dm_link>
      </:menu>
    </.dm_left_menu>
    """
  end

  @doc """
  Bottom status bar with context, model, and session status indicators.
  """
  attr :session_status, :string, default: "idle"
  attr :has_session, :boolean, default: true
  attr :context_label, :string, default: nil
  attr :model_label, :string, default: nil
  attr :class, :string, default: nil

  def session_status_bar(assigns) do
    ~H"""
    <div class={[
      "flex items-center justify-between bg-surface-container border-t border-outline-variant px-3 py-1",
      @class
    ]}>
      <div :if={!@has_session} class="text-xs text-on-surface-variant">
        No active session
      </div>
      <div
        data-session-status-meta
        class="ml-auto flex min-w-0 items-center gap-3 text-xs text-on-surface-variant"
      >
        <span
          :if={@context_label not in [nil, ""]}
          data-session-context-size
          class="hidden font-mono tabular-nums sm:inline"
        >
          Context: {@context_label}
        </span>
        <span
          :if={@model_label not in [nil, ""]}
          data-session-model
          class="hidden max-w-48 truncate font-mono sm:inline"
          title={@model_label}
        >
          Model: {@model_label}
        </span>
        <span class={[
          "inline-block w-2 h-2 rounded-full",
          status_dot_color(@session_status)
        ]}></span>
        {@session_status}
      </div>
    </div>
    """
  end

  defp status_dot_color("idle"), do: "bg-primary"
  defp status_dot_color("streaming"), do: "bg-info animate-pulse"
  defp status_dot_color("tool_executing"), do: "bg-warning animate-pulse"
  defp status_dot_color("error"), do: "bg-error"
  defp status_dot_color(_), do: "bg-on-surface/30"

  @doc """
  Breadcrumb navigation with proper link support.

  Custom breadcrumb navigation with proper link support.
  """
  attr :class, :string, default: nil

  slot :crumb, required: true do
    attr :to, :string
  end

  def breadcrumb(assigns) do
    ~H"""
    <nav aria-label="Breadcrumb" class={["text-sm", @class]}>
      <ol class="flex items-center gap-1 text-on-surface-variant">
        <li :for={{crumb, idx} <- Enum.with_index(@crumb)} class="flex items-center gap-1">
          <.dm_icon :if={idx > 0} name="ui:chevron-right" class="w-4 h-4 text-on-surface-variant/50" />
          <.dm_link
            :if={crumb[:to]}
            navigate={crumb.to}
            class="hover:text-on-surface transition-colors"
          >
            {render_slot(crumb)}
          </.dm_link>
          <span :if={!crumb[:to]} class="text-on-surface">
            {render_slot(crumb)}
          </span>
        </li>
      </ol>
    </nav>
    """
  end

  @doc """
  Global status bar shown at the bottom of every page.

  Displays system status indicator and links to settings/agents.
  """
  def global_status_bar(assigns) do
    ~H"""
    <div class="flex items-center justify-between bg-surface-container border-t border-outline-variant px-3 py-1 shrink-0">
      <div class="flex items-center gap-3">
        <.dm_link
          navigate={~p"/agent/agents"}
          class="flex items-center gap-1.5 text-xs text-on-surface-variant hover:text-on-surface transition-colors"
        >
          <.dm_icon name="ui:agent" class="w-3.5 h-3.5" />
          <span class="max-sm:sr-only">Agents</span>
        </.dm_link>
        <.dm_link
          navigate={~p"/workspace"}
          class="flex items-center gap-1.5 text-xs text-on-surface-variant hover:text-on-surface transition-colors"
        >
          <.dm_icon name="ui:file-tree" class="w-3.5 h-3.5" />
          <span class="max-sm:sr-only">Workspace</span>
        </.dm_link>
      </div>
      <div class="flex items-center gap-3">
        <div class="flex items-center gap-1.5 text-xs text-on-surface-variant">
          <span class="inline-block w-2 h-2 rounded-full bg-primary"></span>
          <span class="hidden sm:inline">Ready</span>
        </div>
        <.dm_link
          navigate={~p"/settings"}
          class="flex items-center gap-1 text-xs text-on-surface-variant hover:text-on-surface transition-colors"
        >
          <.dm_icon name="ui:settings" class="w-3.5 h-3.5" />
          <span class="max-sm:sr-only">Settings</span>
        </.dm_link>
      </div>
    </div>
    """
  end

  defp settings_sidebar_item_class(true) do
    [
      "app-left-menu-item",
      "app-left-menu-item-active"
    ]
  end

  defp settings_sidebar_item_class(false) do
    "app-left-menu-item"
  end

  defp general_settings_items do
    [
      %{to: ~p"/settings", icon: "ui:palette", label: "Appearance"},
      %{to: ~p"/settings/session-titles", icon: "ui:heading", label: "Session titles"},
      %{to: ~p"/settings/credentials", icon: "ui:key", label: "Credentials"},
      %{to: ~p"/settings/providers", icon: "ui:cloud", label: "Providers"},
      %{to: ~p"/settings/models", icon: "ui:sliders", label: "Models"},
      %{to: ~p"/settings/memory", icon: "ui:brain", label: "Memory"}
    ]
  end

  defp active_menu_id(current_path, items) do
    items
    |> Enum.map(& &1.to)
    |> Enum.filter(&settings_path_active?(current_path, &1))
    |> Enum.max_by(&String.length/1, fn -> nil end)
  end

  defp settings_path_active?(current_path, "/settings"), do: current_path == "/settings"

  defp settings_path_active?(current_path, "/settings/plugins") do
    current_path in ["/settings/plugins", "/settings/marketplaces"] or
      String.starts_with?(current_path, "/settings/plugins/")
  end

  defp settings_path_active?(current_path, path) do
    current_path == path or String.starts_with?(current_path, path <> "/")
  end

  @doc """
  Renders a message's parts, dispatching to the appropriate sub-component per part type.
  """
  attr :message, :map, required: true
  attr :assistant_label, :string, default: nil
  attr :assistant_avatar, :string, default: nil
  attr :can_regenerate, :boolean, default: false
  attr :class, :string, default: nil

  def message_parts(assigns) do
    assigns =
      assigns
      |> assign(:message_label, message_label(assigns.message, assigns.assistant_label))
      |> assign(:message_avatar, message_avatar(assigns.message, assigns.assistant_avatar))
      |> assign(:message_time, message_time(assigns.message))
      |> assign(:message_status, message_status(assigns.message))

    ~H"""
    <div :for={part <- @message.parts || []} class={@class}>
      <%= case part do %>
        <% %Synapsis.Part.Text{content: content} -> %>
          <%= cond do %>
            <% @message.role == "system" and compaction_summary?(content) -> %>
              <% {count, summary} = parse_compaction(content) %>
              <.compaction_marker count={count} summary={summary} />
            <% @message.role == "system" and memory_recall?(content) -> %>
              <.memory_indicator source={detect_memory_source(content)} />
              <.chat_bubble role="system" time={@message_time} status={@message_status}>
                <.dm_markdown content={content} theme="auto" />
              </.chat_bubble>
            <% true -> %>
              <.chat_bubble
                role={@message.role}
                label={@message_label}
                avatar={@message_avatar}
                time={@message_time}
                status={@message_status}
              >
                <.dm_markdown content={content} theme="auto" />
              </.chat_bubble>
          <% end %>
        <% %Synapsis.Part.Reasoning{content: content} -> %>
          <.reasoning_block content={content} />
        <% %Synapsis.Part.ToolUse{tool: tool, tool_use_id: _id, input: input, status: status} -> %>
          <.tool_call_display name={tool} status={to_string(status)}>
            <:params>
              <pre class="max-h-32 overflow-y-auto">{Formata.JSON.encode!(input || %{}, pretty: true)}</pre>
            </:params>
          </.tool_call_display>
        <% %Synapsis.Part.ToolResult{content: content, is_error: is_error} -> %>
          <div class={[
            "text-xs border rounded-lg p-2 max-h-64 overflow-y-auto",
            if(is_error,
              do: "border-error/30 bg-error/5",
              else: "border-outline-variant bg-surface-container"
            )
          ]}>
            <pre class="whitespace-pre-wrap">{content}</pre>
          </div>
        <% %Synapsis.Part.File{path: path, content: content} -> %>
          <div class="border border-outline-variant rounded-lg p-2 text-xs">
            <div class="flex items-center gap-1 mb-1 text-on-surface-variant">
              <.dm_icon name="ui:file-text" class="w-3.5 h-3.5" />
              <span class="font-mono">{path}</span>
            </div>
            <pre class="whitespace-pre-wrap max-h-64 overflow-y-auto">{content}</pre>
          </div>
        <% %Synapsis.Part.Image{media_type: media_type, data: data} -> %>
          <.chat_bubble
            role={@message.role}
            label={@message_label}
            avatar={@message_avatar}
            time={@message_time}
            status={@message_status}
          >
            <img
              src={"data:#{media_type};base64,#{data}"}
              alt="Attached image"
              loading="lazy"
              decoding="async"
              class="block max-h-96 max-w-full rounded-lg border border-outline-variant object-contain"
            />
          </.chat_bubble>
        <% _ -> %>
          <div></div>
      <% end %>
    </div>

    <div
      :if={@message.role == "assistant" and @can_regenerate}
      class="flex justify-start pl-1 -mt-2"
    >
      <.dm_btn
        variant="ghost"
        size="xs"
        phx-click="regenerate"
        phx-value-id={@message.id}
        class="gap-1 text-on-surface-variant/60 hover:text-on-surface-variant"
      >
        <.dm_icon name="ui:refresh" class="w-3.5 h-3.5" /> Regenerate
      </.dm_btn>
    </div>
    """
  end

  defp message_label(%{role: "assistant"}, assistant_label), do: assistant_label
  defp message_label(_message, _assistant_label), do: nil

  defp message_avatar(%{role: "assistant"}, assistant_avatar), do: assistant_avatar
  defp message_avatar(_message, _assistant_avatar), do: nil

  defp message_time(%{inserted_at: %DateTime{} = inserted_at}) do
    Calendar.strftime(inserted_at, "%H:%M:%S")
  end

  defp message_time(%{inserted_at: %NaiveDateTime{} = inserted_at}) do
    Calendar.strftime(inserted_at, "%H:%M:%S")
  end

  defp message_time(_message), do: nil

  defp message_status(%{role: "user", token_count: count}) when is_integer(count) and count > 0 do
    "in: #{count}"
  end

  defp message_status(%{role: "assistant", token_count: count})
       when is_integer(count) and count > 0 do
    "out: #{count}"
  end

  defp message_status(%{token_count: count}) when is_integer(count) and count > 0 do
    "#{count} tokens"
  end

  defp message_status(_message), do: nil

  @doc """
  Collapsible reasoning/thinking trace block.
  """
  attr :content, :string, required: true
  attr :collapsed, :boolean, default: true
  attr :class, :string, default: nil

  def reasoning_block(assigns) do
    ~H"""
    <.dm_chat_reasoning summary="Thinking" open={!@collapsed} class={@class}>
      <:summary_slot>
        <span class="inline-flex items-center gap-2 text-xs text-on-surface-variant">
          <.dm_icon name="ui:brain" class="h-4 w-4" /> Thinking
        </span>
      </:summary_slot>
      <div class="max-h-48 overflow-y-auto whitespace-pre-wrap text-xs leading-relaxed text-on-surface-variant">
        {@content}
      </div>
    </.dm_chat_reasoning>
    """
  end

  @doc """
  Inline permission approval card for tool use requests.
  """
  attr :tool, :string, required: true
  attr :tool_use_id, :string, required: true
  attr :input, :map, default: %{}
  attr :level, :string, default: "write"
  attr :class, :string, default: nil

  def permission_card(assigns) do
    ~H"""
    <.dm_card variant="bordered" class={["border-warning/50", @class]}>
      <div class="flex items-start gap-3">
        <%!-- TODO(upstream): duskmoon-dev/duskmoon-web#18
        WORKAROUND(upstream): duskmoon-dev/duskmoon-web#18 Use ui:shield-alert when published. --%>
        <.dm_icon name="ui:shield" class="w-5 h-5 text-warning shrink-0 mt-0.5" />
        <div class="flex-1 min-w-0">
          <div class="flex items-center gap-2 mb-1">
            <span class="font-medium text-sm">{@tool}</span>
            <.dm_badge variant="warning" size="sm">{@level}</.dm_badge>
          </div>
          <pre class="text-xs text-on-surface-variant max-h-24 overflow-y-auto mb-2">{Formata.JSON.encode!(@input || %{}, pretty: true)}</pre>
          <div class="flex gap-2">
            <.dm_btn
              variant="primary"
              size="xs"
              phx-click="approve_tool"
              phx-value-tool-use-id={@tool_use_id}
            >
              Approve
            </.dm_btn>
            <.dm_btn
              variant="ghost"
              size="xs"
              phx-click="deny_tool"
              phx-value-tool-use-id={@tool_use_id}
            >
              Deny
            </.dm_btn>
          </div>
        </div>
      </div>
    </.dm_card>
    """
  end

  @doc """
  Pulsing streaming indicator shown while the assistant is generating.
  """
  attr :class, :string, default: nil

  def streaming_indicator(assigns) do
    ~H"""
    <div class={["flex items-center gap-2 text-xs text-on-surface-variant", @class]}>
      <.dm_chat_typing />
      <span>Generating...</span>
    </div>
    """
  end

  @doc """
  Prominent agent working indicator shown above the chat input area.

  Displays animated bouncing dots, "Agent is working..." text,
  and a Stop button to cancel the current operation.
  """
  attr :status, :string, required: true
  attr :on_cancel, :string, default: "cancel_stream"
  attr :class, :string, default: nil

  def agent_working_indicator(assigns) do
    ~H"""
    <div class={[
      "flex items-center justify-between px-4 py-2 border-b border-outline-variant bg-surface-container",
      @class
    ]}>
      <div class="flex items-center gap-2.5">
        <span class="inline-flex items-center gap-1" aria-hidden="true">
          <span class="agent-dot agent-dot-1 inline-block w-2 h-2 rounded-full bg-primary"></span>
          <span class="agent-dot agent-dot-2 inline-block w-2 h-2 rounded-full bg-primary"></span>
          <span class="agent-dot agent-dot-3 inline-block w-2 h-2 rounded-full bg-primary"></span>
        </span>
        <span class="text-sm text-on-surface-variant font-medium">
          <%= if @status == "tool_executing" do %>
            Agent is executing tools…
          <% else %>
            Agent is working…
          <% end %>
        </span>
      </div>
      <.dm_btn
        variant="ghost"
        size="xs"
        phx-click={@on_cancel}
        class="text-error hover:bg-error/10"
      >
        <.dm_icon name="ui:stop" class="w-4 h-4" />
        <span>Stop</span>
      </.dm_btn>
    </div>
    """
  end

  @doc """
  Session sidebar row with a separate action menu.
  """
  attr :session, :map, required: true
  attr :active, :boolean, default: false
  attr :manageable, :boolean, default: true
  attr :archived, :boolean, default: false

  def session_list_item(assigns) do
    title =
      if assigns.session.title in [nil, ""], do: "Untitled session", else: assigns.session.title

    assigns = assign(assigns, title: title, menu_id: "session-actions-#{assigns.session.id}")

    ~H"""
    <div data-session-row={@session.id} class="flex items-center gap-0.5">
      <button
        type="button"
        phx-click="switch_session"
        phx-value-id={@session.id}
        aria-current={if @active, do: "page"}
        title={@title}
        class={[
          "flex h-8 min-w-0 flex-1 cursor-pointer items-center gap-2.5 px-3 text-left text-sm",
          "focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-primary",
          if(@active,
            do: "bg-inverse-surface/85 font-semibold text-inverse-on-surface",
            else: "text-on-surface hover:bg-surface-container-high"
          )
        ]}
      >
        <.dm_icon name="ui:chat" class="size-4 shrink-0 opacity-75" />
        <span class="min-w-0 flex-1 truncate">{@title}</span>
        <span class="shrink-0 font-mono text-xs opacity-75" aria-hidden="true">
          {String.slice(@session.id, 0, 8)}
        </span>
      </button>
      <button
        :if={@manageable}
        id={"#{@menu_id}-trigger"}
        type="button"
        popovertarget={@menu_id}
        aria-haspopup="menu"
        aria-controls={@menu_id}
        aria-label={"Actions for #{@title}, #{String.slice(@session.id, 0, 8)}"}
        class="inline-flex size-8 shrink-0 cursor-pointer items-center justify-center rounded-md text-on-surface-variant hover:bg-surface-container-high hover:text-on-surface focus-visible:outline-2 focus-visible:outline-primary"
      >
        <.dm_icon name="ui:more-vertical" class="size-5" />
      </button>
      <.dm_menu
        :if={@manageable}
        id={@menu_id}
        anchor={"##{@menu_id}-trigger"}
        label={"Actions for #{@title}"}
        class="session-actions-menu"
      >
        <.dm_menu_item icon="ui:edit" phx-click="edit_session_title" phx-value-id={@session.id}>
          Rename
        </.dm_menu_item>
        <.dm_menu_item icon="ui:git-branch" phx-click="fork_session" phx-value-id={@session.id}>
          Fork
        </.dm_menu_item>
        <.dm_menu_item
          icon={if @archived, do: "ui:archive-restore", else: "ui:archive"}
          phx-click={if @archived, do: "restore_session", else: "archive_session"}
          phx-value-id={@session.id}
        >
          {if @archived, do: "Restore", else: "Archive"}
        </.dm_menu_item>
        <.dm_menu_item
          icon="ui:trash"
          phx-click="confirm_delete_session"
          phx-value-id={@session.id}
        >
          Delete
        </.dm_menu_item>
      </.dm_menu>
    </div>
    """
  end
end
