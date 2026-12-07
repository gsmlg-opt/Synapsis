defmodule Synapsis.Voice.LiveHostRedialTest do
  use ExUnit.Case, async: false

  alias Synapsis.{AgentConfigs, Message, Part, Sessions, VoiceSession}
  alias Synapsis.Provider.{Realtime.Connection, Registry}
  alias Synapsis.Voice.History

  @moduletag :tmp_dir
  @wait 6_000

  defmodule Wire do
    @behaviour WebSock

    def init({_owner, %{instance: instance, request_id: id}} = state) do
      :ok = Gaoxy.Test.Instance.establish(instance, id, self())
      {:ok, state}
    end

    def handle_in({frame, opcode: :text}, {owner, _} = state) do
      send(owner, {:voice_wire, self(), JSON.decode!(frame)})
      {:ok, state}
    end

    def handle_info(:disconnect, state), do: {:stop, :normal, {1000, "fixture disconnect"}, state}
    def handle_info(_, state), do: {:ok, state}
    def gaoxy_close(_, state), do: {:ok, state}

    def terminate(reason, {_owner, %{instance: instance, request_id: id}}) do
      Gaoxy.Test.Instance.event(instance, id, %{type: :websocket_closed, reason: reason})
    end
  end

  test "an active device retries Backplane and the next explicit call uses Live on its fixed session",
       %{tmp_dir: dir} do
    fixture = Gaoxy.Test.open()
    owner = self()
    tag = System.unique_integer([:positive])
    gateway = "redial-gateway-#{tag}"
    live = "redial-openai-#{tag}"
    config = %{type: "openai_responses", api_key: "old-key", base_url: Gaoxy.Test.url(fixture)}
    Registry.register(gateway, config)
    Registry.register(live, %{config | base_url: "https://api.openai.com/v1", api_key: "new-key"})

    {:ok, agent} =
      AgentConfigs.create(%{
        name: "redial-device-#{tag}",
        kind: :host_voice,
        provider: gateway,
        voice_model: "openai/gpt-realtime",
        voice: "cedar",
        tools: [],
        tool_contract_version: 1,
        config: %{"workspace_path" => dir}
      })

    id = agent.id
    assert {:ok, %{id: ^id}} = Sessions.create(agent.name)

    on_exit(fn ->
      VoiceSession.stop(id)
      VoiceSession.delete(id)
      Synapsis.Session.Store.delete_session(id)
      AgentConfigs.delete(agent)
      Registry.unregister(gateway)
      Registry.unregister(live)
    end)

    seed_backplane_history(id)
    history = Sessions.get_messages(id)
    assert length(history) == 3

    # Withhold the media-ready server event, as in the device restoration tests.
    # The complete upstream handshake is observable without opening a microphone.
    Gaoxy.Test.expect(
      fixture,
      "GET",
      "/v1/realtime",
      fn conn ->
        assert Plug.Conn.fetch_query_params(conn).query_params == %{
                 "model" => "openai/gpt-realtime"
               }

        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer old-key"]
        WebSockAdapter.upgrade(conn, Wire, {owner, conn.private.gaoxy_test}, timeout: 60_000)
      end,
      times: 2
    )

    Gaoxy.Test.expect_once(fixture, "GET", "/v1/live/sessions", fn conn ->
      assert conn.query_string == ""
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer new-key"]
      WebSockAdapter.upgrade(conn, Wire, {owner, conn.private.gaoxy_test}, timeout: 60_000)
    end)

    open_live = fn %{websocket_url: "wss://api.openai.com/v1/live/sessions"} = connection ->
      url =
        Gaoxy.Test.url(fixture)
        |> String.trim_trailing("/")
        |> String.replace_prefix("http:", "ws:")

      Connection.open(%{connection | websocket_url: url <> "/v1/live/sessions"})
    end

    {:ok, _} =
      DynamicSupervisor.start_child(
        Synapsis.Voice.Supervisor,
        {VoiceSession, session_id: id, open_live_socket: open_live}
      )

    assert {:ok, %{device_call: true, protocol: "backplane_realtime"}} = VoiceSession.start(id)
    assert_receive {:voice_wire, first, first_request}, @wait

    assert %{
             "type" => "session.update",
             "session" => %{"audio" => %{"output" => %{"voice" => "cedar"}}}
           } = first_request

    assert {:ok, %{id: ^id}} =
             AgentConfigs.update(agent, %{
               voice_api: "openai_live",
               provider: live,
               voice_model: "gpt-live-1.1",
               voice: "marin"
             })

    send(first, :disconnect)
    assert_receive {:voice_wire, retry, retry_request}, @wait
    assert retry != first
    assert retry_request == first_request
    assert {:ok, %{device_call: true, protocol: "backplane_realtime"}} = VoiceSession.status(id)

    assert :ok = VoiceSession.stop(id)
    assert {:ok, %{device_call: false, phase: :offline}} = VoiceSession.status(id)
    assert {:ok, %{id: ^id}} = Sessions.create(agent.name)
    assert {:ok, %{device_call: true, protocol: "openai_live"}} = VoiceSession.start(id)
    assert_receive {:voice_wire, _live_socket, live_request}, @wait
    assert %{"type" => "session.start", "session" => settings} = live_request
    assert settings["model"] == "gpt-live-1.1"
    assert settings["audio"]["output"]["voice"] == "marin"

    assert [
             %{
               "role" => "user",
               "content" => [%{"type" => "input_text", "text" => "Previous microphone input"}]
             },
             %{
               "role" => "assistant",
               "content" => [%{"type" => "output_text", "text" => "Previous confirmed playback"}]
             }
           ] = settings["input"]

    assert Sessions.get_messages(id) == history
  end

  defp seed_backplane_history(id) do
    generation = "previous-connection"
    input = %Part.CommittedAudio{item_id: "mic", connection_generation: generation}

    played = %Part.SpokenAudio{
      item_id: "played",
      response_id: "previous-reply",
      content_index: 0,
      connection_generation: generation,
      text: "Previous confirmed playback"
    }

    interrupted = %{played | item_id: "interrupted", text: "Unconfirmed audio"}

    messages =
      for {role, part} <- [{"user", input}, {"assistant", played}, {"assistant", interrupted}] do
        %Message{
          id: Ecto.UUID.generate(),
          session_id: id,
          inserted_at: DateTime.utc_now(),
          role: role,
          parts: [part]
        }
      end

    assert :ok = History.append_messages(id, messages)

    assert :ok =
             History.save_fact(
               id,
               :voice_transcript,
               generation <> ":mic",
               "Previous microphone input"
             )

    assert :ok =
             History.save_fact(id, :voice_playback, generation <> ":played:0", %{
               generated: true,
               interrupted: false
             })

    assert :ok =
             History.save_fact(id, :voice_playback, generation <> ":interrupted:0", %{
               generated: true,
               interrupted: true
             })
  end
end
