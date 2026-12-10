defmodule SynapsisServer.VoiceChannelTest do
  use ExUnit.Case, async: false
  import Phoenix.ChannelTest

  alias Synapsis.{AgentConfigs, Sessions, VoiceSession}
  alias SynapsisServer.{UserSocket, VoiceChannel}

  @endpoint SynapsisServer.Endpoint

  setup do
    suffix = System.unique_integer([:positive])

    {:ok, agent} =
      AgentConfigs.create(%{
        name: "voice-channel-#{suffix}",
        kind: :voice,
        provider: "backplane",
        voice_model: "openai/gpt-realtime",
        tools: [],
        tool_contract_version: 1
      })

    {:ok, session} = Sessions.create(agent.name)

    on_exit(fn ->
      Sessions.delete(session.id)
      AgentConfigs.delete(agent)
    end)

    assert {:ok, socket} = connect(UserSocket, %{})
    %{agent: agent, session: session, socket: socket}
  end

  test "the binary media channel requires a token for the exact saved voice session", %{
    session: session,
    socket: socket
  } do
    assert {:error, %{reason: "voice_session_unavailable"}} =
             subscribe_and_join(socket, "voice:#{session.id}", %{"token" => "forged"})

    assert {:error, %{reason: "voice_session_unavailable"}} =
             subscribe_and_join(socket, "voice:#{session.id}", %{
               "token" => VoiceChannel.token("different-session")
             })

    assert {:ok, %{phase: :offline, owned: false}, channel} =
             subscribe_and_join(socket, "voice:#{session.id}", %{
               "token" => VoiceChannel.token(session.id)
             })

    generation = Ecto.UUID.generate()
    ref = push(channel, "pcm", {:binary, <<generation::binary, 1::32, 0::16>>})
    assert_reply ref, :error, %{reason: :voice_offline}
    ref = push(channel, "pcm", {:binary, <<generation::binary, 1::32, 0::16_000>>})
    assert_reply ref, :error, %{reason: :invalid_voice_operation}

    for {owner, owned} <- [{self(), false}, {channel.channel_pid, true}] do
      Phoenix.PubSub.broadcast(
        Synapsis.PubSub,
        VoiceSession.topic(session.id),
        {:voice_status, owner, %{phase: :listening, generation: generation}}
      )

      assert_push "status", %{phase: :listening, generation: ^generation, owned: ^owned}
    end

    Phoenix.PubSub.broadcast(
      Synapsis.PubSub,
      VoiceSession.topic(session.id),
      {:voice_status, nil, %{phase: :reconnecting, device_call: true, muted: true}}
    )

    assert_push "status", %{phase: :reconnecting, device_call: true, muted: true, owned: true}
  end

  test "voice controls send serializable public reasons for configuration and runtime failures",
       %{
         agent: agent,
         session: session,
         socket: socket
       } do
    assert {:ok, _, channel} =
             subscribe_and_join(socket, "voice:#{session.id}", %{
               "token" => VoiceChannel.token(session.id)
             })

    {:ok, _} = AgentConfigs.update(agent, %{toolset_ids: [Ecto.UUID.generate()]})
    ref = push(channel, "start", %{"mode" => "browser"})
    assert_reply ref, :error, %{reason: :voice_toolsets_unavailable}, 5_000

    error = %Backplane.AgentRuntime.Error{
      class: :unsupported_capability,
      message: "Selected MCP source refresh failed",
      details: %{source_id: "private-marker"},
      cause: {:transport, "private-marker"}
    }

    for {failure, code} <- [
          {error, "voice_mcp_unavailable"},
          {%{error | message: "private-marker"}, "voice_unavailable"},
          {{:workspace_unavailable, "private-marker", :enoent}, "voice_workspace_unavailable"},
          {"Could not connect to private-marker", "voice_unavailable"},
          {"input_device_unavailable", "input_device_unavailable"}
        ] do
      generation = Ecto.UUID.generate()
      event = %{phase: :reconnecting, generation: generation, reason: failure}
      send(channel.channel_pid, {:voice_status, nil, event})
      assert_push "status", %{generation: ^generation, phase: :reconnecting} = status
      wire = JSON.encode!(status)
      assert JSON.decode!(wire)["reason"] == code
      refute wire =~ "private-marker"
    end
  end
end
