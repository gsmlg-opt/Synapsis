defmodule SynapsisServer.RedirectController do
  use SynapsisServer, :controller

  def agent(conn, _params) do
    redirect(conn, to: "/agent/agents")
  end

  def toolsets(conn, _params), do: redirect(conn, to: ~p"/agent/toolsets")
  def new_toolset(conn, _params), do: redirect(conn, to: ~p"/agent/toolsets/new")
  def edit_toolset(conn, %{"id" => id}), do: redirect(conn, to: ~p"/agent/toolsets/#{id}/edit")

  def skills(conn, _params), do: redirect(conn, to: ~p"/settings/skills")
  def skill(conn, %{"id" => id}), do: redirect(conn, to: ~p"/settings/skills/#{id}")

  def memory_records(conn, _params), do: redirect(conn, to: ~p"/settings/memory/records")
  def new_memory_record(conn, _params), do: redirect(conn, to: ~p"/settings/memory/records/new")

  def memory_record(conn, %{"id" => id}),
    do: redirect(conn, to: ~p"/settings/memory/records/#{id}")
end
