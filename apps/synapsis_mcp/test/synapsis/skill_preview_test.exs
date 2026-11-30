defmodule Synapsis.SkillPreviewTest do
  use ExUnit.Case, async: false

  alias Backplane.SkillProtocol.{Bundle, SkillRef, Wire}
  alias Synapsis.Backplane.Connection
  alias Synapsis.{Skill, SkillPreview}

  @moduletag :tmp_dir
  @yaml """
  name: review
  description: Check changes
  disable-model-invocation: true
  """
  @body "# Review\n\nRead the checklist.\n"
  @raw "---\n" <> @yaml <> "---\n" <> @body

  test "keeps original YAML and Markdown separate, with a stored metadata fallback" do
    skill = %Skill{name: "review", system_prompt_fragment: @raw}
    assert {:ok, preview} = SkillPreview.load(skill)
    assert preview.files == [%{path: "SKILL.md"}]
    assert preview.frontmatter == {:original, String.trim_trailing(@yaml)}
    assert preview.body == @body

    assert {:ok, legacy} = SkillPreview.load(%{skill | system_prompt_fragment: "Legacy prompt"})
    assert {:stored, metadata} = legacy.frontmatter
    assert metadata =~ "name: review"
    assert legacy.body == "Legacy prompt"
  end

  test "loads local skill files relative to the persisted skill root", %{tmp_dir: root} do
    create_directory(root)
    skill = %Skill{name: "review", config_overrides: %{"source" => "local", "root" => root}}
    assert {:ok, preview} = SkillPreview.load(skill)
    assert preview.body == @body
    assert {:markdown, "# Checklist\n"} == SkillPreview.file(preview, "references/list.md")
    assert :not_found == SkillPreview.file(preview, "../secret")

    File.ln_s!(Path.join(root, "review"), Path.join(root, "redirect"))
    assert {:error, _} = SkillPreview.load(%{skill | name: "redirect"})
    assert {:error, _} = SkillPreview.load(%{skill | name: "../review"})
  end

  test "loads a pinned Backplane bundle once and previews its inventoried files", %{tmp_dir: root} do
    dir = create_directory(root)
    File.write!(Path.join(dir, "config.yml"), "mode: review")
    File.write!(Path.join(dir, "binary.dat"), <<0, 1>>)
    File.write!(Path.join(dir, "large.dat"), :binary.copy("z", 512 * 1024 + 1))

    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)
    ref = %SkillRef{source_id: connection.id, skill_id: "review", revision: "release/7"}
    archive = Path.join(root, "review.tar.gz")
    assert {:ok, bundle} = Bundle.pack(dir, archive, ref: ref)

    Gaoxy.Test.expect_once(bypass, "GET", "/skill-protocol/v1/resolve", fn conn ->
      assert URI.decode_query(conn.query_string) == %{
               "skill_id" => "review",
               "revision" => "release/7"
             }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Formata.JSON.encode!(Wire.manifest_map(bundle.manifest)))
    end)

    Gaoxy.Test.expect_once(bypass, "GET", "/skill-protocol/v1/artifact", fn conn ->
      Plug.Conn.send_resp(conn, 200, File.read!(archive))
    end)

    skill = %Skill{
      name: "review",
      enabled: false,
      config_overrides: %{
        "source" => "backplane",
        "backplane_source_id" => connection.id,
        "external_id" => "review",
        "source_metadata" => %{
          "revision" => ref.revision,
          "artifact_digest" => bundle.manifest.artifact_digest
        }
      }
    }

    assert {:ok, preview} = SkillPreview.load(skill)
    assert preview.frontmatter == {:original, String.trim_trailing(@yaml)}
    assert preview.body == @body

    assert Enum.map(preview.files, & &1.path) ==
             ["SKILL.md", "binary.dat", "config.yml", "large.dat", "references/list.md"]

    assert {:text, "mode: review", "yaml"} == SkillPreview.file(preview, "config.yml")
    assert {:markdown, "# Checklist\n"} == SkillPreview.file(preview, "references/list.md")
    assert :binary == SkillPreview.file(preview, "binary.dat")
    assert :too_large == SkillPreview.file(preview, "large.dat")
    assert :not_found == SkillPreview.file(preview, "outside.md")
  end

  test "previews legacy archive resources using the synchronized hash", %{tmp_dir: root} do
    dir = create_directory(root)
    archive = Path.join(root, "review.tar.gz")
    {:ok, bundle} = Bundle.pack(dir, archive)
    "sha256:" <> digest = bundle.manifest.artifact_digest

    bypass = Gaoxy.Test.open()
    connection = connection!(bypass)

    Gaoxy.Test.expect_once(bypass, "GET", "/skills/review/archive", fn conn ->
      Plug.Conn.send_resp(conn, 200, File.read!(archive))
    end)

    skill = %Skill{
      name: "review",
      config_overrides: %{
        "source" => "backplane",
        "backplane_source_id" => connection.id,
        "external_id" => "old-id",
        "source_metadata" => %{
          "source_kind" => "archive",
          "slug" => "review",
          "content_hash" => digest
        }
      }
    }

    assert {:ok, preview} = SkillPreview.load(skill)
    assert preview.frontmatter == {:original, String.trim_trailing(@yaml)}
    assert preview.body == @body
    assert {:markdown, "# Checklist\n"} == SkillPreview.file(preview, "references/list.md")
  end

  defp create_directory(root) do
    dir = Path.join(root, "review")
    File.mkdir_p!(Path.join(dir, "references"))
    File.write!(Path.join(dir, "references/list.md"), "# Checklist\n")
    File.write!(Path.join(dir, "SKILL.md"), @raw)
    dir
  end

  defp connection!(bypass) do
    {:ok, connection} =
      Connection.create(%{
        name: "preview-#{System.unique_integer([:positive])}",
        endpoint: Gaoxy.Test.url(bypass),
        sync_on_start: false
      })

    on_exit(fn -> Connection.delete(connection) end)
    connection
  end
end
