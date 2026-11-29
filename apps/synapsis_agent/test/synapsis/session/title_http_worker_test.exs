defmodule Synapsis.Session.TitleHTTPWorkerTest do
  use ExUnit.Case, async: false
  alias Synapsis.Agent.TestSupport.SessionHarness
  alias Synapsis.Provider.{TitleClient, TestSupport.ResponsesFixture}
  alias Synapsis.Session.{Store, Worker}
  @moduletag :tmp_dir

  test "committed user input titles the session while main HTTP stream stays open", %{
    tmp_dir: tmp_dir
  } do
    owner = self()
    title_server = Gaoxy.Test.open()
    local_root = String.trim_trailing(Gaoxy.Test.url(title_server), "/")
    title_root = System.get_env("BACKPLANE_TITLE_TEST_URL") || local_root

    if title_root == local_root do
      Gaoxy.Test.expect_once(title_server, "POST", "/api/llm/titles", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        request = Formata.JSON.decode!(raw)
        assert request["input"] == "Repair session export after restart"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Formata.JSON.encode!(%{
            title: "Repair session export",
            generation_id: request["generation_id"],
            request_id: "title-http-worker",
            policy_version: "v1"
          })
        )
      end)
    end

    {:ok, title_provider} =
      Synapsis.Providers.create(%{
        name: "worker-title-#{System.unique_integer([:positive])}",
        preset: "backplane",
        type: "openai",
        base_url: title_root <> "/v1"
      })

    :ok = TitleClient.configure(%{"enabled" => true, "provider_id" => title_provider.id})

    harness =
      SessionHarness.setup_session!(
        tmp_dir: tmp_dir,
        install_provider?: false,
        session_config: %{"subagents" => false, "memory_context" => false}
      )

    on_exit(fn ->
      SessionHarness.cleanup!(harness)
      Synapsis.Config.Store.delete(:title_service, "session-titles")
      Synapsis.Providers.delete(title_provider.id)
    end)

    SessionHarness.subscribe!(harness.session.id)

    Gaoxy.Test.expect_once(harness.provider.fixture, "POST", "/v1/responses", fn conn ->
      {:ok, _, conn} = Plug.Conn.read_body(conn)

      conn =
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_chunked(200)

      {:ok, conn} =
        Plug.Conn.chunk(
          conn,
          "data: " <>
            Formata.JSON.encode!(ResponsesFixture.text_delta("Reply is streaming")) <> "\n\n"
        )

      send(owner, {:main_stream_open, self()})

      receive do
        :complete_main_stream -> ResponsesFixture.send_sse(conn, [ResponsesFixture.completed()])
      after
        10_000 -> raise "main stream was never released"
      end
    end)

    assert :ok = Worker.send_message(harness.session.id, "Repair session export after restart")
    assert_receive {:main_stream_open, main_http}, 10_000

    assert_receive {"session_title_updated",
                    %{title: "Repair session export", title_source: "auto"}},
                   10_000

    assert Worker.get_status(harness.session.id) == :running
    assert {:ok, session} = Synapsis.Sessions.get(harness.session.id)
    assert session.title == "Repair session export"
    assert [%{role: "user"}] = session.messages
    send(main_http, :complete_main_stream)
    assert_receive {:run_event, %{type: "session.completed"}}, 10_000
    assert {:ok, turns} = Store.list_turns(harness.session.id)
    assert Enum.count(turns, &(&1.role == "user")) == 1
    refute Enum.any?(turns, &Map.has_key?(&1, :generation_id))
  end

  test "unnamed forks have a fresh provisional claim and explicit or inherited titles are protected",
       %{tmp_dir: tmp_dir} do
    harness =
      SessionHarness.setup_session!(
        tmp_dir: tmp_dir,
        install_provider?: false,
        session_config: %{"subagents" => false, "memory_context" => false}
      )

    on_exit(fn -> SessionHarness.cleanup!(harness) end)
    id = harness.session.id
    event_id = Ecto.UUID.generate()

    :ok =
      Store.commit_turn(
        id,
        0,
        %{id: event_id, role: "user", parts: []},
        Synapsis.Session.to_meta(harness.session)
      )

    {:ok, parent_claim} = Synapsis.Session.Titles.claim(id, %{event_id: event_id, turn_index: 0})
    assert {:ok, branch} = Synapsis.Sessions.fork(id)
    on_exit(fn -> Synapsis.Sessions.delete(branch.id) end)
    SessionHarness.await_waiting!(branch.id)
    assert branch.title == nil
    assert branch.title_source == "provisional"

    assert {:ok,
            %{
              value: %{
                auto_attempted: false,
                generation: %{status: "idle"},
                incarnation: incarnation
              }
            }} = Synapsis.Session.TitleStore.snapshot(branch.id)

    assert incarnation != parent_claim.incarnation
    assert {:ok, explicit} = Synapsis.Sessions.fork(id, title: "Chosen branch")
    on_exit(fn -> Synapsis.Sessions.delete(explicit.id) end)
    assert explicit.title == "Chosen branch"
    assert explicit.title_source == "manual"
    assert {:ok, _} = Synapsis.Sessions.update_title(id, "Named parent")
    assert {:ok, inherited} = Synapsis.Sessions.fork(id)
    on_exit(fn -> Synapsis.Sessions.delete(inherited.id) end)
    assert inherited.title == "Fork of Named parent"
    assert inherited.title_source == "manual"
  end
end
