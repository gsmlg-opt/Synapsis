defmodule SynapsisWeb.SkillComponents do
  @moduledoc false
  use SynapsisWeb, :html

  attr :skills, :list, required: true
  slot :name, required: true

  def skills_table(assigns) do
    ~H"""
    <div class="w-full min-w-0 overflow-x-auto">
      <.data_grid
        id="skills-table"
        label="Skills"
        data={@skills}
        row_id={& &1.id}
        page_size={30}
        selection_event="select_skills"
      >
        <:col :let={skill} label="Name" class="wrap-anywhere">
          {render_slot(@name, skill)}
          <.dm_badge :if={skill.is_builtin} variant="warning" size="sm">Built-in</.dm_badge>
        </:col>
        <:col
          :let={skill}
          label="disable-model-invocation"
          width={210}
          value_type="boolean"
          search_value={&to_string(&1.manual_only? == true)}
        >
          <.dm_badge
            :if={skill.manual_only?}
            variant="info"
            size="sm"
            outline
            title="disable-model-invocation: true"
          >
            true
          </.dm_badge>
          <span :if={!skill.manual_only?} class="text-on-surface-variant">false</span>
        </:col>
        <:col :let={skill} label="Description" width={280} search_value={& &1.description}>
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
        <:col
          :let={skill}
          label="Source"
          class="wrap-anywhere"
          value_type="enum"
          filter_options={@skills |> Enum.map(& &1.source_name) |> Enum.uniq() |> Enum.sort()}
        >
          {skill.source_name}
        </:col>
        <:col
          :let={skill}
          label="Scope"
          value_type="enum"
          filter_options={@skills |> Enum.map(& &1.scope) |> Enum.uniq() |> Enum.sort()}
        >
          <.dm_badge variant="secondary" size="sm">{skill.scope}</.dm_badge>
        </:col>
        <:col :let={skill} label="Status" value_type="enum" filter_options={["Enabled", "Disabled"]}>
          <.dm_badge variant={if skill.enabled, do: "success", else: "neutral"} size="sm">
            {if skill.enabled, do: "Enabled", else: "Disabled"}
          </.dm_badge>
        </:col>
        <:col :let={skill} label="Actions" searchable={false}>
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
              <.dm_icon name={if skill.enabled, do: "ui:disable", else: "ui:enable"} class="w-4 h-4" />
            </.dm_btn>
          </.dm_tooltip>
        </:col>
      </.data_grid>
    </div>
    """
  end
end
