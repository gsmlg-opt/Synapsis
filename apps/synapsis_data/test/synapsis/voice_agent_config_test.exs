defmodule Synapsis.VoiceAgentConfigTest do
  use ExUnit.Case, async: false

  alias Synapsis.{AgentConfig, AgentConfigs, Config.Store}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    previous = System.get_env("SYNAPSIS_CONFIG_DIR")
    File.chmod!(tmp_dir, 0o700)
    System.put_env("SYNAPSIS_CONFIG_DIR", tmp_dir)
    File.write!(Store.file_path(:agent), "")
    :ok = Store.reload(:agent)

    on_exit(fn ->
      if previous,
        do: System.put_env("SYNAPSIS_CONFIG_DIR", previous),
        else: System.delete_env("SYNAPSIS_CONFIG_DIR")

      Store.reload(:agent)
    end)

    :ok
  end

  test "legacy TOML keeps the standard runtime default" do
    id = Ecto.UUID.generate()
    assert {:ok, _} = Store.put(:agent, %{"id" => id, "name" => "legacy"})
    assert Map.get(AgentConfigs.get(id), :kind) == :standard
  end

  test "existing voice agents default to Realtime and persist native and routed Live models" do
    for kind <- ["voice", "host_voice"] do
      id = Ecto.UUID.generate()

      assert {:ok, _} =
               Store.put(:agent, %{
                 "id" => id,
                 "name" => kind,
                 "kind" => kind,
                 "provider" => "backplane",
                 "voice_model" => "openai/gpt-realtime"
               })

      agent = AgentConfigs.get(id)
      assert agent.voice_api == "backplane_realtime"

      assert {:error, changeset} =
               AgentConfigs.update(agent, %{voice_api: "openai_live", voice_model: "openai/"})

      assert changeset.errors[:voice_model]

      assert {:ok, agent} =
               AgentConfigs.update(agent, %{
                 voice_api: "openai_live",
                 voice_model: "openai/gpt-live-1.1"
               })

      assert :ok = Store.reload(:agent)
      assert AgentConfigs.get(id).voice_model == "openai/gpt-live-1.1"

      assert {:ok, _} =
               AgentConfigs.update(agent, %{
                 voice_api: "openai_live",
                 provider: "openai",
                 voice_model: "gpt-live-1.1",
                 voice: "quartz"
               })

      assert :ok = Store.reload(:agent)
      live_agent = AgentConfigs.get(id)

      assert %{voice_api: "openai_live", voice_model: "gpt-live-1.1", voice: "quartz"} =
               live_agent

      assert {:error, changeset} =
               AgentConfigs.update(live_agent, %{
                 voice_api: "backplane_realtime",
                 voice_model: "openai/gpt-realtime"
               })

      assert changeset.errors[:voice]
    end
  end

  test "legacy agent TOML discards the retired read-only setting" do
    id = Ecto.UUID.generate()
    path = Store.file_path(:agent)

    File.write!(path, """
    [[agents]]
    id = "#{id}"
    name = "legacy-read-only"
    enabled = false
    read_only = true
    """)

    assert :ok = Store.reload(:agent)
    assert {:ok, raw} = Store.get(:agent, id)
    refute Map.has_key?(raw, "read_only")

    agent = AgentConfigs.get(id)
    refute Map.has_key?(agent, :read_only)
    refute agent.enabled
    assert {:ok, updated} = AgentConfigs.update(agent, %{assistant_name: "Legacy Agent"})
    refute updated.enabled
    refute File.read!(path) =~ "read_only"
  end

  test "voice configuration survives create, update and TOML reload" do
    attrs = %{
      name: "voice",
      kind: :host_voice,
      provider: "backplane",
      voice_model: "openai/gpt-realtime",
      voice: "marin",
      voice_turn_detection: "semantic_vad",
      audio_mode: "host",
      host_audio_input_device: "input-device",
      host_audio_output_device: "output-device",
      host_audio_input_volume: 0,
      host_audio_output_volume: 65,
      voice_delegate: "builder"
    }

    assert {:ok, agent} = AgentConfigs.create(attrs)
    assert :ok = Store.reload(:agent)
    saved = AgentConfigs.get(agent.id)
    for {field, value} <- attrs, do: assert(Map.get(saved, field) == value)
    assert {:ok, updated} = AgentConfigs.update(saved, %{voice: "cedar"})
    assert :ok = Store.reload(:agent)
    assert AgentConfigs.get(agent.id) == updated
    assert {:ok, raw} = Store.get(:agent, agent.id)
    assert raw["kind"] == "host_voice"
    assert raw["voice_model"] == "openai/gpt-realtime"
    assert raw["host_audio_output_volume"] == 65

    assert {:ok, louder} = AgentConfigs.update(updated, %{browser_audio_output_volume: 180})
    assert louder.browser_audio_output_volume == 180
    assert louder.host_audio_output_volume == 65
    assert {:error, invalid} = AgentConfigs.update(louder, %{host_audio_output_volume: 180})
    assert Keyword.has_key?(invalid.errors, :host_audio_output_volume)
  end

  test "legacy preferences migrate to their saved endpoint and stay cleared across reload" do
    id = Ecto.UUID.generate()

    assert {:ok, _} =
             Store.put(:agent, %{
               "id" => id,
               "name" => "legacy-voice",
               "kind" => "voice",
               "provider" => "backplane",
               "voice_model" => "openai/gpt-realtime",
               "audio_mode" => "host",
               "audio_input_device" => "original-host-mic",
               "audio_output_volume" => 90
             })

    saved = AgentConfigs.get(id)
    assert saved.kind == :voice
    assert saved.audio_mode == "browser"
    assert saved.host_audio_input_device == "original-host-mic"
    assert saved.host_audio_output_volume == 90
    assert saved.browser_audio_input_device == nil

    assert {:ok, _} =
             AgentConfigs.update(saved, %{
               audio_mode: "browser",
               host_audio_input_device: nil,
               browser_audio_input_device: "new-browser-mic"
             })

    assert :ok = Store.reload(:agent)
    updated = AgentConfigs.get(id)
    assert updated.host_audio_input_device == nil
    assert updated.host_audio_output_volume == 90
    assert updated.browser_audio_input_device == "new-browser-mic"
  end

  test "the saved browser default speaker resolves to an unset override" do
    id = Ecto.UUID.generate()

    assert {:ok, _} =
             Store.put(:agent, %{
               "id" => id,
               "name" => "default-speaker",
               "kind" => "voice",
               "provider" => "backplane",
               "voice_model" => "openai/gpt-realtime",
               "audio_mode" => "browser",
               "audio_output_device" => "default",
               "host_audio_output_device" => "default"
             })

    saved = AgentConfigs.get(id)
    assert saved.browser_audio_output_device == nil
    assert saved.host_audio_output_device == "default"

    assert {:ok, selected} =
             AgentConfigs.update(saved, %{browser_audio_output_device: "specific-device"})

    assert selected.browser_audio_output_device == "specific-device"

    assert {:ok, default} =
             AgentConfigs.update(selected, %{browser_audio_output_device: "default"})

    assert default.browser_audio_output_device == nil
  end

  test "voice validation requires explicit routing and rejects arbitrary audio options" do
    changeset = AgentConfig.changeset(%AgentConfig{}, %{name: "voice", kind: "voice"})
    refute changeset.valid?
    assert Keyword.has_key?(changeset.errors, :provider)
    assert Keyword.has_key?(changeset.errors, :voice_model)

    changeset =
      AgentConfig.changeset(%AgentConfig{}, %{
        name: "voice",
        kind: "voice",
        provider: "backplane",
        voice_model: "plain-model",
        audio_mode: "remote",
        voice_turn_detection: "automatic",
        voice: "unvalidated"
      })

    for field <- [:voice_model, :audio_mode, :voice_turn_detection, :voice],
        do: assert(Keyword.has_key?(changeset.errors, field))
  end

  test "all saved Agent types reject changes while allowing ordinary edits" do
    kinds = [:standard, :voice, :host_voice]

    for kind <- kinds do
      assert {:ok, agent} =
               AgentConfigs.create(%{
                 name: "immutable-#{kind}",
                 kind: kind,
                 provider: "backplane",
                 voice_model: "openai/gpt-realtime"
               })

      for other <- kinds -- [kind] do
        assert {:error, changeset} =
                 AgentConfigs.update(agent, %{"kind" => to_string(other), "label" => "Changed"})

        assert changeset.errors[:kind] == {"cannot be changed", []}
        assert AgentConfigs.get(agent.id) == agent
      end

      assert {:ok, updated} = AgentConfigs.update(agent, %{kind: kind, label: "Updated"})
      assert updated.kind == kind
      assert updated.label == "Updated"
    end
  end

  test "voice kinds select their own endpoint and preserve the other profile" do
    for {kind, provided_mode, mode} <- [
          {:voice, "host", "browser"},
          {:host_voice, "browser", "host"}
        ] do
      assert {:ok, agent} =
               AgentConfigs.create(%{
                 name: "audio-#{kind}",
                 kind: kind,
                 provider: "backplane",
                 voice_model: "openai/gpt-realtime",
                 audio_mode: provided_mode,
                 host_audio_input_device: "host-mic",
                 browser_audio_input_device: "web-mic"
               })

      assert AgentConfig.voice?(agent)
      assert AgentConfig.host?(agent) == (kind == :host_voice)
      assert agent.audio_mode == mode
      assert agent.host_audio_input_device == "host-mic"
      assert agent.browser_audio_input_device == "web-mic"
    end
  end

  test "Device Voice Agent uniqueness includes disabled configurations and concurrent creation" do
    attrs = %{kind: :host_voice, provider: "backplane", voice_model: "openai/gpt-realtime"}

    results =
      1..4
      |> Task.async_stream(fn index ->
        AgentConfigs.create(Map.put(attrs, :name, "host-#{index}"))
      end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert [{:ok, host}] = Enum.filter(results, &match?({:ok, _}, &1))

    for {:error, changeset} <- results do
      assert changeset.errors[:kind] == {"a Device Voice Agent already exists", []}
    end

    assert {:ok, _} = AgentConfigs.update(host, %{enabled: false})
    assert {:error, changeset} = AgentConfigs.create(Map.put(attrs, :name, "another-host"))
    assert Keyword.has_key?(changeset.errors, :kind)

    assert {:ok, voice} = AgentConfigs.create(Map.merge(attrs, %{name: "voice", kind: :voice}))
    assert {:error, changeset} = AgentConfigs.update(voice, %{kind: :host_voice})
    assert Keyword.has_key?(changeset.errors, :kind)
    assert AgentConfigs.get(voice.id).kind == :voice
  end

  test "direct config writes and reloads reject type changes for the same ID" do
    assert {:ok, agent} = AgentConfigs.create(%{name: "immutable"})
    assert {:ok, raw} = Store.get(:agent, agent.id)
    changed = Map.put(raw, "kind", "voice")
    original = File.read!(Store.file_path(:agent))

    assert {:error, :immutable_agent_kind} = Store.put(:agent, changed)

    assert {:error, :immutable_agent_kind} =
             Store.merge_existing(:agent, agent.id, %{"kind" => "voice"})

    assert File.read!(Store.file_path(:agent)) == original
    assert {:ok, imported} = Formata.encode(%{"agents" => [changed]}, :toml)
    File.write!(Store.file_path(:agent), imported)
    assert {:error, {:invalid_entry, :immutable_agent_kind}} = Store.reload(:agent)
    assert AgentConfigs.get(agent.id) == agent
    File.write!(Store.file_path(:agent), original)
    assert :ok = Store.reload(:agent)
  end

  test "direct config writes and TOML imports cannot add a second Device Voice Agent" do
    assert {:ok, host} =
             AgentConfigs.create(%{
               name: "host",
               kind: :host_voice,
               provider: "backplane",
               voice_model: "openai/gpt-realtime"
             })

    assert {:ok, raw} = Store.get(:agent, host.id)
    duplicate = Map.merge(raw, %{"id" => Ecto.UUID.generate(), "name" => "duplicate-host"})
    original = File.read!(Store.file_path(:agent))
    assert {:error, :host_agent_exists} = Store.put(:agent, duplicate)
    assert File.read!(Store.file_path(:agent)) == original

    assert {:ok, imported} = Formata.encode(%{"agents" => [raw, duplicate]}, :toml)
    File.write!(Store.file_path(:agent), imported)
    assert {:error, {:invalid_entry, :host_agent_exists}} = Store.reload(:agent)
    assert [saved] = AgentConfigs.list()
    assert saved.id == host.id
    File.write!(Store.file_path(:agent), original)
    assert :ok = Store.reload(:agent)
  end

  test "Device Voice Agent imports require a UUID identity" do
    raw = %{"id" => "host", "name" => "host", "kind" => "host_voice"}
    assert {:error, :invalid_host_agent_id} = Store.put(:agent, raw)

    assert {:error, :invalid_host_agent_id} =
             Store.put(:agent, %{raw | "id" => "1234567890abcdef"})

    assert {:ok, imported} = Formata.encode(%{"agents" => [raw]}, :toml)
    File.write!(Store.file_path(:agent), imported)
    assert {:error, {:invalid_entry, :invalid_host_agent_id}} = Store.reload(:agent)
    assert AgentConfigs.list() == []
    File.write!(Store.file_path(:agent), "")
    assert :ok = Store.reload(:agent)
  end

  test "invalid Device Voice Agent configuration survives a cold start and default seeding" do
    entries =
      for index <- 1..2 do
        %{"id" => Ecto.UUID.generate(), "name" => "host-#{index}", "kind" => "host_voice"}
      end

    assert {:ok, imported} = Formata.encode(%{"agents" => entries}, :toml)
    File.write!(Store.file_path(:agent), imported)
    supervisor = Synapsis.Config.Store.Supervisor
    child = {Synapsis.Config.Store.Server, :agent}
    assert :ok = Supervisor.terminate_child(supervisor, child)
    assert {:ok, _pid} = Supervisor.restart_child(supervisor, child)
    assert AgentConfigs.list() == []
    assert :ok = AgentConfigs.seed_defaults()
    assert File.read!(Store.file_path(:agent)) == imported
    assert {:error, :invalid_config} = Store.put(:agent, %{"id" => "main", "name" => "main"})
    assert File.read!(Store.file_path(:agent)) == imported

    File.write!(Store.file_path(:agent), "")
    assert :ok = Store.reload(:agent)
    assert :ok = AgentConfigs.seed_defaults()
    assert AgentConfigs.get_by_name("main")
  end
end
