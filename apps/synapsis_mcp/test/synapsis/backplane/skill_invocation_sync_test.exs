defmodule Synapsis.Backplane.SkillInvocationSyncTest do
  use ExUnit.Case, async: false

  alias Synapsis.Backplane.{Connection, Sync}
  alias Synapsis.Skills

  test "refresh imports invocation flags from exact manifests and reuses them only for matching pins" do
    server = Gaoxy.Test.open()
    parent = self()
    digest = "sha256:" <> String.duplicate("a", 64)
    new_digest = "sha256:" <> String.duplicate("b", 64)

    {:ok, source} =
      Connection.create(%{
        name: "invocation-flags",
        endpoint: Gaoxy.Test.url(server),
        sync_on_start: false,
        connection_options: %{"enabled_surfaces" => ["skills"]}
      })

    on_exit(fn ->
      for skill <- Skills.list(), skill.config_overrides["backplane_source_id"] == source.id do
        Skills.delete(skill)
      end

      Connection.delete(source)
    end)

    {:ok, catalog} = Agent.start_link(fn -> {"release/1", digest} end)

    Gaoxy.Test.stub(server, "GET", "/skill-protocol/v1/catalog", fn conn ->
      {revision, current_digest} = Agent.get(catalog, & &1)

      json(conn, %{
        "protocol_version" => "1",
        "next_cursor" => nil,
        "data" => [
          descriptor("manual", revision, current_digest),
          descriptor("normal", "release/1", digest),
          %{"skill_id" => "pending", "name" => "pending", "publication_status" => "pending"}
        ]
      })
    end)

    Gaoxy.Test.stub(server, "GET", "/skill-protocol/v1/resolve", fn conn ->
      %{"skill_id" => id, "revision" => revision} = URI.decode_query(conn.query_string)
      send(parent, {:resolved, id, revision})
      metadata = if id == "manual", do: %{"disable-model-invocation" => true}, else: %{}
      json(conn, manifest(id, revision, digest, metadata))
    end)

    assert {:ok, %{status: "ready", artifacts: %{"skill_ids" => ids}}} = Sync.run(source.id)
    assert_receive {:resolved, "manual", "release/1"}
    assert_receive {:resolved, "normal", "release/1"}
    manual = Skills.get(ids["manual"])
    assert manual.config_overrides["source_metadata"]["disable_model_invocation"] == true

    assert Skills.get(ids["normal"]).config_overrides["source_metadata"][
             "disable_model_invocation"
           ] == false

    assert {:ok, %{status: "ready"}} = Sync.run(source.id)
    refute_received {:resolved, _, _}

    Agent.update(catalog, fn _ -> {"release/2", digest} end)
    assert {:ok, %{status: "ready"}} = Sync.run(source.id)
    assert_receive {:resolved, "manual", "release/2"}
    refute_received {:resolved, _, _}
    updated = Skills.get(ids["manual"])
    assert updated.config_overrides["source_metadata"]["revision"] == "release/2"

    Agent.update(catalog, fn _ -> {"release/2", new_digest} end)
    assert {:ok, %{status: "degraded", last_error: error}} = Sync.run(source.id)
    assert error =~ "skill_manifest_digest_mismatch"
    assert_receive {:resolved, "manual", "release/2"}
    refute_received {:resolved, _, _}
    assert Skills.get(ids["manual"]).config_overrides == updated.config_overrides
  end

  defp descriptor(id, revision, digest) do
    %{
      "skill_id" => id,
      "name" => id,
      "revision" => revision,
      "artifact_digest" => digest,
      "publication_status" => "ready"
    }
  end

  defp manifest(id, revision, digest, metadata) do
    %{
      "protocol_version" => "1",
      "profile" => "backplane.skill-bundle.v1",
      "skill_id" => id,
      "revision" => revision,
      "root" => id,
      "entrypoint" => "SKILL.md",
      "document_metadata" => metadata,
      "artifact_format" => "tar+gzip",
      "artifact_digest" => digest,
      "compressed_bytes" => 0,
      "unpacked_bytes" => 0,
      "files" => [],
      "required_capabilities" => []
    }
  end

  defp json(conn, value) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Formata.JSON.encode!(value))
  end
end
