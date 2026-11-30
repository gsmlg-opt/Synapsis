defmodule SynapsisWeb.SkillComponents do
  @moduledoc false
  use SynapsisWeb, :html

  attr :selected_ids, :any, required: true
  attr :skills, :list, required: true
  attr :visible_count, :integer, required: true
  slot :name, required: true

  def skills_table(assigns) do
    selected_ids = MapSet.intersection(assigns.selected_ids, MapSet.new(assigns.skills, & &1.id))

    assigns =
      assign(assigns, selected_ids: selected_ids, selected_count: MapSet.size(selected_ids))

    ~H"""
    <div :if={@selected_count > 0} class="mb-3 flex flex-wrap items-center gap-3">
      <span class="text-sm" role="status">{@selected_count} selected</span>
      <.dm_btn
        type="button"
        size="sm"
        phx-click="bulk_skill_status"
        phx-value-enabled="true"
      >
        Enable selected
      </.dm_btn>
      <.dm_btn
        type="button"
        size="sm"
        phx-click="bulk_skill_status"
        phx-value-enabled="false"
      >
        Disable selected
      </.dm_btn>
    </div>
    <div class="w-full min-w-0 overflow-x-auto">
      <.dm_table
        id="skills-table"
        data={Enum.take(@skills, @visible_count)}
        aria-label="Skills"
        class="min-w-0 [&>thead]:table-header-group"
        hover
      >
        <:col :let={skill} label="Select" header={selection_header(assigns)}>
          <.dm_checkbox
            name="select_skill"
            hidden_input={false}
            aria-label={"Select #{skill.name}"}
            checked={MapSet.member?(@selected_ids, skill.id)}
            phx-click="toggle_skill_selection"
            phx-value-id={skill.id}
          />
        </:col>
        <:col :let={skill} label="Name" class="wrap-anywhere">
          {render_slot(@name, skill)}
          <.dm_badge :if={skill.is_builtin} variant="warning" size="sm">Built-in</.dm_badge>
          <.dm_badge
            :if={skill.manual_only?}
            variant="info"
            size="sm"
            outline
            title="disable-model-invocation: true"
          >
            disable-model-invocation: true
          </.dm_badge>
        </:col>
        <:col :let={skill} label="Description" class="w-64">
          <.dm_popover
            :if={skill.description}
            id={"skill-description-#{skill.id}"}
            class="max-w-[min(20rem,calc(100dvw-2rem))]"
          >
            <:trigger :let={trigger_attrs}>
              <button
                type="button"
                class="block w-64 cursor-pointer truncate text-left hover:underline"
                aria-label={"Read description for #{skill.name}"}
                {trigger_attrs}
              >
                {skill.description}
              </button>
            </:trigger>
            <p class="max-h-60 overflow-y-auto whitespace-pre-wrap break-words">
              {skill.description}
            </p>
          </.dm_popover>
        </:col>
        <:col :let={skill} label="Source" class="wrap-anywhere">
          {skill.source_name}
        </:col>
        <:col :let={skill} label="Scope">
          <.dm_badge variant="secondary" size="sm">{skill.scope}</.dm_badge>
        </:col>
        <:col :let={skill} label="Status">
          <.dm_badge variant={if skill.enabled, do: "success", else: "neutral"} size="sm">
            {if skill.enabled, do: "Enabled", else: "Disabled"}
          </.dm_badge>
        </:col>
        <:col :let={skill} label="Actions">
          <% action = if skill.enabled, do: "Disable", else: "Enable" %>
          <.dm_tooltip :let={attrs} id={"skill-status-#{skill.id}"} content={action} position="bottom">
            <.dm_btn
              {attrs}
              id={"skill-status-action-#{skill.id}"}
              type="button"
              variant="ghost"
              shape="circle"
              size="sm"
              phx-click="set_skill_enabled"
              phx-value-id={skill.id}
              phx-value-enabled={to_string(!skill.enabled)}
              aria-label={"#{action} #{skill.name}"}
            >
              <.dm_mdi name={if skill.enabled, do: "pause", else: "play"} class="w-4 h-4" />
            </.dm_btn>
          </.dm_tooltip>
        </:col>
      </.dm_table>
    </div>
    <div
      :if={@visible_count < length(@skills)}
      id="skills-load-more"
      phx-viewport-bottom="show_more_skills"
      class="mt-3 flex justify-center"
    >
      <.dm_btn
        id={"skills-more-after-#{@visible_count}"}
        type="button"
        size="sm"
        phx-click="show_more_skills"
      >
        Show more skills ({@visible_count} of {length(@skills)})
      </.dm_btn>
    </div>
    <p :if={@skills == []} class="py-8 text-center text-on-surface-variant">No skills</p>
    """
  end

  defp selection_header(assigns) do
    assigns =
      assign(assigns,
        all_selected?: assigns.skills != [] and assigns.selected_count == length(assigns.skills),
        partially_selected?:
          assigns.selected_count > 0 and assigns.selected_count < length(assigns.skills)
      )

    ~H"""
    <input
      id="skills-select-all"
      type="checkbox"
      class="checkbox"
      aria-label="Select all skills"
      aria-checked={if @partially_selected?, do: "mixed", else: to_string(@all_selected?)}
      checked={@all_selected?}
      disabled={@skills == []}
      phx-hook="SkillTableSelection"
      phx-click="toggle_all_skills"
    />
    """
  end
end
