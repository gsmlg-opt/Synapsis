defmodule Synapsis.PluginMarketplaceGitTest do
  use ExUnit.Case, async: false

  alias Synapsis.{Config.Store, PluginInventory, PluginMarketplace, Skills}

  @schema "https://agent-plugins.org/schemas/1.0.0/"

  setup do
    clear_plugins()
    assert {:ok, %{"enabled" => false}} = PluginMarketplace.set_marketplace_enabled(false)
    on_exit(&clear_plugins/0)
    :ok
  end

  test "accepts GitHub, GitLab, and Gitea repositories beside the built-in registry" do
    urls = [
      "https://github.com/acme/plugins",
      "https://gitlab.com/acme/group/plugins",
      "https://gitea.example.com/acme/plugins"
    ]

    for url <- urls do
      assert {:ok, %{"transport" => "git", "builtin" => false, "enabled" => true, "url" => ^url}} =
               PluginMarketplace.create(%{"name" => "Remote", "url" => url})
    end

    assert {:error, :duplicate_marketplace} =
             PluginMarketplace.create(%{
               "name" => "Again",
               "url" => "https://github.com/acme/plugins"
             })

    assert {:error, :duplicate_marketplace} =
             PluginMarketplace.create(%{
               "name" => "Built in",
               "url" => PluginMarketplace.builtin_url()
             })

    assert {:error, :invalid_marketplace_url} =
             PluginMarketplace.create(%{
               "name" => "SSH",
               "url" => "git@github.com:acme/plugins.git"
             })

    assert {:error, :invalid_marketplace_url} =
             PluginMarketplace.create(%{"name" => "Short", "url" => "https://github.com/acme"})

    assert {:error, :builtin_marketplace} = PluginMarketplace.delete("backplane-marketplace")

    assert ["Backplane" | names] = Enum.map(PluginMarketplace.marketplaces(), & &1["name"])
    assert names == ["Remote", "Remote", "Remote"]
    assert hd(PluginMarketplace.marketplaces())["transport"] == "registry"
  end

  @tag :tmp_dir
  test "installs a plugin from a git marketplace and keeps it after deletion", %{tmp_dir: tmp_dir} do
    repo = Path.join(tmp_dir, "plugins")
    init_repo(repo, marketplace_files(remote: true))

    assert {:ok, source} =
             PluginMarketplace.create(%{"name" => "Team", "url" => repo, "ref" => "main"})

    assert {:ok, [plugin], [:unsupported_marketplace_source]} = PluginMarketplace.catalog()
    assert plugin["name"] == "demo"
    assert plugin["url"] == repo
    assert plugin["marketplace_id"] == source["id"]

    assert {:ok, installed} =
             PluginMarketplace.install(
               repo,
               plugin["plugin_id"],
               plugin["release_id"],
               plugin["artifact_digest"]
             )

    assert installed["name"] == "demo"
    assert installed["version"] == "1.0.0"
    assert [%{"name" => "hello"}] = installed["skill"]
    assert Skills.get(hd(installed["skill"])["id"]).name == "hello"

    assert [%{"id" => id, "component_name" => "echo", "url" => "http://127.0.0.1:9/mcp"}] =
             installed["mcp"]

    assert %{^id => %{name: "echo", plugin_name: "demo"}} = PluginInventory.mcp_sources()

    assert :ok = PluginMarketplace.delete(source["id"])
    assert [^installed] = PluginMarketplace.installed()
  end

  @tag :tmp_dir
  test "one failing marketplace does not hide plugins from another", %{tmp_dir: tmp_dir} do
    good = Path.join(tmp_dir, "good")
    empty = Path.join(tmp_dir, "empty")
    init_repo(good, marketplace_files())
    init_repo(empty, %{})

    assert {:ok, _} = PluginMarketplace.create(%{"name" => "Good", "url" => good})
    assert {:ok, _} = PluginMarketplace.create(%{"name" => "Empty", "url" => empty})

    assert {:ok, [%{"name" => "demo"}], [:marketplace_index_missing]} =
             PluginMarketplace.catalog()
  end

  defp marketplace_files(opts \\ []) do
    manifest = %{
      "$schema" => @schema <> "plugin.schema.json",
      "name" => "demo",
      "version" => "1.0.0",
      "description" => "Demo"
    }

    plugins = [
      %{"name" => "demo", "source" => %{"source" => "local", "path" => "plugins/demo"}}
    ]

    plugins =
      if Keyword.get(opts, :remote, false),
        do:
          plugins ++
            [%{"name" => "remote", "source" => %{"source" => "github", "repo" => "acme/remote"}}],
        else: plugins

    %{
      ".synapsis-plugin/marketplace.json" =>
        JSON.encode!(%{"name" => "Team", "plugins" => plugins}),
      "plugins/demo/.synapsis-plugin/plugin.json" => JSON.encode!(manifest),
      "plugins/demo/skills/hello/SKILL.md" =>
        "---\nname: hello\ndescription: Read the example.\n---\nUse the example.\n",
      "plugins/demo/mcp.json" =>
        JSON.encode!(%{
          "$schema" => @schema <> "mcp.schema.json",
          "mcpServers" => %{
            "echo" => %{"type" => "streamable-http", "url" => "http://127.0.0.1:9/mcp"}
          }
        })
    }
  end

  defp init_repo(repo, files) do
    File.mkdir_p!(repo)

    Enum.each(files, fn {relative, contents} ->
      path = Path.join(repo, relative)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, contents)
    end)

    git!(repo, ["init", "-b", "main"])
    git!(repo, ["add", "."])

    git!(repo, [
      "-c",
      "user.email=marketplace@example.com",
      "-c",
      "user.name=Marketplace",
      "commit",
      "--allow-empty",
      "-m",
      "init"
    ])
  end

  defp git!(repo, args) do
    {output, 0} = System.cmd("git", args, cd: repo, stderr_to_stdout: true)
    output
  end

  defp clear_plugins do
    for %{"kind" => "marketplace_installation", "id" => id} <- Store.list(:plugin) do
      PluginMarketplace.uninstall(id)
    end

    for %{"id" => id} <- Store.list(:plugin), do: Store.delete(:plugin, id)
  end
end
