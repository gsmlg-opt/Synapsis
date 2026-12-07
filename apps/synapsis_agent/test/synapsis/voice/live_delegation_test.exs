defmodule Synapsis.Voice.LiveDelegationTest do
  use ExUnit.Case, async: false

  alias Synapsis.{AgentConfigs, Sessions}
  alias Synapsis.Agent.Resolver
  alias Synapsis.Agent.Runtime.{ProviderMessages, SessionAdapter}
  alias Synapsis.Agent.Tools.MCPSources
  alias Synapsis.Provider.Registry
  alias Synapsis.Provider.TestSupport.ResponsesFixture
  alias Synapsis.Voice.LiveDelegation

  @moduletag :tmp_dir
  @wait 10_000
  @task "Read the label on the attached image"
  @result "The green label reads North"
  @png "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aU3sAAAAASUVORK5CYII="

  setup %{tmp_dir: dir} do
    fixture = Gaoxy.Test.open()
    tag = System.unique_integer([:positive])
    provider = "live-delegate-fixture-#{tag}"

    config = %{
      type: "openai_responses",
      api_key: "fixture-key",
      base_url: Gaoxy.Test.url(fixture)
    }

    Registry.register(provider, config)

    {:ok, child} =
      AgentConfigs.create(%{
        name: "live-inspector-#{tag}",
        provider: provider,
        model: "child-vision-model",
        system_prompt: "Inspect labels from the delegate workspace.",
        tools: ["list_agents"],
        tool_contract_version: 1,
        config: %{"workspace_path" => dir}
      })

    {:ok, voice} =
      AgentConfigs.create(%{
        name: "live-voice-#{tag}",
        kind: :voice,
        voice_api: "openai_live",
        provider: provider,
        voice_model: "gpt-live-1.1",
        voice_delegate: child.name,
        tools: ["spawn_agent", "list_agents"],
        tool_contract_version: 1,
        config: %{"workspace_path" => dir}
      })

    {:ok, session} = Sessions.create(voice.name, %{config: %{"memory_context" => false}})

    on_exit(fn ->
      Sessions.delete(session.id)
      AgentConfigs.delete(voice)
      AgentConfigs.delete(child)
      Registry.unregister(provider)
    end)

    epoch = make_ref()

    adapter =
      start_supervised!(
        {SessionAdapter, session_id: session.id, owner: self(), epoch: epoch, voice: true}
      )

    assert_receive {:runtime_roster, ^epoch, %{agents: []}}, @wait
    {:ok, agent} = Resolver.resolve_configured(voice.name, session.config)
    {:ok, agent} = MCPSources.refresh(agent)

    context = %{
      session: session,
      agent: Map.put(agent, :model, agent.voice_model),
      provider_config: config,
      project_path: dir,
      system_prompt: "Private voice instructions",
      voice_session: self(),
      input_context: nil,
      messages: [],
      live_adapter: adapter
    }

    %{fixture: fixture, context: context}
  end

  test "the saved standard Agent receives the image and task once and returns its actual result",
       %{fixture: fixture, context: context} do
    test = self()

    Gaoxy.Test.expect_once(fixture, "POST", "/v1/responses", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:child_request, JSON.decode!(body), self()})

      receive do
        :return_result ->
          ResponsesFixture.send_sse(conn, [
            ResponsesFixture.text_delta(@result),
            ResponsesFixture.completed()
          ])
      after
        15_000 -> raise "child result was never requested"
      end
    end)

    {[], content, images} =
      ProviderMessages.reference_images([], [
        %{type: :text, text: @task},
        %{type: :image, media_type: "image/png", data: @png, path: "label.png"}
      ])

    submit = fn ->
      LiveDelegation.submit(context, "generation-a", "d1", content, images, self())
    end

    assert :ok = submit.()
    assert_receive {:child_request, request, child_handler}, @wait
    assert request["model"] == "child-vision-model"
    assert request["instructions"] =~ "Inspect labels from the delegate workspace."
    refute request["instructions"] =~ "Private voice instructions"
    assert Enum.map(request["tools"], & &1["name"]) == ["list_agents"]

    parts =
      for %{"role" => "user", "content" => content} <- request["input"],
          part <- List.wrap(content),
          do: part

    assert %{"type" => "input_text", "text" => @task} in parts

    assert Enum.any?(
             parts,
             &match?(
               %{"type" => "input_image", "image_url" => "data:image/png;base64," <> @png},
               &1
             )
           )

    assert :ok = submit.()
    send(child_handler, :return_result)
    assert_receive {:live_delegation_result, "generation-a", "d1", {:ok, @result}}, @wait
    assert :ok = submit.()
    assert [%{status: :completed}] = SessionAdapter.snapshot(context.live_adapter).agents
    refute_receive {:live_delegation_result, "generation-a", "d1", _}, 150
    Gaoxy.Test.verify!(fixture)
  end

  test "missing spawn permission, target, or task is rejected before admission", %{
    context: context
  } do
    no_spawn = put_in(context.agent.tools, ["list_agents"])
    no_target = put_in(context.agent.voice_delegate, nil)

    for invalid <- [no_spawn, no_target] do
      assert {:error, :voice_delegate_unavailable} =
               LiveDelegation.submit(invalid, "g", "d", @task, %{}, self())
    end

    assert {:error, :voice_delegate_missing_context} =
             LiveDelegation.submit(context, "g", "d", " ", %{}, self())

    assert SessionAdapter.snapshot(context.live_adapter).agents == []
  end

  test "a child's requested tools cannot exceed the voice Agent's grants", %{
    context: context,
    fixture: fixture
  } do
    # The saved delegate requests list_agents. The parent only grants spawn_agent.
    context = put_in(context.agent.tools, ["spawn_agent"])
    assert :ok = LiveDelegation.submit(context, "g", "forbidden", @task, %{}, self())

    assert_receive {:live_delegation_result, "g", "forbidden", {:error, :voice_delegate_failed}},
                   @wait

    # No HTTP expectation is installed: a provider call would fail verification.
    Gaoxy.Test.verify!(fixture)
  end
end
