defmodule Synapsis.Backplane.SkillDiscoveryTest do
  use ExUnit.Case, async: false

  alias Synapsis.Backplane.{Connection, SkillDirectory, SkillDiscovery}
  alias Synapsis.{AgentConfigs, SkillReader, Skills}
  alias Gaoxy.Test.WebSocket
  @moduletag :tmp_dir

  alias Synapsis.Config.Store

  setup do
    bypass = Gaoxy.Test.open()

    {:ok, source} =
      Connection.create(%{
        name: "discovery-#{System.unique_integer([:positive])}",
        endpoint: Gaoxy.Test.url(bypass),
        connection_options: %{"enabled_surfaces" => ["skills"]},
        sync_on_start: false
      })

    {:ok, agent} =
      AgentConfigs.create(%{
        name: "remote-discovery-#{System.unique_integer([:positive])}",
        config: %{"backplane_skill_source_ids" => [source.id]}
      })

    on_exit(fn ->
      Store.delete(:agent, agent.id)
      Connection.delete(source)
    end)

    {:ok, snapshot} = SkillReader.snapshot(agent.id)
    %{bypass: bypass, source: source, agent: agent, snapshot: snapshot}
  end

  describe "push discovery" do
    test "streams the startup catalog, applies per-skill changes and resumes the generation",
         ctx do
      {:ok, _source} = Connection.update(ctx.source, %{credential: "fixture-bearer"})
      owner = self()
      fixture_id = Gaoxy.Test.info(ctx.bypass).fixture_id

      Gaoxy.Test.expect(
        ctx.bypass,
        "GET",
        "/skill-protocol/v1/events",
        fn conn ->
          [credential] = Plug.Conn.get_req_header(conn, "authorization")
          send(owner, {:subscribe, credential, URI.decode_query(conn.query_string)["generation"]})
          WebSocket.upgrade(conn, echo: false)
        end,
        times: 3
      )

      Gaoxy.Test.stub(ctx.bypass, "GET", "/skill-protocol/v1/resolve", fn conn ->
        Plug.Conn.send_resp(conn, 404, "")
      end)

      Gaoxy.Test.expect_once(ctx.bypass, "GET", "/skill-protocol/v1/catalog/entry", fn conn ->
        assert URI.decode_query(conn.query_string)["skill_id"] == "push-skill"
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer fixture-bearer"]
        json(conn, always_catalog([Map.put(descriptor("push-skill"), "revision", "rev-2")]))
      end)

      start_supervised!(SkillDirectory.Supervisor)
      assert_receive {:subscribe, "Bearer fixture-bearer", nil}, 2_000
      socket = await_websocket(fixture_id)

      publish(socket, %{
        "type" => "snapshot",
        "generation" => "g1",
        "catalog" => always_catalog([descriptor("push-skill")])
      })

      assert %{sources: [%{entries: [first]}], errors: %{}} =
               SkillDiscovery.always(ctx.agent.id, ctx.snapshot)

      assert first.revision == "rev-1"
      assert first.description =~ "Unavailable in the current skill catalog"
      assert {:error, :not_found} = SkillReader.read(ctx.snapshot, first.locator)

      publish(socket, %{
        "type" => "changed",
        "previous_generation" => "g1",
        "generation" => "g2",
        "skill_ids" => ["push-skill"]
      })

      await_catalog(ctx, "rev-2")
      assert :ok = WebSocket.close(socket)
      assert_receive {:subscribe, "Bearer fixture-bearer", "g2"}, 4_000
      socket = await_websocket(fixture_id)
      publish(socket, %{"type" => "unchanged", "generation" => "g2"})
      await_catalog(ctx, "rev-2")

      assert :ok = WebSocket.close(socket, 1008, "denied")
      source_id = ctx.source.id

      eventually(fn ->
        assert %{sources: [], errors: %{^source_id => :forbidden}} =
                 SkillDiscovery.always(ctx.agent.id, ctx.snapshot)
      end)

      {:ok, _source} = Connection.update(ctx.source, %{credential: "rotated-bearer"})
      assert_receive {:subscribe, "Bearer rotated-bearer", nil}, 2_000
      socket = await_websocket(fixture_id)

      publish(socket, %{
        "type" => "snapshot",
        "generation" => "g3",
        "catalog" => always_catalog([Map.put(descriptor("push-skill"), "revision", "rev-3")])
      })

      await_catalog(ctx, "rev-3")
    end

    test "falls back to the versioned HTTP view when the events endpoint is absent", ctx do
      Gaoxy.Test.expect_once(ctx.bypass, "GET", "/skill-protocol/v1/events", fn conn ->
        Plug.Conn.send_resp(conn, 404, "")
      end)

      Gaoxy.Test.expect_once(ctx.bypass, "GET", "/skill-protocol/v1/catalog", fn conn ->
        assert URI.decode_query(conn.query_string)["view"] == "always"
        json(conn, always_catalog([descriptor("legacy-server")]))
      end)

      start_supervised!(SkillDirectory.Supervisor)

      assert %{sources: [%{entries: [%{skill_id: "legacy-server"}]}], errors: %{}} =
               SkillDiscovery.always(ctx.agent.id, ctx.snapshot)
    end
  end

  describe "cloud skill discovery" do
    test "always metadata marks revisions absent from the global snapshot", ctx do
      original = Skills.list()

      Gaoxy.Test.expect_once(ctx.bypass, "GET", "/skill-protocol/v1/catalog", fn conn ->
        assert URI.decode_query(conn.query_string)["view"] == "always"

        json(conn, %{
          "protocol_version" => "1",
          "view" => "always",
          "data" => [descriptor("always"), descriptor("manual", true)],
          "next_cursor" => nil
        })
      end)

      assert %{sources: [%{entries: [entry], partial: false}], errors: %{}} =
               SkillDiscovery.always(ctx.agent.id, ctx.snapshot)

      assert entry.skill_id == "always"
      assert entry.description =~ "Unavailable in the current skill catalog"
      assert Skills.list() == original
      assert {:error, :not_found} = SkillReader.read(ctx.snapshot, entry.locator)
    end

    test "empty always catalog remains successful", ctx do
      Gaoxy.Test.expect_once(ctx.bypass, "GET", "/skill-protocol/v1/catalog", fn conn ->
        json(conn, %{
          "protocol_version" => "1",
          "view" => "always",
          "data" => [],
          "next_cursor" => nil
        })
      end)

      assert %{sources: [%{entries: []}], errors: errors} =
               SkillDiscovery.always(ctx.agent.id, ctx.snapshot)

      assert errors == %{}
    end

    test "an old server cannot silently supply its complete catalog", ctx do
      Gaoxy.Test.expect_once(ctx.bypass, "GET", "/skill-protocol/v1/catalog", fn conn ->
        json(conn, %{
          "protocol_version" => "1",
          "data" => [descriptor("all")],
          "next_cursor" => nil
        })
      end)

      assert %{sources: [], errors: errors} = SkillDiscovery.always(ctx.agent.id, ctx.snapshot)
      assert errors[ctx.source.id] == :unsupported_capability
    end

    test "search keeps exact references and globally available matching locators are readable",
         ctx do
      descriptor = descriptor("searchable")

      {:ok, record} =
        Skills.create(%{
          name: "searchable",
          config_overrides: %{
            "source" => "backplane",
            "backplane_source_id" => ctx.source.id,
            "external_id" => descriptor["skill_id"],
            "source_metadata" => descriptor
          }
        })

      on_exit(fn -> Store.delete(:skill, record.id) end)

      Gaoxy.Test.expect(ctx.bypass, "GET", "/skill-protocol/v1/search", fn conn ->
        params = URI.decode_query(conn.query_string)
        assert params["q"] == "quartzneedle"

        json(conn, %{
          "protocol_version" => "1",
          "view" => "search",
          "data" => [descriptor],
          "next_cursor" => "next"
        })
      end)

      assert {:ok, %{results: [hit], truncated: true, next_cursor: "next"}} =
               SkillDiscovery.search(ctx.agent.id, ctx.snapshot, ctx.source.id, "quartzneedle",
                 limit: 5
               )

      refute hit.readable
      assert hit.revision == "rev-1"
      assert hit.artifact_digest == descriptor["artifact_digest"]
      {:ok, current_snapshot} = SkillReader.snapshot(ctx.agent.id)

      assert {:ok, %{results: [%{readable: true}]}} =
               SkillDiscovery.search(
                 ctx.agent.id,
                 current_snapshot,
                 ctx.source.id,
                 "quartzneedle"
               )
    end

    test "unselected or disabled sources cannot be searched and never change assignments", ctx do
      assert {:error, :source_unavailable} =
               SkillDiscovery.search(ctx.agent.id, ctx.snapshot, Ecto.UUID.generate(), "query")

      {:ok, _} = Connection.update(ctx.source, %{enabled: false})

      assert {:error, :source_unavailable} =
               SkillDiscovery.search(ctx.agent.id, ctx.snapshot, ctx.source.id, "query")

      assert Skills.list_skill_ids(ctx.agent.id) == []
    end

    test "native search and reads use the published revision and its inventoried resource", ctx do
      alias Backplane.SkillProtocol.{Bundle, SkillRef, Wire}
      alias Synapsis.Agent.{Resolver, ContextBuilder}
      alias Synapsis.Agent.Tools.Skills, as: NativeSkills
      root = Path.join(ctx.tmp_dir, "search-target")
      File.mkdir_p!(Path.join(root, "references"))

      File.write!(
        Path.join(root, "SKILL.md"),
        "---\nname: search-target\ndescription: Search metadata\n---\nquartzneedle instructions\n"
      )

      File.write!(Path.join(root, "references/checklist.md"), "joint-checklist-v1\n")
      ref = %SkillRef{source_id: ctx.source.id, skill_id: "search-target", revision: "rev-1"}
      {:ok, bundle} = Bundle.pack(root, Path.join(ctx.tmp_dir, "bundle.tar.gz"), ref: ref)

      descriptor =
        Map.put(descriptor("search-target"), "artifact_digest", bundle.manifest.artifact_digest)

      owner = self()

      Gaoxy.Test.expect(ctx.bypass, "GET", "/skill-protocol/v1/catalog", fn conn ->
        params = URI.decode_query(conn.query_string)

        body = %{
          "protocol_version" => "1",
          "data" => [Map.delete(descriptor, "disable_model_invocation")],
          "next_cursor" => nil
        }

        body =
          if params["view"] == "always",
            do: body |> Map.put("view", "always") |> Map.put("data", []),
            else: body

        json(conn, body)
      end)

      Gaoxy.Test.expect(ctx.bypass, "GET", "/skill-protocol/v1/search", fn conn ->
        assert URI.decode_query(conn.query_string)["q"] == "quartzneedle"

        json(conn, %{
          "protocol_version" => "1",
          "view" => "search",
          "data" => [descriptor],
          "next_cursor" => nil
        })
      end)

      Gaoxy.Test.expect(ctx.bypass, "GET", "/skill-protocol/v1/resolve", fn conn ->
        assert URI.decode_query(conn.query_string)["revision"] == "rev-1"
        json(conn, Wire.manifest_map(bundle.manifest))
      end)

      artifact = File.read!(bundle.archive_path)

      Gaoxy.Test.expect(ctx.bypass, "GET", "/skill-protocol/v1/artifact", fn conn ->
        send(owner, :artifact_requested)
        Plug.Conn.send_resp(conn, 200, artifact)
      end)

      {:ok, synced} = Synapsis.Backplane.Sync.run(ctx.source.id)
      record_id = synced.artifacts["skill_ids"]["search-target"]
      assert is_binary(record_id)
      on_exit(fn -> Store.delete(:skill, record_id) end)
      resolved = Resolver.resolve(ctx.agent.name)
      prompt = ContextBuilder.build_system_prompt(:coding, agent_config: resolved)
      refute prompt =~ "quartzneedle"
      assert Skills.list_skill_ids(ctx.agent.id) == []

      context = %{
        snapshot: resolved.skill_snapshot,
        run_id: "native-read",
        incarnation: 1,
        catalog_revision: 1
      }

      operation = fn name, arguments ->
        %{
          tool_name: name,
          tool_revision: 2,
          arguments: arguments,
          run_id: "native-read",
          incarnation: 1,
          catalog_revision: 1,
          backend_context: context
        }
      end

      assert {:ok, %{structured: %{results: [%{readable: true} = selected]}}} =
               NativeSkills.execute(
                 operation.("synapsis::skills_search", %{
                   "query" => "quartzneedle",
                   "source_id" => ctx.source.id
                 })
               )

      refute_receive :artifact_requested

      assert {:ok, %{structured: %{content: body}}} =
               NativeSkills.execute(
                 operation.("synapsis::skills_read", %{"locator" => selected.locator})
               )

      assert body =~ "quartzneedle"
      assert_receive :artifact_requested

      assert {:ok, %{structured: %{content: "joint-checklist-v1\n"}}} =
               NativeSkills.execute(
                 operation.("synapsis::skills_read", %{
                   "locator" => selected.locator,
                   "resource" => "references/checklist.md"
                 })
               )

      assert_receive :artifact_requested
      assert selected.artifact_digest == bundle.manifest.artifact_digest
      assert selected.revision == "rev-1"
    end

    defp descriptor(name, manual \\ false) do
      %{
        "skill_id" => name,
        "name" => name,
        "description" => "Discovery metadata",
        "revision" => "rev-1",
        "artifact_digest" => "sha256:" <> String.duplicate("a", 64),
        "publication_status" => "ready",
        "disable_model_invocation" => manual
      }
    end

    defp json(conn, value), do: Plug.Conn.send_resp(conn, 200, Formata.JSON.encode!(value))
  end

  defp always_catalog(entries),
    do: %{"protocol_version" => "1", "view" => "always", "next_cursor" => nil, "data" => entries}

  defp await_websocket(fixture_id) do
    assert_receive {:gaoxy_test_event, ^fixture_id, _,
                    %{type: :websocket_established, session: socket}},
                   2_000

    socket
  end

  defp publish(socket, message), do: WebSocket.send(socket, :text, Formata.JSON.encode!(message))

  defp await_catalog(ctx, revision) do
    eventually(fn ->
      assert %{sources: [%{entries: [%{revision: ^revision}]}], errors: %{}} =
               SkillDiscovery.always(ctx.agent.id, ctx.snapshot)
    end)
  end

  defp eventually(assertion, attempts \\ 100)
  defp eventually(assertion, 0), do: assertion.()

  defp eventually(assertion, attempts) do
    assertion.()
  rescue
    ExUnit.AssertionError ->
      Process.sleep(20)
      eventually(assertion, attempts - 1)
  end
end
