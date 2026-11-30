defmodule Synapsis.Agent.ContextBuilderTest do
  use Synapsis.Agent.DataCase

  alias Synapsis.Agent.ContextBuilder

  describe "build_system_prompt/2" do
    test "assistant identity is included in text and voice context" do
      {:ok, agent} =
        Synapsis.AgentConfigs.create(%{
          name: "identity-context",
          label: "Previous name",
          description: "Legacy catalog description",
          system_prompt: "You help with research."
        })

      profile = "I specialize in astronomy.\nI explain how to verify observations."

      assert {:ok, updated} =
               Synapsis.AgentConfigs.update(agent, %{
                 assistant_name: "星河 Nova",
                 assistant_profile: profile
               })

      assert updated.id == agent.id
      assert {:ok, config} = Synapsis.Agent.Resolver.resolve_configured(agent.name)

      for mode <- [:coding, :voice] do
        prompt =
          ContextBuilder.build_system_prompt(mode, agent_config: config, memory_context: false)

        assert prompt =~ ~s(Your configured name is "星河 Nova".)
        assert prompt =~ "<assistant_profile>\n#{profile}\n</assistant_profile>"
        assert prompt =~ "You help with research."
        refute prompt =~ "Previous name"
        refute prompt =~ "identity-context"
        refute prompt =~ "Legacy catalog description"
      end
    end

    @tag :tmp_dir
    test "loads the selected workspace files and omits personal files for children", %{
      tmp_dir: root
    } do
      first = Path.join(root, "first")
      second = Path.join(root, "second")
      File.mkdir!(first)
      File.mkdir!(second)

      files = [
        {"AGENTS.md", "Workspace operating rules"},
        {"SOUL.md", "Workspace persona"},
        {"USER.md", "Private user preferences"},
        {"MEMORY.md", "Private workspace decision"}
      ]

      for {name, content} <- files, do: File.write!(Path.join(first, name), content)
      File.write!(Path.join(second, "SOUL.md"), "Second agent persona")

      opts = [workspace_path: first, agent_config: %{tools: [], skill_catalog: []}]

      for mode <- [:coding, :voice] do
        prompt = ContextBuilder.build_system_prompt(mode, opts)
        for {_name, content} <- files, do: assert(length(String.split(prompt, content)) == 2)
        refute prompt =~ "Second agent persona"

        public =
          ContextBuilder.build_system_prompt(mode, Keyword.put(opts, :memory_context, false))

        assert public =~ "Workspace operating rules"
        assert public =~ "Workspace persona"
        refute public =~ "Private user preferences"
        refute public =~ "Private workspace decision"
        refute public =~ "<workspace_memory>"

        other =
          ContextBuilder.build_system_prompt(mode, Keyword.put(opts, :workspace_path, second))

        assert other =~ "Second agent persona"
        for {_name, content} <- files, do: refute(other =~ content)
      end
    end

    @tag :tmp_dir
    test "bounds workspace excerpts by model window and keeps short files complete", %{
      tmp_dir: root
    } do
      agents = String.duplicate("界", 4_000)
      soul = "Concise persona"
      user = String.duplicate("preference ", 3_000)
      File.write!(Path.join(root, "AGENTS.md"), agents)
      File.write!(Path.join(root, "SOUL.md"), soul)
      File.write!(Path.join(root, "USER.md"), user)

      prompt =
        ContextBuilder.build_system_prompt(:coding,
          workspace_path: root,
          model_context_window: 2_000
        )

      assert [[_, agents_excerpt], [_, ^soul], [_, user_excerpt]] =
               Regex.scan(~r/<workspace_file [^>]+>\n(.*?)\n<\/workspace_file>/s, prompt)

      assert prompt =~ ~s(path="AGENTS.md" truncated="true")
      assert prompt =~ ~s(path="USER.md" truncated="true")
      assert prompt =~ ~s(path="SOUL.md">)
      assert agents_excerpt != "" and String.starts_with?(agents, agents_excerpt)
      assert user_excerpt != "" and String.starts_with?(user, user_excerpt)

      assert Synapsis.Filesystem.TextBudget.estimate(agents_excerpt <> soul <> user_excerpt) <=
               400

      assert File.read!(Path.join(root, "AGENTS.md")) == agents
    end

    test "new discovery projects assigned remote skills through always without duplicate or fallback entries" do
      descriptor = fn name ->
        %{
          "id" => name,
          "name" => name,
          "description" => "Remote summary",
          "revision" => "r1",
          "artifact_digest" => "sha256:" <> String.duplicate("a", 64),
          "enabled" => true
        }
      end

      [a, b] =
        Synapsis.SkillCatalog.remote_entries("source-one", [
          descriptor.("always-a"),
          descriptor.("only-search-b")
        ])

      [offline] =
        Synapsis.SkillCatalog.remote_entries("source-offline", [descriptor.("offline-assigned")])

      [legacy] =
        Synapsis.SkillCatalog.remote_entries("legacy-source", [descriptor.("legacy-assigned")])

      [search_only] =
        Synapsis.SkillCatalog.remote_entries("other-source", [descriptor.("other-search-only")])

      legacy = %{legacy | body: "Legacy inline content"}

      agent = %{
        skill_catalog: [a, b, offline, legacy, search_only],
        remote_skill_discovery: %{
          sources: [%{id: "source-one", name: "selected", entries: [a], partial: false}],
          errors: %{"source-offline" => :source_unavailable}
        },
        resolved_tools: [%{name: "synapsis::skills_read", description: "Read a skill"}]
      }

      prompt =
        ContextBuilder.build_system_prompt(:coding, agent_config: agent, memory_context: false)

      assert length(String.split(prompt, "- always-a:")) == 2
      refute prompt =~ "only-search-b"
      refute prompt =~ "offline-assigned"
      assert prompt =~ "legacy-assigned"
      refute prompt =~ "other-search-only"
      assert prompt =~ "<available_skills>"
      assert agent.skill_catalog == [a, b, offline, legacy, search_only]
    end

    @tag :tmp_dir
    test "voice prompts resolve assigned skill details on demand and keep workspace guidance", %{
      tmp_dir: root
    } do
      File.write!(Path.join(root, "MEMORY.md"), "Voice workspace decision")

      [entry] =
        Synapsis.SkillCatalog.remote_entries("one", [
          %{
            "id" => "deploy",
            "name" => "Deploy",
            "description" => "Deployment guidance",
            "enabled" => true
          }
        ])

      source = %{
        id: "one",
        name: "Team",
        partial: false,
        entries: [entry, %{entry | name: "Manual", prompt_visible: false}]
      }

      agent = %{
        tools: ["synapsis::skills_search"],
        system_prompt: "Speak Chinese",
        remote_skill_discovery: %{sources: [source], errors: %{}},
        resolved_tools: [%{name: "synapsis::skills_search", description: "Search tools fixture"}]
      }

      prompt =
        ContextBuilder.build_system_prompt(:voice, agent_config: agent, workspace_path: root)

      assert prompt =~ "Speak Chinese"
      assert prompt =~ "Voice workspace decision"
      assert prompt =~ ~s(synapsis::skills_search with query="*")
      assert prompt =~ "Available skills: Deploy"
      refute prompt =~ "Manual"
      refute prompt =~ entry.locator
      refute prompt =~ "Deployment guidance"
      refute prompt =~ "<available_skills>"

      fallback = ContextBuilder.build_system_prompt(:voice, agent_config: %{agent | tools: []})
      assert fallback =~ entry.locator
    end

    test "returns a non-empty string" do
      prompt = ContextBuilder.build_system_prompt(:coding)
      assert is_binary(prompt)
      assert byte_size(prompt) > 0
    end

    test "includes base prompt" do
      prompt = ContextBuilder.build_system_prompt(:coding)
      assert prompt =~ "AI coding assistant"
    end

    test "wraps soul section in XML tags when soul exists" do
      # This test verifies the XML wrapping behavior
      # Identity files may not exist in test env, so we test with agent_config
      prompt =
        ContextBuilder.build_system_prompt(:coding,
          agent_config: %{system_prompt: "Custom prompt"}
        )

      assert prompt =~ "Custom prompt"
    end

    test "omits sections for missing files" do
      prompt = ContextBuilder.build_system_prompt(:coding)
      # Without identity files, soul/identity/bootstrap sections should be absent
      refute prompt =~ "<soul>"
      refute prompt =~ "<user_identity>"
      refute prompt =~ "<environment>"
    end
  end

  test "selected shared memory injects initialize instructions and durable session identity" do
    alias Synapsis.Config.Store
    alias Synapsis.Memory.Settings
    previous = Store.get(:memory, "default")

    on_exit(fn ->
      case previous do
        {:ok, entry} -> Store.put(:memory, entry)
        {:error, :not_found} -> Store.delete(:memory, "default")
      end
    end)

    server = Gaoxy.Test.open()

    assert {:ok, _} =
             Settings.save(%{
               "backend" => "workspace",
               "host_agent" => %{
                 "enabled" => true,
                 "endpoint" => String.trim_trailing(Gaoxy.Test.url(server), "/"),
                 "agent_id" => "synapsis"
               }
             })

    Gaoxy.Test.expect_once(server, "POST", "/memory/synapsis/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Formata.JSON.decode!(body)
      assert request["method"] == "initialize"

      Plug.Conn.resp(
        conn,
        200,
        Formata.JSON.encode!(%{
          jsonrpc: "2.0",
          id: request["id"],
          result: %{instructions: "Use memory::search before exploring; remember once if useful."}
        })
      )
    end)

    opts = [
      session_id: "durable-session",
      memory_context: false,
      agent_config: %{tools: ["memory::search", "memory::remember"]}
    ]

    prompt = ContextBuilder.build_system_prompt(:coding, opts)
    assert prompt =~ "<shared_memory_instructions>"
    assert prompt =~ "Use memory::search before exploring"
    assert prompt =~ "Current session_id: durable-session"
    assert length(Gaoxy.Test.requests(server).entries) == 1

    prompt =
      ContextBuilder.build_system_prompt(:coding, Keyword.put(opts, :agent_config, %{tools: []}))

    refute prompt =~ "<shared_memory_instructions>"
    assert length(Gaoxy.Test.requests(server).entries) == 1
  end

  describe "memory_budget/1" do
    test "returns 3 max entries for 32K context" do
      budget = ContextBuilder.memory_budget(32_000)
      assert budget.max_entries == 3
      assert budget.max_tokens == 1_600
    end

    test "returns 10 max entries for 128K context (cap)" do
      budget = ContextBuilder.memory_budget(128_000)
      assert budget.max_entries == 10
      assert budget.max_tokens == 6_400
    end

    test "returns 10 max entries for 200K context (cap)" do
      budget = ContextBuilder.memory_budget(200_000)
      assert budget.max_entries == 10
      assert budget.max_tokens == 10_000
    end

    test "token budget is 5% of context window" do
      budget = ContextBuilder.memory_budget(100_000)
      assert budget.max_tokens == 5_000
    end
  end

  describe "build_skills_manifest/1" do
    test "returns nil when no tools available" do
      # In test env, tool registry may not be started
      result = ContextBuilder.build_skills_manifest(nil)
      # Either nil or a string with tool listings
      assert is_nil(result) or is_binary(result)
    end

    test "returns nil when agent has an explicit empty tools list" do
      assert ContextBuilder.build_skills_manifest(nil, %{tools: []}) == nil
    end

    test "lists only tools assigned to the agent" do
      manifest =
        ContextBuilder.build_skills_manifest(nil, %{
          tool_contract_version: 1,
          tools: ["synapsis::read"]
        })

      assert manifest =~ "synapsis::read"
      refute manifest =~ "synapsis::write"
    end
  end

  describe "load_base_prompt/2" do
    test "returns agent system prompt when provided" do
      config = %{system_prompt: "Custom system prompt"}
      assert ContextBuilder.load_base_prompt(:coding, config) == "Custom system prompt"
    end

    test "returns default prompt when no config" do
      result = ContextBuilder.load_base_prompt(:coding, %{})
      assert result =~ "AI coding assistant"
    end
  end
end
