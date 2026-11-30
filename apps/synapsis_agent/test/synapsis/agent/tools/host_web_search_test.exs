defmodule Synapsis.Agent.Tools.HostWebSearchTest do
  use ExUnit.Case, async: false

  alias Backplane.AgentRuntime.Codex.Session
  alias Synapsis.Agent.TestSupport.SessionHarness
  alias Synapsis.Agent.Tools.Web.Search
  alias Synapsis.{BuiltInTools, Credentials}

  @tool "synapsis::web_search"

  test "two sessions use the hosted Ollama API and the same credential reference without agent configuration" do
    {:ok, credential} =
      Credentials.create(%{name: Ecto.UUID.generate(), key: "hosted-fixture-key"})

    on_exit(fn -> Credentials.delete(credential.id) end)
    SessionHarness.set_host_search!(%{})
    settings = %{"web_search" => %{"provider" => "ollama", "credential_id" => credential.id}}
    assert {:ok, _} = BuiltInTools.save(settings, BuiltInTools.get())

    for agent <- ["first", "second"] do
      {:ok, session} = Session.start_link(owner_pid: self())

      authority = %{
        caller: agent,
        run_id: Ecto.UUID.generate(),
        grants: [@tool],
        tool_revision: 1,
        tool_revisions: %{@tool => 1}
      }

      {:ok, binding} = Session.bind(session, authority)
      identity = %{run_id: authority.run_id, session_id: agent}

      assert {:ok, [bundle]} =
               Search.bundles(%{agent: %{name: agent}}, identity, authority, [@tool], binding)

      descriptor = bundle.registry.tools[@tool]
      assert descriptor.backend == Search
      assert descriptor.backend_context.config.credential_id == credential.id
      assert descriptor.backend_context.config.base_url == "https://ollama.com"
      assert descriptor.backend_context.config.mode == "cloud"
      refute inspect(descriptor.backend_context) =~ "hosted-fixture-key"
      assert {:ok, _} = Session.close(session)
      GenServer.stop(session)
    end
  end
end
