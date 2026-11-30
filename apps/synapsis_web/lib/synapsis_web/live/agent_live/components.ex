defmodule SynapsisWeb.AgentLive.Components do
  @moduledoc "Shared Agent module layout components."
  use SynapsisWeb, :html

  attr :src, :string, default: nil
  attr :class, :any, required: true
  attr :rest, :global

  def agent_portrait(assigns) do
    ~H"""
    <img
      src={agent_portrait_src(@src)}
      alt=""
      class={["shrink-0 rounded-full object-cover", @class]}
      data-agent-portrait
      {@rest}
    />
    """
  end

  def agent_portrait_src(src) when src in [nil, ""], do: ~p"/images/default-agent-portrait.webp"
  def agent_portrait_src(src), do: src

  slot :inner_block, required: true

  def agent_shell(assigns) do
    ~H"""
    <div class="min-h-full min-w-0 p-4 sm:p-6" data-testid="agent-layout">
      {render_slot(@inner_block)}
    </div>
    """
  end
end
