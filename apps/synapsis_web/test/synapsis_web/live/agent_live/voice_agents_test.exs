defmodule SynapsisWeb.AgentLive.VoiceAgentsTest do
  use SynapsisWeb.ConnCase
  import SynapsisWeb.ReactFormHelpers

  alias Synapsis.{AgentConfigs, Config.Store}
  alias Synapsis.Provider.Registry
  alias Synapsis.Voice.History

  test "OpenAI Live points to Providers when no compatible connection is available", %{conn: conn} do
    live_providers =
      Enum.filter(Registry.list(), fn {_name, config} ->
        match?({:ok, _}, Synapsis.Provider.OpenAILive.connection(config))
      end)

    on_exit(fn ->
      Enum.each(live_providers, fn {name, config} -> Registry.register(name, config) end)
    end)

    Enum.each(live_providers, fn {name, _} -> Registry.unregister(name) end)

    {:ok, view, _} = live(conn, ~p"/agent/agents/new/type/voice")
    view |> element("button[phx-value-tab='model']", "Model") |> render_click()
    react_form_change(view, "agent-config-form", %{"agent" => %{"voice_api" => "openai_live"}})

    assert has_element?(
             view,
             "[data-voice-model-settings] [role='status']",
             "No compatible Live connection is available."
           )

    assert has_element?(
             view,
             "[data-voice-model-settings] a[href='/settings/providers']",
             "Configure a connection in Providers"
           )
  end

  test "OpenAI Live uses an official API-key provider and native model for both voice endpoints",
       %{conn: conn} do
    {:ok, provider} =
      Synapsis.Providers.create(%{
        name: "live-openai",
        type: "openai_responses",
        base_url: "https://api.openai.com/v1",
        api_key_encrypted: "test-live-key"
      })

    on_exit(fn ->
      Synapsis.Providers.delete(provider.id)
      Synapsis.Credentials.delete(provider.credential_id)
    end)

    for kind <- ["voice", "host_voice"] do
      {:ok, view, _} = live(conn, ~p"/agent/agents/new/type/#{kind}")
      view |> element("button[phx-value-tab='model']", "Model") |> render_click()

      refute has_element?(
               view,
               "select[name='agent[voice_provider]'] option[value='live-openai']"
             )

      react_form_change(view, "agent-config-form", %{
        "agent" => %{"name" => "live-#{kind}", "voice_api" => "openai_live"}
      })

      assert has_element?(
               view,
               "select[name='agent[voice_provider]'] option[value='live-openai']"
             )

      refute has_element?(view, "[phx-click='refresh_realtime_models']")
      refute has_element?(view, "[name='agent[voice_turn_detection]']")
      assert has_element?(view, "[name='agent[voice]'] option[value='quartz']")

      assert has_element?(
               view,
               "[data-voice-model-settings] p",
               "Hang up to end the session and its duration charges"
             ) ==
               (kind == "host_voice")

      refute render(view) =~ "test-live-key"

      assert react_form_submit(view, "agent-config-form", %{
               "agent" => %{
                 "voice_provider" => "missing-live-provider",
                 "voice_model" => "gpt-live-1.1"
               }
             }) =~ "Select a Backplane connection or an OpenAI connection with an API key."

      assert field_errors(view)["agent-voice-provider"] =~
               "Select a Backplane connection or an OpenAI connection with an API key."

      react_form_submit(view, "agent-config-form", %{
        "agent" => %{"voice_provider" => provider.name, "voice_model" => "openai/gpt-live-1.1"}
      })

      assert field_errors(view)["agent-voice-model"] =~
               "without a provider prefix for direct OpenAI"

      refute Map.has_key?(field_errors(view), "agent-voice-provider")

      assert AgentConfigs.get_by_name("live-#{kind}") == nil

      react_form_submit(view, "agent-config-form", %{
        "agent" => %{
          "voice_provider" => provider.name,
          "voice_model" => "gpt-live-1.1",
          "voice" => "quartz"
        }
      })

      agent = AgentConfigs.get_by_name("live-#{kind}")
      assert %{voice_api: "openai_live", voice_model: "gpt-live-1.1", voice: "quartz"} = agent
      cleanup_agent(agent)

      {:ok, edit, _} = live(conn, ~p"/agent/agents/#{agent.id}/config/model")
      assert has_element?(edit, "[name='agent[voice_api]'] option[value='openai_live'][selected]")
      refute has_element?(edit, "[phx-click='refresh_realtime_models']")

      react_form_submit(edit, "agent-config-form", %{
        "agent" => %{"voice_model" => "gpt-live-custom"}
      })

      assert AgentConfigs.get(agent.id).voice_model == "gpt-live-custom"

      react_form_change(edit, "agent-config-form", %{
        "agent" => %{
          "voice_api" => "backplane_realtime",
          "voice_provider" => "backplane",
          "voice_model" => "openai/gpt-realtime"
        }
      })

      assert has_element?(edit, "select[name='agent[replacement_voice]'] option[value='cedar']")

      react_form_submit(edit, "agent-config-form", %{"agent" => %{"replacement_voice" => "cedar"}})

      assert %{voice_api: "backplane_realtime", voice: "cedar", provider: "backplane"} =
               AgentConfigs.get(agent.id)
    end
  end

  test "switching a Backplane voice agent to Live keeps its selected gateway and qualified model",
       %{conn: conn} do
    {:ok, gateway} =
      Synapsis.Providers.create(%{
        name: "speech-relay",
        type: "openai_responses",
        preset: "backplane",
        base_url: "https://speech.example.test/v1",
        api_key_encrypted: "test-gateway-bearer"
      })

    on_exit(fn ->
      Synapsis.Providers.delete(gateway.id)
      Synapsis.Credentials.delete(gateway.credential_id)
    end)

    for kind <- [:voice, :host_voice] do
      {:ok, agent} =
        AgentConfigs.create(%{
          name: "switch-live-#{kind}",
          kind: kind,
          provider: gateway.name,
          voice_model: "openai/gpt-live-1.1"
        })

      cleanup_agent(agent)
      {:ok, edit, _} = live(conn, ~p"/agent/agents/#{agent.id}/config/model")

      assert has_element?(
               edit,
               "select[name='agent[voice_api]'] option[value='backplane_realtime'][selected]"
             )

      react_form_change(edit, "agent-config-form", %{"agent" => %{"voice_api" => "openai_live"}})

      assert has_element?(
               edit,
               "select[name='agent[voice_provider]'] option[value='speech-relay'][selected]"
             )

      assert has_element?(edit, "input[name='agent[voice_model]'][value='openai/gpt-live-1.1']")
      refute has_element?(edit, "[phx-click='refresh_realtime_models']")
      assert field_errors(edit) == %{}
      refute render(edit) =~ "test-gateway-bearer"

      react_form_submit(edit, "agent-config-form", %{"agent" => %{}})

      assert %{
               voice_api: "openai_live",
               voice_model: "openai/gpt-live-1.1",
               provider: "speech-relay",
               kind: ^kind
             } =
               AgentConfigs.get(agent.id)
    end
  end

  test "a Device Voice Agent can select and save a Backplane Live connection without an API key",
       %{conn: conn} do
    {:ok, gateway} =
      Synapsis.Providers.create(%{
        name: "local-backplane",
        type: "openai_responses",
        preset: "backplane",
        base_url: "http://127.0.0.1:7042/v1"
      })

    on_exit(fn -> Synapsis.Providers.delete(gateway.id) end)

    {:ok, agent} =
      AgentConfigs.create(%{
        name: "device-live",
        kind: :host_voice,
        provider: gateway.name,
        voice_model: "openai/gpt-realtime"
      })

    cleanup_agent(agent)
    path = ~p"/agent/agents/#{agent.id}/config/model"
    {:ok, edit, _} = live(conn, path)
    react_form_change(edit, "agent-config-form", %{"agent" => %{"voice_api" => "openai_live"}})

    selected = "select[name='agent[voice_provider]'] option[value='local-backplane'][selected]"
    assert has_element?(edit, selected)
    assert field_errors(edit) == %{}

    react_form_submit(edit, "agent-config-form", %{"agent" => %{"voice_provider" => gateway.name}})

    assert %{voice_api: "openai_live", provider: "local-backplane"} = AgentConfigs.get(agent.id)
    {:ok, reloaded, _} = live(conn, path)

    assert has_element?(
             reloaded,
             "[name='agent[voice_api]'] option[value='openai_live'][selected]"
           )

    assert has_element?(reloaded, selected)
  end

  test "voice creation validates required fields in Voice setup and Model", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/agent/agents/new/type/voice")

    assert has_element?(view, "[data-form-id='agent-config-form'][phx-change='validate']")
    assert has_element?(view, "[data-voice-required] input[name='agent[name]'][required]")
    assert has_element?(view, "[data-voice-model-settings].hidden")

    view |> element("button[phx-value-tab='model']", "Model") |> render_click()

    assert has_element?(view, "[data-voice-model-settings]:not(.hidden)")
    assert has_element?(view, "[data-voice-settings].hidden")

    assert has_element?(
             view,
             "[data-voice-model-settings] select[name='agent[voice_provider]'][aria-required='true']"
           )

    assert has_element?(
             view,
             "[data-voice-model-settings] input[name='agent[voice_model]'][required]"
           )

    assert has_element?(view, "#agent-assistant-profile")
    refute has_element?(view, "[name='agent[description]']")
    assert field_errors(view) == %{}

    react_form_change(view, "agent-config-form", %{
      "agent" => %{"name" => "Bad Name", "voice_model" => "gpt-realtime"}
    })

    assert field_errors(view)["agent-voice-name"] =~ "lowercase"
    assert field_errors(view)["agent-voice-model"] =~ "qualified Realtime provider/model"
    refute Map.has_key?(field_errors(view), "agent-voice-provider")

    react_form_change(view, "agent-config-form", %{
      "agent" => %{"name" => "voice-validate", "voice_model" => "openai/gpt-realtime"}
    })

    assert field_errors(view) == %{}
    assert AgentConfigs.get_by_name("voice-validate") == nil

    react_form_change(view, "agent-config-form", %{"agent" => %{"voice_model" => ""}})
    assert field_errors(view)["agent-voice-model"] == "Enter a Realtime model."
  end

  test "new and edit forms persist voice settings through the existing Agent editor", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/agent/agents/new/type/voice")
    refute has_element?(view, "[name='agent[kind]']")

    react_form_change(view, "agent-config-form", %{
      "agent" => %{
        "name" => "voice-helper",
        "assistant_name" => "Voice helper",
        "voice_provider" => "backplane",
        "voice_model" => "openai/gpt-realtime"
      }
    })

    assert has_element?(view, "[data-agent-editor='voice'] h2", "New Voice Agent")
    assert has_element?(view, "[data-voice-settings] h4", "Realtime conversation")
    refute has_element?(view, "[data-voice-settings] [name='agent[audio_mode]']")
    assert has_element?(view, "select[name='agent[voice_provider]']")
    assert has_element?(view, "input[type='hidden'][name='agent[audio_mode]'][value='browser']")
    refute has_element?(view, "#agent-provider-model-picker")
    refute has_element?(view, "#agent-backup-model-picker")
    refute has_element?(view, "select[name='agent[reasoning_effort]']")
    refute has_element?(view, "button[phx-value-tab='runtime']")
    refute has_element?(view, "[name='agent[read_only]']")
    refute has_element?(view, "[name='agent[enabled]']")

    view |> element("button[phx-value-tab='audio']", "Audio") |> render_click()

    for {mode, max} <- [{"browser", 200}] do
      profile = "[data-voice-audio-settings]:not(.hidden) [data-voice-audio-profile='#{mode}']"

      assert has_element?(
               view,
               "#{profile} select[name='agent[#{mode}_audio_input_device]'] option[value='']",
               "System default"
             )

      assert has_element?(
               view,
               "#{profile} input[type='range'][max='#{max}'][data-voice-volume-range]"
             )

      assert has_element?(view, "#{profile} [data-voice-test='microphone']", "Test microphone")
      assert has_element?(view, "#{profile} [data-voice-test='speaker']", "Test speaker")
      assert has_element?(view, "#{profile} progress[data-voice-test-meter]")
      assert has_element?(view, "#{profile} [role='status'] [data-voice-test-status]")
    end

    refute has_element?(view, "[data-voice-audio-profile='host']")
    refute has_element?(view, "[phx-click='refresh_voice_devices']")

    view |> element("button[phx-value-tab='tools']", "Tools & delegation") |> render_click()
    assert has_element?(view, "section:not(.hidden) select[name='agent[voice_delegate]']")

    react_form_submit(view, "agent-config-form", %{
      "agent" => %{
        "browser_audio_input_device" => "web-mic",
        "browser_audio_output_volume" => "185",
        "voice" => "cedar",
        "voice_delegate" => "main"
      }
    })

    agent = AgentConfigs.get_by_name("voice-helper")
    assert agent.kind == :voice
    assert agent.provider == "backplane"
    assert agent.voice_model == "openai/gpt-realtime"
    assert agent.audio_mode == "browser"
    assert agent.browser_audio_input_device == "web-mic"
    assert agent.browser_audio_output_volume == 185
    assert agent.voice == "cedar"
    assert agent.voice_delegate == "main"

    assert :ok = Store.reload(:agent)
    {:ok, edit, html} = live(conn, ~p"/agent/agents/#{agent.id}/config")
    assert html =~ "Voice Agent"
    assert has_element?(edit, "[data-agent-editor='voice'] [data-voice-settings]:not(.hidden)")
    refute has_element?(edit, "#agent-provider-model-picker")
    refute has_element?(edit, "[name='agent[kind]']")

    react_form_change(edit, "agent-config-form", %{"agent" => %{"kind" => "standard"}})
    assert has_element?(edit, "[data-agent-editor='voice']")

    react_form_submit(edit, "agent-config-form", %{
      "agent" => %{"kind" => "host_voice", "voice" => "marin"}
    })

    updated = AgentConfigs.get(agent.id)
    assert updated.kind == :voice
    assert updated.audio_mode == "browser"
    assert updated.voice == "marin"
    assert updated.browser_audio_input_device == "web-mic"
    refute has_element?(edit, "[name='agent[voice_model]']")

    model_path = ~p"/agent/agents/#{agent.id}/config/model"
    edit |> element("a[href='#{model_path}']", "Model") |> render_click()
    assert_patch(edit, model_path)
    assert has_element?(edit, "[data-voice-model-settings] input[name='agent[voice_model]']")
    refute has_element?(edit, "[name='agent[voice]']")

    react_form_submit(edit, "agent-config-form", %{
      "agent" => %{"voice_model" => "openai/gpt-realtime-mini", "voice" => "cedar"}
    })

    assert %{voice_model: "openai/gpt-realtime-mini", voice: "marin"} = AgentConfigs.get(agent.id)

    audio_path = ~p"/agent/agents/#{agent.id}/config/audio"
    edit |> element("a[href='#{audio_path}']") |> render_click()
    assert_patch(edit, audio_path)
    assert has_element?(edit, "[data-voice-audio-settings]")
    refute has_element?(edit, "[data-voice-settings]")

    react_form_submit(edit, "agent-config-form", %{
      "agent" => %{
        "browser_audio_output_volume" => "95",
        "host_audio_output_volume" => "25",
        "voice" => "cedar"
      }
    })

    assert AgentConfigs.get(agent.id).browser_audio_output_volume == 95
    assert AgentConfigs.get(agent.id).host_audio_output_volume == agent.host_audio_output_volume
    assert AgentConfigs.get(agent.id).voice == "marin"
  end

  test "Device Voice Agent setup exposes only host devices and rejects a second Device Voice Agent",
       %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/agent/agents/new/type/host_voice")

    react_form_change(view, "agent-config-form", %{
      "agent" => %{
        "name" => "host-helper",
        "voice_provider" => "backplane",
        "voice_model" => "openai/gpt-realtime"
      }
    })

    assert has_element?(view, "[data-agent-editor='host_voice'] h2", "New Device Voice Agent")
    assert has_element?(view, "[data-voice-audio-profile='host']")
    refute has_element?(view, "[data-voice-audio-profile='browser']")
    refute has_element?(view, "select[name='agent[audio_mode]']")

    react_form_submit(view, "agent-config-form", %{
      "agent" => %{"host_audio_input_device" => "host-mic", "host_audio_output_volume" => "65"}
    })

    assert %{kind: :host_voice, audio_mode: "host", host_audio_input_device: "host-mic"} =
             agent = AgentConfigs.get_by_name("host-helper")

    cleanup_agent(agent)

    {:ok, duplicate, _} = live(conn, ~p"/agent/agents/new/type/host_voice")

    react_form_change(duplicate, "agent-config-form", %{
      "agent" => %{
        "name" => "second-host",
        "voice_provider" => "backplane",
        "voice_model" => "openai/gpt-realtime"
      }
    })

    html = react_form_submit(duplicate, "agent-config-form", %{"agent" => %{}})
    assert html =~ "Device Voice Agent"
    assert AgentConfigs.get_by_name("second-host") == nil

    assert {:error, {:live_redirect, %{to: path}}} =
             live(conn, ~p"/agent/agents/#{agent.name}/sessions")

    assert path == ~p"/agent/agents/#{agent.name}/sessions/#{agent.id}"
    {:ok, fixed, _} = live(conn, path)
    assert has_element?(fixed, "[data-session='#{agent.id}'][data-mode='host']")
    refute has_element?(fixed, "[phx-click='create_session']")
  end

  test "browser voice drafts and other Device Voice Agent drafts cannot test host devices" do
    params = %{"request" => "test", "kind" => "speaker", "device" => nil, "volume" => nil}

    browser = %Phoenix.LiveView.Socket{
      assigns: %{agent: %Synapsis.AgentConfig{kind: :voice}, voice_device_test: nil}
    }

    assert {:reply, %{status: "error", reason: "invalid_audio_test"}, ^browser} =
             SynapsisWeb.AgentLive.Agents.handle_event("test_voice_audio", params, browser)

    {:ok, host} =
      AgentConfigs.create(%{
        name: "host-test-owner",
        kind: :host_voice,
        provider: "backplane",
        voice_model: "openai/gpt-realtime"
      })

    cleanup_agent(host)

    draft = %Phoenix.LiveView.Socket{
      assigns: %{agent: %Synapsis.AgentConfig{kind: :host_voice}, voice_device_test: nil}
    }

    assert {:reply, %{status: "error", reason: "host_agent_exists"}, ^draft} =
             SynapsisWeb.AgentLive.Agents.handle_event("test_voice_audio", params, draft)
  end

  test "voice history becomes read-only when a Device Voice Agent replaces a Voice Agent", %{
    conn: conn
  } do
    {:ok, agent} =
      AgentConfigs.create(%{
        name: "replacement-host",
        kind: :voice,
        provider: "backplane",
        voice_model: "openai/gpt-realtime"
      })

    cleanup_agent(agent)
    {:ok, old_session} = Synapsis.Sessions.create(agent.name)
    on_exit(fn -> Synapsis.Sessions.delete(old_session.id) end)
    {:ok, _} = AgentConfigs.delete(agent)

    {:ok, agent} =
      AgentConfigs.create(%{
        name: agent.name,
        kind: :host_voice,
        provider: agent.provider,
        voice_model: agent.voice_model
      })

    cleanup_agent(agent)
    {:ok, fixed} = Synapsis.Sessions.create(agent.name)
    assert fixed.id == agent.id
    assert old_session.id != fixed.id

    {:ok, view, _} = live(conn, ~p"/agent/agents/#{agent.name}/sessions/#{old_session.id}")
    assert has_element?(view, "[data-host-history]", "read-only history")
    refute has_element?(view, "[phx-hook='VoiceControls']")
    refute has_element?(view, "[data-voice-fork]")
    refute has_element?(view, "[phx-click='create_session']")
    refute has_element?(view, "[phx-click='confirm_delete_session']")
    refute :sys.get_state(view.pid).socket.assigns.react_chat.admission.canSubmit

    assert render_hook(view, "send_message", %{"content" => "Cannot send here"}) =~
             "Device Voice Agent history is read-only"

    assert render_hook(view, "fork_voice_session", %{}) =~
             "Device Voice Agent history is read-only"
  end

  test "a former Device Voice Agent conversation stays read-only when replaced by a Voice Agent",
       %{conn: conn} do
    {:ok, agent} =
      AgentConfigs.create(%{
        name: "former-host",
        kind: :host_voice,
        provider: "backplane",
        voice_model: "openai/gpt-realtime"
      })

    cleanup_agent(agent)
    {:ok, old_session} = Synapsis.Sessions.create(agent.name)
    {:ok, _} = AgentConfigs.delete(agent)

    {:ok, agent} =
      AgentConfigs.create(%{
        name: agent.name,
        kind: :voice,
        provider: agent.provider,
        voice_model: agent.voice_model
      })

    cleanup_agent(agent)

    {:ok, history, _} = live(conn, ~p"/agent/agents/#{agent.name}/sessions/#{old_session.id}")
    assert has_element?(history, "[data-host-history]", "read-only history")
    refute has_element?(history, "[phx-hook='VoiceControls']")
    refute :sys.get_state(history.pid).socket.assigns.react_chat.admission.canSubmit

    assert render_hook(history, "send_message", %{"content" => "Cannot send here"}) =~
             "Device Voice Agent history is read-only"

    {:ok, browser_session} = Synapsis.Sessions.create(agent.name)
    on_exit(fn -> Synapsis.Sessions.delete(browser_session.id) end)
    {:ok, browser, _} = live(conn, ~p"/agent/agents/#{agent.name}/sessions/#{browser_session.id}")
    refute has_element?(browser, "[data-host-history]")
    assert has_element?(browser, "[phx-hook='VoiceControls'][data-mode='browser']")
    assert has_element?(browser, "[phx-click='create_session']")
  end

  test "a replacement Device Voice Agent keeps the old Agent's fixed conversation read-only", %{
    conn: conn
  } do
    {:ok, previous} =
      AgentConfigs.create(%{
        name: "replaced-host",
        kind: :host_voice,
        provider: "backplane",
        voice_model: "openai/gpt-realtime"
      })

    cleanup_agent(previous)
    {:ok, old_session} = Synapsis.Sessions.create(previous.name)
    {:ok, _} = AgentConfigs.delete(previous)

    {:ok, current} =
      AgentConfigs.create(%{
        name: previous.name,
        kind: :host_voice,
        provider: "backplane",
        voice_model: "openai/gpt-realtime"
      })

    cleanup_agent(current)
    {:ok, fixed} = Synapsis.Sessions.create(current.name)
    assert fixed.id == current.id
    refute fixed.id == old_session.id

    {:ok, history, _} = live(conn, ~p"/agent/agents/#{current.name}/sessions/#{old_session.id}")
    assert has_element?(history, "[data-host-history]", "read-only history")
    refute has_element?(history, "[phx-hook='VoiceControls']")
    refute :sys.get_state(history.pid).socket.assigns.react_chat.admission.canSubmit

    assert render_hook(history, "fork_voice_session", %{}) =~
             "Device Voice Agent history is read-only"

    {:ok, active, _} = live(conn, ~p"/agent/agents/#{current.name}/sessions/#{fixed.id}")
    refute has_element?(active, "[data-host-history]")
    assert has_element?(active, "[phx-hook='VoiceControls'][data-mode='host']")
  end

  test "a failed Realtime catalog still allows saving a known model and explains invalid inputs",
       %{conn: conn} do
    provider = "unavailable-realtime-catalog"
    fixture = Gaoxy.Test.open()

    Gaoxy.Test.expect_once(
      fixture,
      "GET",
      "/v1/realtime/models",
      &Plug.Conn.send_resp(&1, 500, "")
    )

    :ok =
      Registry.register(provider, %{type: "openai_responses", base_url: Gaoxy.Test.url(fixture)})

    on_exit(fn -> Registry.unregister(provider) end)

    {:ok, view, _} = live(conn, ~p"/agent/agents/new/type/voice")

    assert react_form_submit(view, "agent-config-form", %{"agent" => %{"name" => "Voice Test"}}) =~
             "Name must start with a letter or digit"

    assert has_element?(view, "[data-voice-settings]:not(.hidden)")

    assert react_form_submit(view, "agent-config-form", %{"agent" => %{"name" => "voice-test"}}) =~
             "Select a Backplane connection."

    assert has_element?(view, "[data-voice-model-settings]:not(.hidden)")

    react_form_change(view, "agent-config-form", %{"agent" => %{"voice_provider" => provider}})
    view |> element("[phx-click='refresh_realtime_models']") |> render_click()

    assert render_async(view) =~ "Backplane returned HTTP 500"

    assert react_form_submit(view, "agent-config-form", %{"agent" => %{"voice_model" => ""}}) =~
             "Enter a Realtime model in provider/model format"

    assert react_form_submit(view, "agent-config-form", %{
             "agent" => %{"voice_model" => "gpt-realtime"}
           }) =~ "Enter a Realtime model in provider/model format"

    react_form_submit(view, "agent-config-form", %{
      "agent" => %{"voice_model" => "openai/gpt-realtime"}
    })

    assert %{kind: :voice, provider: ^provider, voice_model: "openai/gpt-realtime"} =
             AgentConfigs.get_by_name("voice-test")
  end

  test "a saved voice session displays live and persisted transcripts without opening media",
       %{conn: conn} do
    {:ok, agent} =
      AgentConfigs.create(%{
        name: "host-audio-agent",
        kind: :host_voice,
        provider: "backplane",
        voice_model: "openai/gpt-realtime",
        audio_mode: "host",
        tool_contract_version: 1,
        tools: []
      })

    cleanup_agent(agent)
    {:ok, session} = Synapsis.Sessions.create(agent.name)

    {:ok, view, _html} = live(conn, ~p"/agent/agents/#{agent.name}/sessions/#{session.id}")

    assert has_element?(
             view,
             "[data-session='#{session.id}'][phx-hook='VoiceControls'][data-mode='host']"
           )

    assert has_element?(view, "button[data-action='start'][disabled]", "Start call")
    refute has_element?(view, "button[data-action='start'].pointer-events-none")
    refute has_element?(view, "button[data-action='start'][aria-disabled='true']")
    assert has_element?(view, "[data-action='stop']", "Hang up")
    assert has_element?(view, "[data-voice-error][role='alert'][hidden]")

    refute has_element?(view, "[data-voice-caption]")
    refute has_element?(view, "select[data-voice-endpoint]")
    refute has_element?(view, "[data-voice-fork]")
    refute has_element?(view, "[phx-click='create_session']")
    refute has_element?(view, "[phx-click='confirm_delete_session']")
    assert has_element?(view, "[phx-hook='SynapsisReactChat']")
    chat = :sys.get_state(view.pid).socket.assigns.react_chat
    assert chat.metadata.sessionKind == "Voice"
    assert chat.metadata.model == %{label: agent.voice_model}
    assert chat.runtime.phase == "offline"
    refute chat.admission.canSubmit

    assert {:ok, %{phase: :offline}} = Synapsis.VoiceSession.status(session.id)

    generation = Ecto.UUID.generate()
    item = "item_user_audio"

    assert :ok =
             History.append(session.id, [
               %{id: item, role: :user, content: History.audio_input(item, generation)}
             ])

    assert :ok =
             History.save_fact(
               session.id,
               :voice_transcript,
               generation <> ":" <> item,
               "Persisted voice transcript fixture"
             )

    {:ok, view, html} = live(conn, ~p"/agent/agents/#{agent.name}/sessions/#{session.id}")
    assert html =~ "Persisted voice transcript fixture"

    snapshot = Synapsis.VoiceSession.chat_snapshot(session.id)
    pending = %{snapshot | revision: 1, phase: :responding, reply: %{id: "reply", text: "Draft"}}
    send(view.pid, {:voice_chat, session.id, pending})

    assert [%{id: ^item}, %{id: "reply", content: "Draft", status: "streaming"}] =
             :sys.get_state(view.pid).socket.assigns.react_chat.messages

    final = %Synapsis.Message{
      id: "reply",
      role: "assistant",
      parts: [%Synapsis.Part.Text{content: "Draft answer"}],
      inserted_at: DateTime.utc_now()
    }

    completed = %{
      pending
      | revision: 2,
        phase: :listening,
        messages: pending.messages ++ [final],
        reply: nil
    }

    send(view.pid, {:voice_chat, session.id, completed})
    send(view.pid, {:voice_chat, session.id, pending})

    assert [%{id: ^item}, %{id: "reply", content: "Draft answer", status: "complete"}] =
             :sys.get_state(view.pid).socket.assigns.react_chat.messages
  end

  test "image-heavy voice history reopens and syncs with individually fetchable images", %{
    conn: conn
  } do
    {:ok, agent} =
      AgentConfigs.create(%{
        name: "voice-image-history",
        kind: :voice,
        provider: "backplane",
        voice_model: "openai/gpt-realtime",
        tools: []
      })

    cleanup_agent(agent)
    {:ok, session} = Synapsis.Sessions.create(agent.name)
    on_exit(fn -> Synapsis.Sessions.delete(session.id) end)

    bytes = :binary.copy(<<42>>, 1_290_000)
    data = Base.encode64(bytes)

    for _ <- 1..12 do
      assert :ok =
               History.append(session.id, [
                 %{
                   id: Ecto.UUID.generate(),
                   role: :user,
                   content: [
                     %{type: :text, text: "Image prompt"},
                     %{type: :image, media_type: "image/png", data: data}
                   ]
                 }
               ])
    end

    {:ok, view, html} = live(conn, ~p"/agent/agents/#{agent.name}/sessions/#{session.id}")
    refute String.contains?(html, binary_part(data, 0, 100))
    session_id = session.id

    render_hook(view, "chat.sync", %{id: "agent-chat-#{session_id}", conversation_id: session_id})

    assert_push_event(view, "chat:event", %{
      type: "chat.snapshot",
      conversation_id: ^session_id,
      messages: messages
    })

    assert length(messages) == 12
    assert byte_size(JSON.encode!(messages)) < 64_000

    for message <- [hd(messages), List.last(messages)] do
      assert [_, %{type: "image", src: src}] = message.metadata.parts
      attachment = get(recycle(conn), src)
      assert response(attachment, 200) == bytes
      assert get_resp_header(attachment, "content-type") == ["image/png"]

      wrong_message = String.replace(src, "/#{message.id}?", "/#{Ecto.UUID.generate()}?")
      assert recycle(conn) |> get(wrong_message) |> response(404) == ""
      assert recycle(conn) |> get(URI.parse(src).path) |> response(404) == ""
    end
  end

  test "chat sync retains the last live view when the owner times out", %{conn: conn} do
    {:ok, agent} =
      AgentConfigs.create(%{
        name: "voice-chat-timeout",
        kind: :voice,
        provider: "backplane",
        voice_model: "openai/gpt-realtime",
        tools: []
      })

    cleanup_agent(agent)
    {:ok, session} = Synapsis.Sessions.create(agent.name)
    on_exit(fn -> Synapsis.Sessions.delete(session.id) end)
    session_id = session.id
    {:ok, view, _} = live(conn, ~p"/agent/agents/#{agent.name}/sessions/#{session_id}")

    pending = %{
      Synapsis.VoiceSession.chat_snapshot(session_id)
      | revision: 1,
        phase: :responding,
        reply: %{id: "live-reply", text: "In flight"}
    }

    send(view.pid, {:voice_chat, session_id, pending})
    socket = :sys.get_state(view.pid).socket
    parent = self()

    owner =
      spawn_link(fn ->
        {:ok, _} = Elixir.Registry.register(Synapsis.Voice.Registry, session_id, nil)
        send(parent, :registered)

        receive do
          :stop -> :ok
        end
      end)

    assert_receive :registered

    try do
      assert {:reply, %{status: "ok"}, synced} =
               SynapsisWeb.AgentLive.Sessions.handle_event(
                 "chat.sync",
                 %{"id" => "agent-chat-#{session_id}", "conversation_id" => session_id},
                 socket
               )

      assert synced.assigns.voice_chat == pending
      assert synced.assigns.react_chat.admission.canSubmit
      assert [%{id: "live-reply", content: "In flight"}] = synced.assigns.react_chat.messages
    after
      send(owner, :stop)
    end
  end

  test "creation uses the selected type even if a form event supplies another type", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/agent/agents/new/type/voice")

    react_form_change(view, "agent-config-form", %{
      "agent" => %{
        "kind" => "standard",
        "name" => "fixed-type",
        "voice_provider" => "backplane",
        "voice_model" => "openai/gpt-realtime"
      }
    })

    assert has_element?(view, "[data-agent-editor='voice']")
    refute has_element?(view, "[data-agent-editor='standard']")

    react_form_submit(view, "agent-config-form", %{"agent" => %{"kind" => "host_voice"}})

    assert %{kind: :voice, audio_mode: "browser", voice_model: "openai/gpt-realtime"} =
             AgentConfigs.get_by_name("fixed-type")
  end

  defp cleanup_agent(agent) do
    on_exit(fn ->
      # A Device Voice Agent's fixed session shares its Agent UUID and rejects public deletion.
      Synapsis.VoiceSession.delete(agent.id)
      Synapsis.Session.Store.delete_session(agent.id)

      case AgentConfigs.get(agent.id) do
        nil -> :ok
        current -> AgentConfigs.delete(current)
      end
    end)
  end

  defp field_errors(view) do
    view
    |> element("[data-form-id='agent-config-form']")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("data-native-field-errors")
    |> hd()
    |> Formata.JSON.decode!()
  end
end
