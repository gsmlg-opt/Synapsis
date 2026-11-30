defmodule Synapsis.Agent.WorkspaceFilesTest do
  use ExUnit.Case, async: true

  alias Synapsis.Agent.WorkspaceFiles
  alias Synapsis.Memory.WorkspaceReader

  @moduletag :tmp_dir

  test "fresh workspaces get the bundled files and a one-time private guide", %{tmp_dir: dir} do
    root = Path.join(dir, "new")
    assert {:ok, :uninitialized} = WorkspaceFiles.onboarding_status(root)
    refute File.exists?(root)
    assert {:ok, []} = WorkspaceFiles.bootstrap(root)
    assert {:ok, :pending} = WorkspaceFiles.onboarding_status(root)

    for name <- WorkspaceFiles.names() ++ ["BOOTSTRAP.md"] do
      source = Application.app_dir(:synapsis_core, "priv/agent_workspace/#{name}")
      assert File.read!(source) == File.read!(Path.join(root, name))
    end

    assert {:error, :invalid_input} = WorkspaceFiles.read(root, "BOOTSTRAP.md")
    assert {:error, :invalid_input} = WorkspaceFiles.write(root, "BOOTSTRAP.md", "replace", nil)
    assert {:ok, guide} = WorkspaceFiles.read_bootstrap(root)
    assert guide =~ "actual request first"
    assert guide =~ "Workspace > Files"
    assert guide =~ "Management > Finish setup"
    assert {:ok, instructions} = WorkspaceFiles.read(root, "AGENTS.md")
    assert instructions =~ "interactive, private conversation"
    assert instructions =~ "only the context Synapsis supplies for that turn"
    assert {:error, :conflict} = WorkspaceFiles.complete_onboarding(root, "stale guide")
    assert {:ok, ^guide} = WorkspaceFiles.read_bootstrap(root)
    assert :ok = WorkspaceFiles.complete_onboarding(root, guide)
    assert :ok = WorkspaceFiles.complete_onboarding(root, guide)

    assert {:ok, []} = WorkspaceFiles.bootstrap(root)
    assert {:ok, []} = WorkspaceFiles.initialize(root)
    assert {:ok, :complete} = WorkspaceFiles.onboarding_status(root)
    assert {:error, :not_found} = WorkspaceFiles.read_bootstrap(root)
  end

  test "existing projects adopt onboarding explicitly and preserve their custom guide", %{
    tmp_dir: root
  } do
    File.write!(Path.join(root, "README.md"), "an established workspace")
    assert {:ok, []} = WorkspaceFiles.bootstrap(root)
    assert {:ok, :uninitialized} = WorkspaceFiles.onboarding_status(root)
    assert {:error, :not_found} = WorkspaceFiles.complete_onboarding(root, "")

    path = Path.join(root, "BOOTSTRAP.md")
    File.write!(path, "custom guide")
    assert {:ok, []} = WorkspaceFiles.initialize(root)
    assert {:ok, "custom guide"} = WorkspaceFiles.read_bootstrap(root)
    File.rm!(path)

    assert {:ok, []} = WorkspaceFiles.initialize(root)
    assert {:ok, :complete} = WorkspaceFiles.onboarding_status(root)
    assert {:error, :not_found} = WorkspaceFiles.read_bootstrap(root)
  end

  test "only explicit initialization upgrades exact legacy bytes", %{tmp_dir: root} do
    previous = %{
      "AGENTS.md" =>
        "# Agent instructions\n\n## Synapsis workspace conventions\n\n## Verification\n",
      "SOUL.md" => "# Persona\n\n## Communication style\n\n## Boundaries\n",
      "USER.md" => "# User preferences\n",
      "MEMORY.md" => "# Memory\n"
    }

    for {name, old} <- previous, do: File.write!(Path.join(root, name), old)
    assert {:ok, []} = WorkspaceFiles.bootstrap(root)
    for {name, old} <- previous, do: assert({:ok, ^old} = WorkspaceFiles.read(root, name))
    assert {:ok, :uninitialized} = WorkspaceFiles.onboarding_status(root)

    assert {:ok, []} = WorkspaceFiles.initialize(root)

    for {name, old} <- previous do
      assert {:ok, upgraded} = WorkspaceFiles.read(root, name)
      refute upgraded == old

      assert upgraded ==
               File.read!(Application.app_dir(:synapsis_core, "priv/agent_workspace/#{name}"))
    end

    assert {:ok, :pending} = WorkspaceFiles.onboarding_status(root)

    File.write!(Path.join(root, "USER.md"), String.duplicate("x", byte_size(previous["USER.md"])))
    File.write!(Path.join(root, "MEMORY.md"), "")
    assert {:ok, []} = WorkspaceFiles.initialize(root)
    assert {:ok, ""} = WorkspaceFiles.read(root, "MEMORY.md")
    assert {:ok, user} = WorkspaceFiles.read(root, "USER.md")
    assert user == String.duplicate("x", byte_size(previous["USER.md"]))
  end

  test "unsafe guide or marker entries never authorize deletion; setup retries after repair", %{
    tmp_dir: root
  } do
    guide = Path.join(root, "BOOTSTRAP.md")
    marker = Path.join(root, ".synapsis-bootstrap-seeded")
    outside = Path.join(root, "external")
    File.write!(outside, "external text")
    File.ln_s!(outside, guide)

    assert {:error, :unsafe_path} = WorkspaceFiles.read_bootstrap(root)
    assert {:error, :unsafe_path} = WorkspaceFiles.onboarding_status(root)
    assert {:error, :unsafe_path} = WorkspaceFiles.complete_onboarding(root, "external text")
    assert {:ok, [{"BOOTSTRAP.md", :unsafe_path}]} = WorkspaceFiles.initialize(root)
    assert File.lstat!(guide).type == :symlink
    File.rm!(guide)

    File.write!(guide, "custom")
    File.mkdir!(marker)
    assert {:error, :unsafe_path} = WorkspaceFiles.complete_onboarding(root, "custom")
    assert {:ok, [{".synapsis-bootstrap-seeded", :unsafe_path}]} = WorkspaceFiles.initialize(root)
    assert File.read!(guide) == "custom"
    File.rmdir!(marker)

    assert {:ok, []} = WorkspaceFiles.initialize(root)
    assert :ok = WorkspaceFiles.complete_onboarding(root, "custom")
    assert File.read!(outside) == "external text"
    assert {:ok, :complete} = WorkspaceFiles.onboarding_status(root)
  end

  test "concurrent workspace bootstraps fill only missing templates", %{tmp_dir: root} do
    workspace = Path.join(root, "new/workspace")
    File.mkdir_p!(workspace)
    File.write!(Path.join(workspace, "USER.md"), "")
    File.write!(Path.join(workspace, "MEMORY.md"), "already saved")

    assert Enum.all?(
             Task.async_stream(1..4, fn _ -> WorkspaceFiles.bootstrap(workspace) end),
             &(&1 == {:ok, {:ok, []}})
           )

    assert {:ok, "# Agent instructions\n" <> _} = WorkspaceFiles.read(workspace, "AGENTS.md")
    assert {:ok, "# Persona\n" <> _} = WorkspaceFiles.read(workspace, "SOUL.md")
    assert Bitwise.band(File.stat!(Path.join(workspace, "SOUL.md")).mode, 0o777) == 0o600
    assert {:ok, ""} = WorkspaceFiles.read(workspace, "USER.md")
    assert {:ok, "already saved"} = WorkspaceFiles.read(workspace, "MEMORY.md")
  end

  test "initialization never overwrites an editor that saved during startup", %{tmp_dir: root} do
    seed = Task.async(fn -> WorkspaceFiles.bootstrap(root) end)
    save = WorkspaceFiles.write(root, "USER.md", "operator edit", nil)
    assert {:ok, []} = Task.await(seed)

    case save do
      :ok ->
        assert {:ok, "operator edit"} = WorkspaceFiles.read(root, "USER.md")

      {:error, :conflict} ->
        assert {:ok, "# User preferences\n" <> _} = WorkspaceFiles.read(root, "USER.md")
    end
  end

  test "provisioned entries need no write or content access, including unsafe leaves", %{
    tmp_dir: root
  } do
    workspace = Path.join(root, "workspace")
    File.mkdir!(workspace)
    external = Path.join(root, "external")
    File.write!(external, "outside")
    File.ln_s!(external, Path.join(workspace, "AGENTS.md"))
    File.ln!(external, Path.join(workspace, "USER.md"))
    File.write!(Path.join(workspace, "SOUL.md"), String.duplicate("s", 65_537))
    memory = Path.join(workspace, "MEMORY.md")
    File.write!(memory, "private")
    File.chmod!(memory, 0o000)
    File.chmod!(workspace, 0o555)

    try do
      assert {:ok, []} = WorkspaceFiles.bootstrap(workspace)
      assert File.read!(external) == "outside"
      assert File.lstat!(Path.join(workspace, "AGENTS.md")).type == :symlink
      assert File.stat!(Path.join(workspace, "SOUL.md")).size == 65_537
    after
      File.chmod!(workspace, 0o700)
      File.chmod!(memory, 0o600)
    end

    assert File.read!(memory) == "private"
  end

  test "reads existing Markdown and saves each file to the selected workspace", %{tmp_dir: dir} do
    root = Path.join(dir, "first")
    other = Path.join(dir, "second")
    assert WorkspaceFiles.names() == ~w(AGENTS.md SOUL.md USER.md MEMORY.md)

    assert {:error, :not_found} = WorkspaceFiles.read(root, "SOUL.md")
    refute File.exists?(root)

    File.mkdir_p!(other)
    File.write!(Path.join(other, "MEMORY.md"), "second agent")

    for name <- WorkspaceFiles.names() do
      text = "# #{name}\r\n中文\n"
      assert :ok = WorkspaceFiles.write(root, name, text, nil)
      assert {:ok, ^text} = WorkspaceFiles.read(root, name)
      assert text == File.read!(Path.join(root, name))
    end

    assert {:ok, %{content: "# MEMORY.md\r\n中文\n"}} = WorkspaceReader.read(root, "MEMORY.md")
    assert {:ok, "second agent"} = WorkspaceFiles.read(other, "MEMORY.md")
    assert :ok = WorkspaceFiles.write(other, "MEMORY.md", "", "second agent")
    assert {:ok, ""} = WorkspaceFiles.read(other, "MEMORY.md")
  end

  test "concurrent saves accept a single edit against the same baseline", %{tmp_dir: root} do
    File.write!(Path.join(root, "USER.md"), "original")

    results =
      ["one", "two"]
      |> Task.async_stream(&WorkspaceFiles.write(root, "USER.md", &1, "original"))
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.sort(results) == [:ok, {:error, :conflict}]
    assert {:error, :conflict} = WorkspaceFiles.write(root, "USER.md", "stale", nil)
    assert {:ok, saved} = WorkspaceFiles.read(root, "USER.md")
    assert saved in ["one", "two"]
  end

  test "rejects other paths, linked files and linked workspace ancestors", %{tmp_dir: root} do
    outside = Path.join(root, "outside")
    File.mkdir_p!(outside)
    target = Path.join(outside, "AGENTS.md")
    File.write!(target, "outside")

    for name <- ["../AGENTS.md", "other.md", target] do
      assert {:error, :invalid_input} = WorkspaceFiles.write(root, name, "changed", nil)
      assert {:error, :invalid_input} = WorkspaceFiles.read(root, name)
    end

    File.ln_s!(target, Path.join(root, "SOUL.md"))
    File.ln!(target, Path.join(root, "MEMORY.md"))
    alias_root = Path.join(root, "alias")
    File.ln_s!(root, alias_root)

    for {workspace, name} <- [{root, "SOUL.md"}, {root, "MEMORY.md"}, {alias_root, "USER.md"}] do
      assert {:error, :unsafe_path} = WorkspaceFiles.read(workspace, name)
      assert {:error, :unsafe_path} = WorkspaceFiles.write(workspace, name, "changed", nil)
    end

    assert File.read!(target) == "outside"
    refute File.exists?(Path.join(root, "USER.md"))
  end

  test "keeps oversized and non UTF-8 files intact", %{tmp_dir: root} do
    path = Path.join(root, "USER.md")

    for {text, error} <- [
          {String.duplicate("x", 65_537), :file_limit},
          {<<255>>, :invalid_encoding}
        ] do
      File.write!(path, text)
      assert {:error, ^error} = WorkspaceFiles.read(root, "USER.md")
      assert {:error, ^error} = WorkspaceFiles.write(root, "USER.md", text, nil)
      assert {:error, ^error} = WorkspaceFiles.write(root, "USER.md", "replace", text)
      assert File.read!(path) == text
    end
  end
end
