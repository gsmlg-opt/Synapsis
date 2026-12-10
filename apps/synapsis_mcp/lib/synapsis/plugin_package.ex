defmodule Synapsis.PluginPackage do
  @moduledoc false
  alias Backplane.PluginProtocol.Archive
  alias Synapsis.{Config.Store, PluginInventory}

  def prepare(url, release, %{package: package} = download) do
    base = Path.join(Store.config_dir(), "plugin-packages")
    root = Path.join(base, release["artifact_digest"])
    id = PluginInventory.component_id([url, release["plugin_id"]])
    data = Path.join([base, "data", id])

    with :ok <- File.mkdir_p(data),
         :ok <- materialize(root, download),
         {:ok, servers} <- servers(package.mcp_servers, id, release, root, data) do
      {:ok,
       %{
         "id" => id,
         "kind" => "marketplace_installation",
         "url" => url,
         "plugin_id" => release["plugin_id"],
         "release_id" => release["release_id"],
         "artifact_digest" => release["artifact_digest"],
         "name" => package.manifest["name"],
         "version" => package.manifest["version"] || "",
         "mcp" => servers,
         # TODO(upstream): gsmlg-opt/backplane#210 — recheck native skills in republished releases.
         "skill" => Enum.map(package.skills, &skill(&1, id, root)),
         "diagnostics" => Enum.map(package.diagnostics, &to_string(&1.code))
       }}
    end
  end

  defp materialize(root, download) do
    if File.exists?(root) do
      verify(root, download)
    else
      stage = root <> ".stage-" <> Ecto.UUID.generate()

      with :ok <- File.mkdir(stage) do
        try do
          with :ok <- write_files(stage, download), do: publish(stage, root, download)
        after
          File.rm_rf(stage)
        end
      end
    end
  end

  defp publish(stage, root, download) do
    case File.rename(stage, root) do
      :ok -> :ok
      {:error, reason} when reason in [:eexist, :enotempty] -> verify(root, download)
      error -> error
    end
  end

  defp verify(root, %{files: files, modes: modes}) do
    case Archive.read_directory_with_metadata(root) do
      {:ok, %{files: ^files, modes: ^modes}} -> :ok
      _ -> {:error, :installed_content_changed}
    end
  end

  defp write_files(stage, download) do
    Enum.reduce_while(download.files, :ok, fn {name, bytes}, :ok ->
      path = Path.join(stage, name)

      result =
        with :ok <- File.mkdir_p(Path.dirname(path)),
             :ok <- File.write(path, bytes, [:exclusive]),
             do: File.chmod(path, Map.fetch!(download.modes, name))

      if result == :ok, do: {:cont, :ok}, else: {:halt, result}
    end)
  end

  defp skill(skill, installation, root) do
    %{
      "id" => PluginInventory.component_id([installation, "skill", skill.name]),
      "name" => skill.name,
      "description" => skill.description,
      "scope" => "global",
      "enabled" => true,
      "config_overrides" => %{
        "source" => "local",
        "source_id" => installation,
        "skill_id" => skill.name,
        "root" => Path.join(root, "skills"),
        "path" => Path.join(root, skill.path),
        "artifact_digest" => "sha256:" <> Archive.digest(skill.content),
        "allow_implicit_invocation" => skill.metadata["disable-model-invocation"] != true
      }
    }
  end

  defp servers(configs, installation, release, root, data) do
    Enum.reduce_while(configs, {:ok, []}, fn {name, spec}, {:ok, acc} ->
      id = PluginInventory.component_id([installation, "mcp", name])

      server = %{
        "id" => id,
        "name" => release["name"] <> "-" <> name <> "-" <> String.slice(id, 0, 8),
        "component_name" => name,
        "enabled" => true,
        "config" => %{"plugin_release_id" => release["release_id"]}
      }

      case transport(spec, server, root, data) do
        {:ok, server} -> {:cont, {:ok, [server | acc]}}
        error -> {:halt, error}
      end
    end)
  end

  defp transport(%{"type" => "stdio"} = spec, server, root, data) do
    vars = %{"PLUGIN_ROOT" => root, "PLUGIN_DATA" => data}

    expand = fn text ->
      Regex.replace(~r/\$\{(PLUGIN_ROOT|PLUGIN_DATA)\}/, text, fn _, key -> vars[key] end)
    end

    cwd = Path.expand(expand.(spec["cwd"] || root), root)
    command = spec["command"]
    command = if String.starts_with?(command, "./"), do: Path.join(root, command), else: command
    env = Map.new(spec["env"] || %{}, fn {k, v} -> {k, expand.(v)} end)

    if valid_cwd?(cwd, root, data) do
      {:ok,
       Map.merge(server, %{
         "transport" => "stdio",
         "command" => command,
         "args" => Enum.map(spec["args"] || [], expand),
         "env" => Map.merge(env, vars),
         "config" => Map.put(server["config"], "plugin_cwd", cwd)
       })}
    else
      {:error, :invalid_plugin_directory}
    end
  end

  defp transport(spec, server, _root, _data) do
    {:ok,
     Map.merge(server, %{
       "transport" => String.replace(spec["type"], "-", "_"),
       "url" => spec["url"],
       "headers" => spec["headers"] || %{}
     })}
  end

  defp valid_cwd?(cwd, root, data) do
    with {:ok, resolved} <- Backplane.PluginProtocol.Path.resolve_root(cwd),
         {:ok, root} <- Backplane.PluginProtocol.Path.resolve_root(root),
         {:ok, data} <- Backplane.PluginProtocol.Path.resolve_root(data) do
      Enum.any?([root, data], &(resolved == &1 or String.starts_with?(resolved, &1 <> "/")))
    else
      _ -> false
    end
  end
end
