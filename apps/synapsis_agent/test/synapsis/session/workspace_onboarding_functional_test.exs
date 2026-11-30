defmodule Synapsis.Session.WorkspaceOnboardingFunctionalTest do
  use ExUnit.Case, async: false

  alias Synapsis.Agent.TestSupport.SessionHarness
  alias Synapsis.Agent.WorkspaceFiles
  alias Synapsis.Session.InputContext

  @moduletag :functional
  @moduletag :tmp_dir

  test "a private conversation can save an agreed preference, retire the guide, and use the result",
       %{tmp_dir: root} do
    preference = "Call me Finch."

    harness =
      SessionHarness.setup_session!(
        tmp_dir: root,
        session_config: %{"interactive" => true},
        scenario: :multi_turn_tool_result,
        tool_name: "exec_command",
        tool_args: %{
          "cmd" => "printf '\\nCall me Finch.\\n' >> USER.md && rm BOOTSTRAP.md",
          "login" => false,
          "yield_time_ms" => 1000
        }
      )

    on_exit(fn -> SessionHarness.cleanup!(harness) end)
    id = harness.session.id
    SessionHarness.subscribe!(id)
    SessionHarness.ensure_running!(id)
    assert {:ok, guide} = WorkspaceFiles.read_bootstrap(root)

    send_operator_message(id, "#{preference} Save this preference and finish setup.")
    assert_receive {:run_event, %{type: "session.completed"}}, 15_000
    assert {:ok, :complete} = WorkspaceFiles.onboarding_status(root)
    assert {:ok, saved} = WorkspaceFiles.read(root, "USER.md")
    assert saved =~ preference
    assert [first, _tool_result] = Agent.get(harness.counter, & &1.provider_requests)
    assert first["instructions"] =~ guide

    assert {:ok, []} = WorkspaceFiles.initialize(root)
    send_operator_message(id, "What should you call me?")
    assert_receive {:run_event, %{type: "session.completed"}}, 15_000
    last = Agent.get(harness.counter, &List.last(&1.provider_requests))
    assert last["instructions"] =~ preference
    refute last["instructions"] =~ guide
    assert {:error, :not_found} = WorkspaceFiles.read_bootstrap(root)
  end

  defp send_operator_message(id, message) do
    {:ok, context} =
      InputContext.capture_operator(id, %{requester_id: "setup-test", origin: "liveview"})

    assert :ok = Synapsis.Sessions.send_message(id, message, [], context)
  end
end
