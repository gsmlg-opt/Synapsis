defmodule SynapsisWeb.AgentLive.FilesTest do
  use SynapsisWeb.ConnCase

  alias Synapsis.AgentConfigs
  import SynapsisWeb.ReactFormHelpers

  @moduletag :tmp_dir

  test "Workspace contains the file editor and saves each Markdown file for the selected Agent",
       %{
         conn: conn,
         tmp_dir: tmp
       } do
    root = Path.join(tmp, "first")
    other_root = Path.join(tmp, "second")
    first = agent(root)
    second = agent(other_root)

    {:ok, view, _} = live(conn, ~p"/agent/agents/#{first.id}/config")
    path = ~p"/agent/agents/#{first.id}/config/workspace"
    refute has_element?(view, "nav[aria-label='Agent settings'] button", "Files")
    view |> element("nav button[phx-value-tab=workspace]", "Workspace") |> render_click()
    assert_patch(view, path)
    refute File.exists?(root)

    assert has_element?(
             view,
             "[data-form-id='agent-config-form'] input[name='agent[workspace_path]']"
           )

    assert has_element?(view, "#agent-files #agent-file-form")

    for name <- ~w(AGENTS.md SOUL.md USER.md MEMORY.md) do
      choose_file(view, name)
      content = "# #{name}\n\n配置 #{name}\n"
      form(view, "#agent-file-form", file: %{content: content}) |> render_submit()
      assert File.read!(Path.join(root, name)) == content
    end

    {:ok, reopened, _} = live(conn, path)
    choose_file(reopened, "MEMORY.md")
    assert has_element?(reopened, "#agent-file-content", "配置 MEMORY.md")
    assert AgentConfigs.get(first.id).config == first.config

    {:ok, other, _} = live(conn, ~p"/agent/agents/#{second.id}/config/workspace")
    choose_file(other, "MEMORY.md")
    refute has_element?(other, "#agent-file-content", "配置 MEMORY.md")
    refute File.exists?(other_root)
  end

  test "the former Files link opens the Agent's Workspace", %{conn: conn, tmp_dir: root} do
    selected = agent(root)
    path = ~p"/agent/agents/#{selected.id}/config/workspace"

    assert {:error, {:live_redirect, %{to: ^path}}} =
             live(conn, ~p"/agent/agents/#{selected.id}/config/files")
  end

  test "an empty Workspace links to Management to initialize the selected Agent's files", %{
    conn: conn,
    tmp_dir: tmp
  } do
    root = Path.join(tmp, "selected")
    other_root = Path.join(tmp, "other")
    selected = agent(root)
    agent(other_root)
    workspace = ~p"/agent/agents/#{selected.id}/config/workspace"
    management = ~p"/agent/agents/#{selected.id}/config/management"

    {:ok, view, _} = live(conn, workspace)
    refute File.exists?(root)

    view |> element("#agent-files a[href='#{management}']", "Management") |> render_click()
    assert_patch(view, management)
    review_workspace(view)

    for name <- ~w(AGENTS.md SOUL.md USER.md MEMORY.md BOOTSTRAP.md) do
      assert has_element?(view, "#workspace-initialization-preview code", name)
    end

    view |> element("#agent-workspace-setup button", "Cancel") |> render_click()
    refute File.exists?(root)
    assert initialize_workspace(view) =~ "Workspace files initialized."
    assert File.regular?(Path.join(root, "BOOTSTRAP.md"))

    assert has_element?(
             view,
             "#workspace-first-conversation",
             "First private conversation pending"
           )

    assert has_element?(
             view,
             "#workspace-first-conversation a[href$='/config']",
             "Agent settings"
           )

    refute has_element?(view, "#workspace-onboarding-chat")

    for {name, heading} <- [
          {"AGENTS.md", "# Agent instructions"},
          {"SOUL.md", "# Persona"},
          {"USER.md", "# User preferences"},
          {"MEMORY.md", "# Memory"}
        ] do
      assert File.read!(Path.join(root, name)) =~ heading
    end

    assert {:ok, []} = Synapsis.Sessions.list(selected.name)
    refute File.exists?(other_root)

    view |> element("nav button[phx-value-tab=workspace]", "Workspace") |> render_click()
    assert_patch(view, workspace)
    assert has_element?(view, "#agent-file-content", "# Agent instructions")
  end

  test "initialization for a disabled Agent fills gaps and preserves edited and empty files", %{
    conn: conn,
    tmp_dir: root
  } do
    selected = agent(root, %{enabled: false})
    {:ok, view, _} = live(conn, ~p"/agent/agents/#{selected.id}/config/management")
    assert initialize_workspace(view) =~ "Workspace files initialized."
    assert has_element?(view, "#workspace-first-conversation", "Enable this Agent")
    refute has_element?(view, "#workspace-onboarding-chat")

    File.write!(Path.join(root, "AGENTS.md"), "Keep local instructions\n")
    File.write!(Path.join(root, "USER.md"), "")
    File.rm!(Path.join(root, "SOUL.md"))

    assert initialize_workspace(view) =~ "Workspace files initialized."
    assert File.read!(Path.join(root, "AGENTS.md")) == "Keep local instructions\n"
    assert File.read!(Path.join(root, "USER.md")) == ""
    assert File.read!(Path.join(root, "SOUL.md")) =~ "# Persona"
    refute AgentConfigs.get(selected.id).enabled
    assert {:ok, []} = Synapsis.Sessions.list(selected.name)
  end

  test "confirmed initialization upgrades legacy templates and finishing persists across visits",
       %{
         conn: conn,
         tmp_dir: root
       } do
    selected = agent(root, %{provider: "fixture-text", model: "fixture-model"})
    path = ~p"/agent/agents/#{selected.id}/config/management"
    user_path = Path.join(root, "USER.md")
    File.write!(user_path, "# User preferences\n")
    {:ok, view, _} = live(conn, path)
    review_workspace(view)
    assert File.read!(user_path) == "# User preferences\n"
    confirm_workspace(view)
    refute File.read!(user_path) == "# User preferences\n"

    assert has_element?(
             view,
             "#workspace-onboarding-chat[href='/agent/agents/#{selected.name}/sessions']"
           )

    assert has_element?(view, "#workspace-first-conversation", "Choose New Session")

    {:ok, reopened, _} = live(conn, path)
    assert has_element?(reopened, "#workspace-first-conversation")
    guide = Path.join(root, "BOOTSTRAP.md")
    File.write!(guide, "Revised first conversation guide")
    reopened |> element("#finish-workspace-setup") |> render_click()
    assert has_element?(reopened, "#agent-workspace-setup [role=alert]", "BOOTSTRAP.md changed")
    assert File.read!(guide) == "Revised first conversation guide"

    assert has_element?(
             reopened,
             "#workspace-first-conversation pre",
             "Revised first conversation guide"
           )

    File.write!(user_path, "Agreed user preferences")
    reopened |> element("#finish-workspace-setup") |> render_click()
    assert has_element?(reopened, "#workspace-setup-complete")
    refute has_element?(reopened, "#finish-workspace-setup")
    refute File.exists?(guide)
    assert File.read!(user_path) == "Agreed user preferences"

    {:ok, completed, _} = live(conn, path)
    assert has_element?(completed, "#workspace-setup-complete")
    initialize_workspace(completed)
    assert has_element?(completed, "#workspace-setup-complete")
    refute File.exists?(guide)
    assert {:ok, []} = Synapsis.Sessions.list(selected.name)
  end

  test "pending voice onboarding links to that Agent and explains how to start the call", %{
    conn: conn,
    tmp_dir: tmp
  } do
    for {kind, guidance} <- [
          {:voice, "Choose New Session and then Start call"},
          {:host_voice, "Open the device conversation and select Start call"}
        ] do
      selected =
        agent(Path.join(tmp, to_string(kind)), %{
          kind: kind,
          provider: "openai",
          voice_model: "openai/gpt-realtime"
        })

      {:ok, view, _} = live(conn, ~p"/agent/agents/#{selected.id}/config/management")
      initialize_workspace(view)

      assert has_element?(
               view,
               "#workspace-onboarding-chat[href='/agent/agents/#{selected.name}/sessions']"
             )

      assert has_element?(view, "#workspace-first-conversation", guidance)
      assert {:ok, []} = Synapsis.Sessions.list(selected.name)
    end
  end

  test "Management reports a workspace directory failure", %{conn: conn, tmp_dir: tmp} do
    root = Path.join(tmp, "regular-file")
    File.write!(root, "Keep this file")
    selected = agent(root)
    {:ok, view, _} = live(conn, ~p"/agent/agents/#{selected.id}/config/management")

    assert initialize_workspace(view) =~ "Unable to initialize workspace files in #{root}"
    assert File.read!(root) == "Keep this file"
  end

  test "preview and reset work on drafts and a stale save preserves the disk edit", %{
    conn: conn,
    tmp_dir: root
  } do
    selected = agent(root)
    path = Path.join(root, "AGENTS.md")
    File.write!(path, "Original instructions")
    {:ok, view, _} = live(conn, ~p"/agent/agents/#{selected.id}/config/workspace")

    draft = "# Draft instructions"
    form(view, "#agent-file-form", file: %{content: draft}) |> render_change()
    choose_file(view, "SOUL.md")
    choose_file(view, "AGENTS.md")
    view |> element("button", "Preview") |> render_click()
    assert has_element?(view, "#agent-file-preview h1", "Draft instructions")
    assert File.read!(path) == "Original instructions"

    view |> element("button", "Reset") |> render_click()
    assert has_element?(view, "#agent-file-content", "Original instructions")

    File.write!(path, "Saved in another editor")
    form(view, "#agent-file-form", file: %{content: draft}) |> render_submit()
    assert File.read!(path) == "Saved in another editor"
    assert has_element?(view, "#agent-file-content", draft)
    assert has_element?(view, "#agent-files [role=alert]", "changed on disk")

    view |> element("#agent-files button", "Refresh") |> render_click()
    assert has_element?(view, "#agent-file-content", "Saved in another editor")
  end

  test "file saves use the saved workspace and a directory save switches the editor in place", %{
    conn: conn,
    tmp_dir: root
  } do
    selected = agent(root)
    new_root = Path.join(root, "next-workspace")
    File.write!(Path.join(root, "AGENTS.md"), "Saved workspace instructions")
    path = ~p"/agent/agents/#{selected.id}/config/workspace"
    {:ok, view, _} = live(conn, path)

    react_form_change(view, "agent-config-form", %{"agent" => %{"workspace_path" => new_root}})

    assert has_element?(view, "#agent-file-content", "Saved workspace instructions")
    form(view, "#agent-file-form", file: %{content: "Updated instructions"}) |> render_submit()
    assert File.read!(Path.join(root, "AGENTS.md")) == "Updated instructions"
    assert AgentConfigs.get(selected.id).config["workspace_path"] == root
    refute File.exists?(new_root)

    File.mkdir_p!(new_root)
    File.write!(Path.join(new_root, "AGENTS.md"), "New workspace instructions")
    form(view, "#agent-file-form", file: %{content: "Unsaved file draft"}) |> render_change()
    react_form_submit(view, "agent-config-form", %{"agent" => %{"workspace_path" => new_root}})

    assert has_element?(
             view,
             "nav button[aria-current=true][phx-value-tab=workspace]",
             "Workspace"
           )

    assert AgentConfigs.get(selected.id).config["workspace_path"] == new_root
    assert has_element?(view, "#agent-file-content", "New workspace instructions")
    assert File.read!(Path.join(root, "AGENTS.md")) == "Updated instructions"
    assert File.read!(Path.join(new_root, "AGENTS.md")) == "New workspace instructions"

    form(view, "#agent-file-form", file: %{content: "Saved in new workspace"}) |> render_submit()
    assert File.read!(Path.join(new_root, "AGENTS.md")) == "Saved in new workspace"
    assert File.read!(Path.join(root, "AGENTS.md")) == "Updated instructions"
  end

  test "a new Agent can choose its workspace before editing files", %{conn: conn, tmp_dir: root} do
    {:ok, view, _} = live(conn, ~p"/agent/agents/new")
    view |> element("button[phx-value-tab=workspace]", "Workspace") |> render_click()
    refute has_element?(view, "#agent-file-form")
    refute has_element?(view, "nav[aria-label='Agent settings'] button", "Files")

    name = "new-files-#{System.unique_integer([:positive])}"

    react_form_submit(view, "agent-config-form", %{
      "agent" => %{"name" => name, "workspace_path" => root}
    })

    assert %{id: id, config: %{"workspace_path" => ^root}} = AgentConfigs.get_by_name(name)
    on_exit(fn -> Synapsis.Config.Store.delete(:agent, id) end)
    {:ok, workspace, _} = live(conn, ~p"/agent/agents/#{id}/config/workspace")
    assert has_element?(workspace, "#agent-file-form")
  end

  test "saved voice agents can also open their workspace files", %{conn: conn, tmp_dir: root} do
    File.write!(Path.join(root, "SOUL.md"), "Voice persona")

    for kind <- [:voice, :host_voice] do
      selected =
        agent(root, %{kind: kind, provider: "openai", voice_model: "openai/gpt-realtime"})

      {:ok, view, _} = live(conn, ~p"/agent/agents/#{selected.id}/config/workspace")
      choose_file(view, "SOUL.md")
      assert has_element?(view, "#agent-file-content", "Voice persona")
    end
  end

  defp choose_file(view, name) do
    view |> element("#agent-files [data-tab-name='#{name}']") |> render_click()
  end

  defp initialize_workspace(view) do
    review_workspace(view)
    confirm_workspace(view)
  end

  defp review_workspace(view) do
    view |> element("#initialize-workspace-files", "Initialize workspace files") |> render_click()
  end

  defp confirm_workspace(view) do
    view
    |> element("#confirm-workspace-initialization", "Confirm initialization")
    |> render_click()
  end

  defp agent(root, attrs \\ %{}) do
    {:ok, agent} =
      AgentConfigs.create(
        Map.merge(attrs, %{
          name: "files-#{System.unique_integer([:positive])}",
          config: %{"workspace_path" => root}
        })
      )

    on_exit(fn -> Synapsis.Config.Store.delete(:agent, agent.id) end)
    agent
  end
end
