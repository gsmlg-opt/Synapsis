defmodule Synapsis.BuiltInToolsTest do
  use Synapsis.DataCase, async: false

  alias Synapsis.{BuiltInTools, Credentials}
  alias Synapsis.Config.Store

  setup do
    clear_config_store(:built_in_tools)
    on_exit(fn -> clear_config_store(:built_in_tools) end)
  end

  test "host defaults need no agent and independent edits survive a reload" do
    initial = BuiltInTools.get()

    assert initial == %{
             "web_fetch" => %{"backend" => "elixir"},
             "web_search" => %{},
             "browser" => %{"port" => 9222, "idle_timeout_seconds" => 300}
           }

    browser = %{
      "port" => "9444",
      "startup_command" => " chromium --remote-debugging-port=9444 ",
      "idle_timeout_seconds" => "0"
    }

    assert {:ok, _} = BuiltInTools.save(%{"browser" => browser}, initial)

    assert {:ok, saved} =
             BuiltInTools.save(%{"web_fetch" => %{"backend" => "lightpanda"}}, initial)

    assert saved["browser"] == %{
             "port" => 9444,
             "startup_command" => "chromium --remote-debugging-port=9444",
             "idle_timeout_seconds" => 0
           }

    assert {:error, message} = BuiltInTools.save(%{"browser" => %{"port" => "9300"}}, initial)
    assert message =~ "changed in another editor"
    assert :ok = Store.reload(:built_in_tools)
    assert BuiltInTools.get() == saved
    assert File.read!(Store.file_path(:built_in_tools)) =~ "[browser]"
  end

  test "cloud backends store references, prevent a dangling credential and permit removal" do
    initial = BuiltInTools.get()
    assert {:error, _} = BuiltInTools.save(%{"web_search" => %{"provider" => "ollama"}}, initial)
    assert {:error, _} = BuiltInTools.save(%{"web_fetch" => %{"backend" => "firecrawl"}}, initial)

    assert {:ok, key} =
             Credentials.create(%{name: "Host search", key: "only-in-credential-store"})

    on_exit(fn ->
      clear_config_store(:built_in_tools)
      Credentials.delete(key.id)
    end)

    search = %{"provider" => "exa", "credential_id" => key.id}
    assert {:ok, settings} = BuiltInTools.save(%{"web_search" => search}, initial)
    assert settings["web_search"] == search
    refute File.read!(Store.file_path(:built_in_tools)) =~ "only-in-credential-store"
    assert {:error, {:in_use, [%{name: "Web Search"}]}} = Credentials.delete(key.id)
    assert {:ok, _} = BuiltInTools.save(%{"web_search" => %{"provider" => ""}}, settings)
    assert {:ok, _} = Credentials.delete(key.id)
  end

  test "invalid ports and timeouts do not change stored settings" do
    original = BuiltInTools.get()

    for attrs <- [%{"port" => "0"}, %{"port" => "65536"}, %{"idle_timeout_seconds" => "-1"}] do
      assert {:error, _} = BuiltInTools.save(%{"browser" => attrs}, original)
    end

    assert {:error, _} = BuiltInTools.save(%{"web_fetch" => %{"backend" => "unknown"}}, original)
    assert BuiltInTools.get() == original
  end

  test "switching away from Firecrawl releases its credential and drops inactive fetch settings" do
    {:ok, key} = Credentials.create(%{name: "Host fetch", key: "fetch-fixture-key"})

    on_exit(fn ->
      clear_config_store(:built_in_tools)
      Credentials.delete(key.id)
    end)

    assert {:ok, saved} =
             BuiltInTools.save(
               %{"web_fetch" => %{"backend" => "firecrawl", "credential_id" => key.id}},
               BuiltInTools.get()
             )

    assert {:error, {:in_use, [%{name: "Web Fetch"}]}} = Credentials.delete(key.id)
    assert {:ok, saved} = BuiltInTools.save(%{"web_fetch" => %{"backend" => "elixir"}}, saved)
    assert saved["web_fetch"] == %{"backend" => "elixir"}
    assert {:ok, _} = Credentials.delete(key.id)
  end

  test "dedicated search overrides save independently and clearing restores inherited settings" do
    original = BuiltInTools.get()
    {:ok, key} = Credentials.create(%{name: "Dedicated Tavily", key: "tavily-test-secret"})

    on_exit(fn ->
      clear_config_store(:built_in_tools)
      Credentials.delete(key.id)
    end)

    generic = %{"provider" => "tavily", "credential_id" => key.id}
    tavily = Map.put(generic, "base_url", "https://tavily.example")
    firecrawl = %{"provider" => "firecrawl-free", "base_url" => "https://firecrawl.example"}
    assert {:ok, _} = BuiltInTools.save(%{"web_search" => generic}, original)
    assert {:ok, _} = BuiltInTools.save(%{"tavily_search" => tavily}, original)
    assert {:ok, combined} = BuiltInTools.save(%{"firecrawl_search" => firecrawl}, original)

    assert combined["web_search"] == generic
    assert combined["tavily_search"] == tavily
    assert combined["firecrawl_search"] == firecrawl
    assert :ok = Store.reload(:built_in_tools)
    assert BuiltInTools.get() == combined

    changed = %{tavily | "base_url" => "https://other.example"}
    assert {:error, message} = BuiltInTools.save(%{"tavily_search" => changed}, original)
    assert message =~ "Tavily Search changed in another editor"

    assert {:ok, inherited} =
             BuiltInTools.save(%{"tavily_search" => %{"provider" => ""}}, combined)

    refute Map.has_key?(inherited, "tavily_search")

    assert {:ok, inherited} =
             BuiltInTools.save(%{"firecrawl_search" => %{"provider" => ""}}, inherited)

    assert inherited == %{original | "web_search" => generic}
    assert :ok = Store.reload(:built_in_tools)
    assert BuiltInTools.get() == inherited
  end

  test "editing implicit providers preserves advanced options and free Firecrawl releases its key" do
    {:ok, key} = Credentials.create(%{name: "Dedicated search", key: "fixture-secret"})

    on_exit(fn ->
      clear_config_store(:built_in_tools)
      Credentials.delete(key.id)
    end)

    legacy = %{"credential_id" => key.id, "timeout_ms" => 1_200, "count" => 3}

    assert {:ok, _} =
             Store.put(:built_in_tools, %{
               "id" => "default",
               "tavily_search" => legacy,
               "firecrawl_search" => legacy
             })

    source = BuiltInTools.get()

    for {section, provider} <- [{"tavily_search", "tavily"}, {"firecrawl_search", "firecrawl"}] do
      params = %{"provider" => provider, "base_url" => " https://search.example "}
      assert {:ok, settings} = BuiltInTools.save(%{section => params}, source)
      assert settings[section] == Map.put(legacy, "base_url", "https://search.example")
    end

    prior = BuiltInTools.get()
    params = %{"provider" => "firecrawl-free", "credential_id" => key.id}
    assert {:ok, free} = BuiltInTools.save(%{"firecrawl_search" => params}, prior)

    assert free["firecrawl_search"] == %{
             "provider" => "firecrawl-free",
             "base_url" => "https://search.example",
             "timeout_ms" => 1_200,
             "count" => 3
           }

    assert [%{name: "Tavily Search"}] = BuiltInTools.credential_references(key.id)

    assert {:error, _} =
             BuiltInTools.save(%{"firecrawl_search" => %{"provider" => "firecrawl"}}, free)

    assert {:error, message} =
             BuiltInTools.save(%{"firecrawl_search" => %{"provider" => ""}}, prior)

    assert message =~ "Firecrawl Search changed in another editor"
    assert BuiltInTools.get() == free
  end

  test "dedicated paid backends require a saved credential and reject mismatched providers" do
    original = BuiltInTools.get()

    for {section, provider} <- [{"tavily_search", "tavily"}, {"firecrawl_search", "firecrawl"}] do
      assert {:error, message} =
               BuiltInTools.save(%{section => %{"provider" => provider}}, original)

      assert message =~ "Choose a saved credential"
      bad = %{"provider" => provider, "credential_id" => Ecto.UUID.generate()}
      assert {:error, message} = BuiltInTools.save(%{section => bad}, original)
      assert message =~ "Choose an existing credential"
      assert {:error, _} = BuiltInTools.save(%{section => %{"provider" => "exa"}}, original)
    end

    assert BuiltInTools.get() == original
  end
end
