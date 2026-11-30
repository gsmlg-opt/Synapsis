defmodule SynapsisWeb.SkillLive.ShowTest do
  use SynapsisWeb.ConnCase

  alias Synapsis.Skills

  @document """
  ---
  name: review
  description: Review guide
  disable-model-invocation: true
  ---
  # Review guide

  Use the **checklist**.

  <button id="embedded-button">Example control</button>

  ![External illustration](https://example.test/illustration.png)
  """

  test "opens the skill document from Settings and separates YAML from rendered Markdown", %{
    conn: conn
  } do
    skill = create_skill(%{name: "review", system_prompt_fragment: @document})
    {:ok, index, _html} = live(conn, ~p"/settings/skills")
    render_async(index)

    assert grid_has_element?(
             index,
             "skills-table",
             "a[href='/settings/skills/#{skill.id}']",
             skill.name
           )

    {:ok, view, _html} = live(conn, ~p"/settings/skills/#{skill.id}")

    render_async(view)

    assert has_element?(view, "#skill-detail > h1", skill.name)
    assert has_element?(view, "#skill-detail a[href='/settings/skills']", "Back to Skills")

    assert has_element?(
             view,
             "nav[aria-label='Skill files'] button[aria-current=true]",
             "SKILL.md"
           )

    assert has_element?(view, "#frontmatter-heading", "YAML front matter")
    assert has_element?(view, "#skill-frontmatter code", "disable-model-invocation: true")
    assert has_element?(view, "#skill-markdown h1", "Review guide")
    assert has_element?(view, "#skill-markdown strong", "checklist")
    refute has_element?(view, "#skill-markdown", "disable-model-invocation")
    refute has_element?(view, "#skill-markdown img")
    refute has_element?(view, "#embedded-button")
    refute has_element?(view, "#skill-detail form")
    refute has_element?(view, "#skill-detail", "Assigned Agents")
  end

  @tag :tmp_dir
  test "switches between packaged files and returns to the entrypoint", %{
    conn: conn,
    tmp_dir: root
  } do
    dir = Path.join(root, "review")
    File.mkdir_p!(Path.join(dir, "references"))
    File.write!(Path.join(dir, "SKILL.md"), @document)
    File.write!(Path.join(dir, "references/list.md"), "## Checklist\n\n1. Read the patch.\n")
    File.write!(Path.join(dir, "sample.html"), "<b>Sample markup</b>")

    skill =
      create_skill(%{name: "review", config_overrides: %{"source" => "local", "root" => root}})

    {:ok, view, _} = live(conn, ~p"/settings/skills/#{skill.id}")
    render_async(view)

    select_file(view, "references/list.md")
    assert has_element?(view, "#skill-markdown h2", "Checklist")
    assert has_element?(view, "#skill-markdown ol li", "Read the patch.")
    assert has_element?(view, "button[aria-current=true]", "references/list.md")
    refute has_element?(view, "#skill-frontmatter")

    select_file(view, "sample.html")
    assert has_element?(view, "#skill-file-preview code", "<b>Sample markup</b>")
    refute has_element?(view, "#skill-file-preview b")

    render_click(view, "view_file", %{"path" => "../unlisted"})
    assert has_element?(view, "#skill-file-preview h2", "sample.html")

    select_file(view, "SKILL.md")
    assert has_element?(view, "#skill-markdown h1", "Review guide")
    assert has_element?(view, "#skill-frontmatter", "disable-model-invocation: true")
  end

  @tag :tmp_dir
  test "retries an unavailable source and shows the recovered document", %{
    conn: conn,
    tmp_dir: root
  } do
    skill =
      create_skill(%{name: "review", config_overrides: %{"source" => "local", "root" => root}})

    {:ok, view, _} = live(conn, ~p"/settings/skills/#{skill.id}")
    render_async(view)
    assert has_element?(view, "#skill-detail [role=alert]", "Could not load the skill contents")

    File.mkdir_p!(Path.join(root, "review"))
    File.write!(Path.join([root, "review", "SKILL.md"]), @document)
    view |> element("button[phx-click='retry_preview']") |> render_click()
    render_async(view)

    assert has_element?(view, "#skill-markdown h1", "Review guide")
    refute has_element?(view, "#skill-detail [role=alert]")
  end

  test "shows stored metadata separately for skills with a plain prompt fragment", %{conn: conn} do
    skill =
      create_skill(%{
        name: "plain",
        description: "Legacy skill",
        system_prompt_fragment: "Legacy text."
      })

    {:ok, view, _} = live(conn, ~p"/settings/skills/#{skill.id}")
    render_async(view)

    assert has_element?(view, "#frontmatter-heading", "Stored metadata (YAML)")
    assert has_element?(view, "#skill-frontmatter", "Legacy skill")
    assert has_element?(view, "#skill-markdown", "Legacy text.")
  end

  test "redirects unknown skill IDs to the Skills list", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/settings/skills"}}} =
             live(conn, ~p"/settings/skills/#{Ecto.UUID.generate()}")
  end

  defp create_skill(attrs) do
    {:ok, skill} = Skills.create(attrs)
    on_exit(fn -> Skills.delete(skill) end)
    skill
  end

  defp select_file(view, path) do
    view |> element("button[phx-click='view_file'][phx-value-path='#{path}']") |> render_click()
  end
end
