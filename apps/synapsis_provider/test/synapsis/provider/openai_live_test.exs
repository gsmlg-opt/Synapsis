defmodule Synapsis.Provider.OpenAILiveTest do
  use ExUnit.Case, async: true

  alias Synapsis.Provider.OpenAILive
  alias Synapsis.Provider.Realtime.Connection

  @provider %{type: "openai_responses", base_url: "https://api.openai.com", api_key: "fixture"}

  test "uses only API-key providers at the official OpenAI origin" do
    for base <- [
          "https://api.openai.com",
          "https://api.openai.com:443/v1/",
          "https://API.OPENAI.COM/v1"
        ] do
      assert {:ok,
              %{
                websocket_url: "wss://api.openai.com/v1/live/sessions",
                headers: [{"authorization", "Bearer fixture"}]
              }} =
               OpenAILive.connection(%{@provider | base_url: base})
    end

    for base <- [
          nil,
          "http://api.openai.com",
          "https://api.openai.com:444/v1",
          "https://api.openai.com.attacker.example",
          "https://token@api.openai.com",
          "https://api.openai.com/endpoints/a/v1",
          "https://api.openai.com/v1?",
          "https://api.openai.com/v1#test"
        ] do
      assert OpenAILive.connection(%{@provider | base_url: base}) ==
               {:error, :invalid_openai_live_provider}
    end

    assert {:error, :invalid_openai_live_provider} =
             OpenAILive.connection(%{@provider | type: "google"})

    assert {:error, :oauth_unsupported} = OpenAILive.connection(Map.put(@provider, :oauth, true))

    for key <- [nil, "", " ", "invalid\r\nkey"] do
      assert {:error, :missing_api_key} = OpenAILive.connection(%{@provider | api_key: key})
    end
  end

  test "distinguishes official Live model IDs from explicitly configured gateway routes" do
    assert {:ok, _} = OpenAILive.connection(@provider, "gpt-live-1.1")
    assert {:error, :invalid_live_model} = OpenAILive.connection(@provider, "voice/gpt-live-1.1")

    gateway = %{@provider | base_url: "https://gateway.example:8443/v1/"}

    for metadata <- [
          %{preset: "backplane"},
          %{"managed_by" => "backplane"},
          %{backplane_source_id: "saved-source"},
          %{config: %{"preset" => "backplane"}},
          %{"config" => %{managed_by: "backplane"}}
        ],
        model <- ["voice/gpt-live-1.1", "gpt-live-1.1"] do
      assert {:ok, %{websocket_url: "wss://gateway.example:8443/v1/live/sessions"}} =
               OpenAILive.connection(Map.merge(gateway, metadata), model)
    end

    for metadata <- [%{name: "backplane"}, %{preset: "openai"}, %{backplane_source_id: ""}] do
      assert {:error, :invalid_openai_live_provider} =
               OpenAILive.connection(Map.merge(gateway, metadata))
    end
  end

  test "pins a gateway bearer to its configured root, separate from the OpenAI origin" do
    gateway = Map.merge(@provider, %{preset: "backplane", base_url: "http://[::1]:7042"})

    assert {:ok, %{websocket_url: "ws://[::1]:7042/v1/live/sessions"}} =
             OpenAILive.connection(gateway)

    for base <- [
          "https://api.openai.com",
          "http://API.OPENAI.COM.:8080",
          "https://api%2eopenai.com",
          "https://token@gateway.example",
          "https://gateway.example/endpoints/a/v1",
          "https://gateway.example/v1?model=test",
          "http://gateway.example/v1#fragment",
          "wss://gateway.example/v1/live/sessions",
          "http:///v1",
          "https://gateway.example:65536"
        ] do
      assert {:error, :invalid_openai_live_provider} =
               OpenAILive.connection(%{gateway | base_url: base})
    end

    assert {:error, :oauth_unsupported} = OpenAILive.connection(Map.put(gateway, :oauth, true))

    for key <- [" ", "invalid\r\nkey", false] do
      assert {:error, :missing_api_key} = OpenAILive.connection(%{gateway | api_key: key})
    end
  end

  test "connects to a Backplane gateway without a credential or authorization header" do
    fixture = Gaoxy.Test.open()

    gateway = %{
      type: "openai",
      preset: "backplane",
      base_url: Gaoxy.Test.url(fixture, "/")
    }

    Gaoxy.Test.expect_once(fixture, "GET", "/v1/live/sessions", fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == []
      Gaoxy.Test.WebSocket.upgrade(conn, echo: false)
    end)

    assert {:ok, connection} = OpenAILive.connection(gateway, "openai/gpt-live-1.1")
    assert {:ok, ^connection} = OpenAILive.connection(Map.put(gateway, :api_key, ""))
    assert {:ok, socket} = Connection.open(connection)
    assert_receive {HTTP.WebSocket, ^socket, %HTTP.WebSocket.Event.Open{}}, 5_000
    close_gateway_socket(socket)
  end

  test "connects to the configured gateway and sends the qualified model in session.start" do
    fixture = Gaoxy.Test.open()
    model = "voice/gpt-live-1.1"

    gateway = %{
      type: "openai_responses",
      preset: "backplane",
      api_key: "gateway-token",
      base_url: Gaoxy.Test.url(fixture, "/v1/")
    }

    Gaoxy.Test.expect_once(fixture, "GET", "/v1/live/sessions", fn conn ->
      assert conn.query_string == ""
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer gateway-token"]
      Gaoxy.Test.WebSocket.upgrade(conn, echo: false)
    end)

    assert {:ok, connection} = OpenAILive.connection(gateway, model)
    assert {:ok, socket} = Connection.open(connection)
    assert_receive {HTTP.WebSocket, ^socket, %HTTP.WebSocket.Event.Open{}}, 5_000

    assert {:ok, _} = Connection.send_event(socket, OpenAILive.start(model, "marin", "Be brief."))

    assert_receive {:gaoxy_test_event, _, _,
                    %{type: :websocket_received, opcode: :text, payload: payload}},
                   5_000

    assert %{"type" => "session.start", "session" => %{"model" => ^model}} = JSON.decode!(payload)
    close_gateway_socket(socket)
  end

  defp close_gateway_socket(socket) do
    assert_receive {:gaoxy_test_event, _, _, %{type: :websocket_established}}, 5_000
    Connection.close(socket)
    assert_receive {:gaoxy_test_event, _, _, %{type: :websocket_closed}}, 5_000
  end

  test "starts with client delegation and bounded, role-correct text history" do
    history =
      List.duplicate(%{role: :user, text: "old"}, 128) ++ [%{role: :assistant, text: "spoken"}]

    assert %{type: "session.start", session: session} =
             OpenAILive.start("gpt-live-1.1", "marin", "Be brief.", history)

    assert session.model == "gpt-live-1.1"

    assert session.audio == %{
             format: %{type: "audio/pcm", rate: 24_000},
             output: %{voice: "marin"}
           }

    assert session.delegation == %{type: "client"}
    assert session.instructions == "Be brief."
    assert session.store == false
    assert length(session.input) == 128

    assert hd(session.input) == %{
             type: "message",
             role: "user",
             content: [%{type: "input_text", text: "old"}]
           }

    assert List.last(session.input) == %{
             type: "message",
             role: "assistant",
             content: [%{type: "output_text", text: "spoken"}]
           }
  end

  test "encodes audio, mute controls and delegation updates" do
    assert OpenAILive.audio(<<0, 1>>) == %{type: "session.input_audio.append", audio: "AAE="}
    assert OpenAILive.mute(true, "m") == %{type: "session.input_audio.mute", event_id: "m"}
    assert OpenAILive.mute(false, "u") == %{type: "session.input_audio.unmute", event_id: "u"}

    assert OpenAILive.thinking("User typed hello", nil, "t") == %{
             type: "session.thinking.append",
             delegation_id: nil,
             content: "User typed hello",
             event_id: "t"
           }

    assert OpenAILive.commentary("Finished", "work", "c") == %{
             type: "session.commentary.append",
             delegation_id: "work",
             content: "Finished",
             event_id: "c"
           }

    assert OpenAILive.close() == %{type: "session.close"}
  end

  test "decodes concurrent speech, delegation, acknowledgments and cumulative session usage" do
    assert OpenAILive.event(%{"type" => "session.started", "session" => %{"id" => "s1"}}) ==
             :started

    assert OpenAILive.event(%{"type" => "session.output_audio.delta", "delta" => "AAE="}) ==
             {:pcm, <<0, 1>>}

    for {type, role} <- [
          {"session.input_transcript.delta", :user},
          {"session.output_transcript.delta", :assistant}
        ] do
      assert OpenAILive.event(%{
               "type" => type,
               "delta" => " hi",
               "start_ms" => 12,
               "end_ms" => 34
             }) == {:transcript, role, " hi", 12, 34}
    end

    assert OpenAILive.event(%{
             "type" => "session.delegation.created",
             "offset_ms" => 1200,
             "delegation" => %{"id" => "d1", "target" => "client"}
           }) == {:delegation, "d1", 1200}

    assert OpenAILive.event(%{"type" => "session.input_audio.muted", "client_event_id" => "m"}) ==
             {:muted, "m", true}

    assert OpenAILive.event(%{"type" => "session.thinking.appended", "client_event_id" => "t"}) ==
             {:appended, "t"}

    assert OpenAILive.event(%{"type" => "session.usage.updated", "usage" => %{"seconds" => 11.5}}) ==
             {:usage, 11.5}

    assert OpenAILive.event(%{
             "type" => "session.closed",
             "reason" => "close_requested",
             "usage" => %{"seconds" => 12}
           }) == {:closed, "close_requested", 12}

    assert OpenAILive.event(%{"type" => "session.closed", "reason" => "connection_lost"}) ==
             {:closed, "connection_lost", nil}

    assert OpenAILive.event(%{
             "type" => "error",
             "error" => %{
               "client_event_id" => "t",
               "code" => "append_failed",
               "message" => "private payload"
             }
           }) == {:rejected, "t", "append_failed"}

    assert OpenAILive.event(%{"type" => "error", "error" => %{"code" => nil}}) ==
             {:rejected, nil, "unknown"}

    assert OpenAILive.event(%{"type" => "info"}) == :ignore
  end

  test "rejects malformed media and timeline events before entering session state" do
    for event <- [
          %{"type" => "session.started"},
          %{"type" => "session.output_audio.delta", "delta" => Base.encode64(<<0>>)},
          %{"type" => "session.output_audio.delta", "delta" => String.duplicate("A", 128_004)},
          %{
            "type" => "session.input_transcript.delta",
            "delta" => "",
            "start_ms" => 50,
            "end_ms" => 49
          },
          %{
            "type" => "session.output_transcript.delta",
            "delta" => String.duplicate("x", 32_001),
            "start_ms" => 0,
            "end_ms" => 1
          },
          %{"type" => "session.usage.updated", "usage" => %{"seconds" => -1}},
          %{
            "type" => "session.delegation.created",
            "offset_ms" => 0,
            "delegation" => %{"target" => "client"}
          }
        ] do
      assert OpenAILive.event(event) == {:error, :invalid_live_event}
    end
  end
end
