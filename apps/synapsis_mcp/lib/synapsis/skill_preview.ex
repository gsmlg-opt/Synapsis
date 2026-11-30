defmodule Synapsis.SkillPreview do
  @moduledoc "Read-only, source-qualified file previews for persisted skill definitions."

  alias Backplane.SkillProtocol.{Bundle, Parser, PathSafety, SkillRef, TemporaryStorage}
  alias Synapsis.Backplane.{Client, Connection, SkillLoader}
  alias Synapsis.{Skill, SkillCatalog}

  @max_file_preview_bytes 512 * 1024

  def load(%Skill{} = skill) do
    [entry] = SkillCatalog.snapshot([skill])
    config = skill.config_overrides || %{}

    cond do
      source_id = config["backplane_source_id"] ->
        with {:ok, source} <- Connection.get(source_id),
             true <- Connection.surface_enabled?(source, "skills") do
          remote_preview(source, entry, skill)
        else
          false -> {:error, :source_unavailable}
          error -> error
        end

      entry.authority == :local ->
        local_preview(entry)

      true ->
        {:ok, stored_preview(skill)}
    end
  end

  def file_backed_invocation_flag?(
        %Skill{config_overrides: %{"source" => "local"} = config} = skill
      ) do
    is_nil(config["backplane_source_id"]) and is_nil(skill.system_prompt_fragment) and
      not is_boolean(get_in(config, ["source_metadata", "disable_model_invocation"]))
  end

  def file_backed_invocation_flag?(_skill), do: false

  def local_model_invocation_disabled?(%Skill{config_overrides: %{"source" => "local"}} = skill) do
    [entry] = SkillCatalog.snapshot([skill])

    match?(
      {:ok, %{metadata: %{"disable-model-invocation" => true}}},
      Synapsis.SkillReader.local_document(entry)
    )
  end

  def file(%{contents: contents, files: files}, path) do
    case Map.fetch(contents, path) do
      {:ok, bytes} -> classify(path, bytes)
      :error -> if Enum.any?(files, &(&1.path == path)), do: :too_large, else: :not_found
    end
  end

  defp remote_preview(source, entry, skill) do
    metadata = skill.config_overrides["source_metadata"] || %{}

    with {:ok, source} <- Connection.runtime(source) do
      cond do
        metadata["source_kind"] == "archive" and is_binary(metadata["slug"]) ->
          with {:ok, files} <- Client.read_skill_archive(source, metadata),
               %{"SKILL.md" => raw} <- files do
            {:ok, preview_files(skill, files, raw)}
          else
            {:error, _} = error -> error
            _ -> {:error, :invalid_archive}
          end

        is_binary(skill.system_prompt_fragment) ->
          {:ok, stored_preview(skill)}

        is_binary(entry.revision) and is_binary(entry.artifact_digest) ->
          ref = %SkillRef{
            source_id: source.id,
            skill_id: skill.config_overrides["external_id"],
            revision: entry.revision,
            artifact_digest: entry.artifact_digest
          }

          with {:ok, bundle} <- SkillLoader.read_bundle(source, ref),
               do: {:ok, preview_bundle(bundle)}

        true ->
          {:error, :content_unavailable}
      end
    end
  end

  defp local_preview(%{loader: %{root: root}, skill_id: id, artifact_digest: digest})
       when is_binary(root) and is_binary(id) do
    with true <- Path.type(root) == :absolute and Path.expand(root) == root,
         true <- Path.type(id) == :relative and not String.contains?(id, ["\\", "\0"]),
         true <- Enum.all?(String.split(id, "/"), &(&1 not in ["", ".", ".."])),
         {:ok, dir} <- local_directory(root, id),
         {:ok, ^dir} <- PathSafety.realpath(dir),
         {:ok, temporary} <- TemporaryStorage.directory(System.tmp_dir!(), "synapsis-preview") do
      try do
        with {:ok, bundle} <-
               Bundle.pack(dir, Path.join(temporary, "skill.tar.gz"),
                 validation_profile: :legacy,
                 validate_directory_name: false
               ),
             true <- dir != root or bundle.document.name == id,
             true <- is_nil(digest) or digest == Bundle.artifact_digest(bundle.document.raw),
             {:ok, ^dir} <- PathSafety.realpath(dir) do
          {:ok, preview_bundle(bundle)}
        else
          {:error, _} = error -> error
          _ -> {:error, :skill_changed}
        end
      after
        File.rm_rf(temporary)
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :unsafe_path}
    end
  end

  defp local_preview(_entry), do: {:error, :unsafe_path}

  defp local_directory(root, id) do
    dir = Path.join(root, id)

    case File.lstat(Path.join(dir, "SKILL.md")) do
      {:ok, %{type: :regular, links: 1}} ->
        {:ok, dir}

      {:error, :enoent} ->
        case File.lstat(Path.join(root, "SKILL.md")) do
          {:ok, %{type: :regular, links: 1}} -> {:ok, root}
          {:error, reason} -> {:error, reason}
          _ -> {:error, :unsafe_path}
        end

      _ ->
        {:error, :unsafe_path}
    end
  end

  defp preview_bundle(%{manifest: manifest, document: doc, files: files}) do
    %{
      entrypoint: manifest.entrypoint,
      files: manifest.files,
      contents: preview_contents(files, manifest.entrypoint),
      frontmatter: {:original, doc.frontmatter_raw},
      body: doc.body_raw
    }
  end

  defp stored_preview(skill) do
    raw = skill.system_prompt_fragment || ""
    preview_files(skill, %{"SKILL.md" => raw}, raw)
  end

  defp preview_files(skill, files, raw) do
    {frontmatter, body} =
      case Parser.parse(raw) do
        {:ok, doc} -> {{:original, doc.frontmatter_raw}, doc.body_raw}
        {:error, _} -> {{:stored, stored_metadata(skill)}, raw}
      end

    %{
      entrypoint: "SKILL.md",
      files: Enum.map(Enum.sort(Map.keys(files)), &%{path: &1}),
      contents: preview_contents(files, "SKILL.md"),
      frontmatter: frontmatter,
      body: body
    }
  end

  defp preview_contents(files, entrypoint) do
    Map.filter(files, fn {path, bytes} ->
      path != entrypoint and byte_size(bytes) <= @max_file_preview_bytes
    end)
  end

  defp stored_metadata(skill) do
    metadata =
      %{
        "name" => skill.name,
        "description" => skill.description,
        "disable-model-invocation" =>
          get_in(skill.config_overrides || %{}, ["source_metadata", "disable_model_invocation"])
      }
      |> Map.reject(fn {_key, value} -> value in [nil, ""] end)

    {:ok, yaml} = Formata.encode(metadata, :yaml)
    yaml
  end

  defp classify(path, bytes) do
    cond do
      mime = image_type(bytes) -> {:image, "data:#{mime};base64,#{Base.encode64(bytes)}"}
      not String.valid?(bytes) or String.contains?(bytes, <<0>>) -> :binary
      String.downcase(Path.extname(path)) in [".md", ".markdown"] -> {:markdown, bytes}
      true -> {:text, bytes, code_language(path)}
    end
  end

  defp image_type(<<137, 80, 78, 71, 13, 10, 26, 10, _::binary>>), do: "image/png"
  defp image_type(<<255, 216, 255, _::binary>>), do: "image/jpeg"
  defp image_type(<<"GIF87a", _::binary>>), do: "image/gif"
  defp image_type(<<"GIF89a", _::binary>>), do: "image/gif"
  defp image_type(<<"RIFF", _::32, "WEBP", _::binary>>), do: "image/webp"
  defp image_type(_), do: nil

  defp code_language(path) do
    case path |> Path.extname() |> String.trim_leading(".") |> String.downcase() do
      "yml" -> "yaml"
      ext -> if Regex.match?(~r/\A[a-z0-9][a-z0-9+_-]{0,15}\z/, ext), do: ext, else: "text"
    end
  end
end
