defmodule Synapsis.Agent.WorkspaceFiles do
  @moduledoc """
  Edits the four Markdown configuration files in a saved Agent's physical workspace.

  Callers provide the trusted, expanded workspace directory. Reads never create a
  file. Saves compare the editor's original content (nil for a missing file) under
  the filesystem lock before publishing the replacement.
  """

  alias Synapsis.Filesystem.Local

  @legacy_templates %{
    "AGENTS.md" =>
      "# Agent instructions\n\n## Synapsis workspace conventions\n\n## Verification\n",
    "SOUL.md" => "# Persona\n\n## Communication style\n\n## Boundaries\n",
    "USER.md" => "# User preferences\n",
    "MEMORY.md" => "# Memory\n"
  }
  @names ~w(AGENTS.md SOUL.md USER.md MEMORY.md)
  @guide "BOOTSTRAP.md"
  @marker ".synapsis-bootstrap-seeded"
  @template_dir Path.expand("../../../priv/agent_workspace", __DIR__)
  for name <- @names ++ [@guide] do
    @external_resource Path.join(@template_dir, name)
  end

  @templates Map.new(@names ++ [@guide], &{&1, File.read!(Path.join(@template_dir, &1))})
  @max_bytes 65_536

  def names, do: @names

  @doc "Create missing core files and offer onboarding for a new, empty workspace."
  def bootstrap(root), do: provision(root, :boot)

  @doc "Initialize onboarding and upgrade only exact, unedited legacy starter files."
  def initialize(root), do: provision(root, :initialize)

  defp provision(root, mode) do
    with {:ok, volume} <- volume(root),
         {:ok, failures, upgrades} <-
           Local.with_paths(volume, [root], [], fn scope ->
             with {:ok, ^root, _} <- Local.resolve(volume, root),
                  :ok <- File.mkdir_p(root) do
               prepare_files(volume, root, mode, scope)
             end
           end) do
      # Editor writes take their own path lock. Compare the old bytes again at
      # publication so edits made after directory inspection always win.
      upgrade_failures =
        for name <- upgrades,
            {:error, reason} <- [upgrade_legacy(root, name)],
            do: {name, reason}

      {:ok, failures ++ upgrade_failures}
    end
  end

  defp prepare_files(volume, root, mode, scope) do
    entries = Enum.map(@names, &{&1, File.lstat(Path.join(root, &1))})

    empty? =
      Enum.all?(entries, fn {_, stat} -> stat == {:error, :enoent} end) and
        File.ls(root) == {:ok, []}

    onboarding = seed_onboarding(volume, root, mode == :initialize or empty?, scope)

    # Leave a failed first-time guide creation retryable on automatic boot.
    # After guide publication, retries see that guide even if its marker failed.
    if empty? and onboarding != [] do
      {:ok, onboarding, []}
    else
      failures =
        for {name, {:error, reason}} <- entries,
            {:error, error} <- [seed_missing(volume, root, name, reason, scope)],
            do: {name, error}

      upgrades =
        for {name, {:ok, %{type: :regular, links: 1, size: size}}} <- entries,
            mode == :initialize,
            size == byte_size(Map.fetch!(@legacy_templates, name)),
            do: name

      {:ok, onboarding ++ failures, upgrades}
    end
  end

  defp seed_missing(volume, root, name, :enoent, scope),
    do: seed_file(volume, root, name, Map.fetch!(@templates, name), scope)

  defp seed_missing(_volume, _root, _name, reason, _scope), do: {:error, reason}

  defp upgrade_legacy(root, name) do
    legacy = Map.fetch!(@legacy_templates, name)

    case read(root, name) do
      {:ok, ^legacy} ->
        case write(root, name, Map.fetch!(@templates, name), legacy) do
          {:error, :conflict} -> :ok
          result -> result
        end

      {:ok, _custom} ->
        :ok

      {:error, reason}
      when reason in [:not_found, :unsafe_path, :invalid_encoding, :file_limit] ->
        :ok

      error ->
        error
    end
  end

  defp seed_onboarding(volume, root, requested?, scope) do
    case artifact(root, @marker) do
      :present ->
        []

      :missing ->
        case artifact(root, @guide) do
          :present ->
            seed_marker(volume, root, scope)

          :missing when requested? ->
            case seed_file(volume, root, @guide, Map.fetch!(@templates, @guide), scope) do
              :ok -> seed_marker(volume, root, scope)
              {:error, reason} -> [{@guide, reason}]
            end

          :missing ->
            []

          {:error, reason} ->
            [{@guide, reason}]
        end

      {:error, reason} ->
        [{@marker, reason}]
    end
  end

  defp seed_marker(volume, root, scope) do
    case ensure_marker(volume, root, scope) do
      :ok -> []
      {:error, reason} -> [{@marker, reason}]
    end
  end

  defp ensure_marker(volume, root, scope) do
    with :ok <- seed_file(volume, root, @marker, "1\n", scope) do
      case artifact(root, @marker) do
        :present -> :ok
        :missing -> {:error, :conflict}
        error -> error
      end
    end
  end

  defp artifact(root, name) do
    case File.lstat(Path.join(root, name)) do
      {:ok, %{type: :regular, links: 1}} -> :present
      {:ok, _} -> {:error, :unsafe_path}
      {:error, :enoent} -> :missing
      error -> error
    end
  end

  defp seed_file(volume, root, name, template, scope) do
    with :ok <- Local.check_scope(scope),
         {:ok, ^root, _} <- Local.resolve(volume, root) do
      path = Path.join(root, name)

      case File.lstat(path) do
        {:ok, _existing} -> :ok
        {:error, :enoent} -> publish_template(path, template)
        error -> error
      end
    end
  end

  # Linking a completed temporary file publishes all bytes at once. An editor
  # outside Synapsis can create the target at any point and its file still wins.
  defp publish_template(path, template) do
    staging = Path.join(Path.dirname(path), ".synapsis-#{Ecto.UUID.generate()}.tmp")

    with {:ok, file} <- File.open(staging, [:write, :binary, :exclusive]) do
      try do
        with :ok <- File.chmod(staging, 0o600),
             :ok <- IO.binwrite(file, template),
             :ok <- :file.sync(file) do
          case File.ln(staging, path) do
            {:error, :eexist} -> :ok
            result -> result
          end
        end
      after
        File.close(file)
        File.rm(staging)
      end
    end
  end

  def read(root, name) when name in @names, do: read_document(root, name)
  def read(_root, _name), do: {:error, :invalid_input}

  @doc "Read the optional, workspace-local first-run guide."
  def read_bootstrap(root), do: read_document(root, @guide)

  defp read_document(root, name) do
    with {:ok, volume} <- volume(root) do
      read_text(volume, Path.join(root, name), [])
    end
  end

  defp read_text(volume, path, scope) do
    with {:ok, text, _} <-
           Local.read_binary(volume, path, Keyword.put(scope, :max_bytes, @max_bytes)),
         :ok <- validate_text(text) do
      {:ok, text}
    end
  end

  @doc "Report the guide state without creating any files or directories."
  def onboarding_status(root) do
    with_onboarding(root, fn volume, guide, scope ->
      case read_text(volume, guide, scope) do
        {:ok, _} -> {:ok, :pending}
        {:error, :not_found} -> absent_guide_status(root)
        error -> error
      end
    end)
  end

  defp absent_guide_status(root) do
    case artifact(root, @marker) do
      :missing -> {:ok, :uninitialized}
      :present -> {:ok, :complete}
      error -> error
    end
  end

  @doc "Finish onboarding only if the displayed guide still matches the workspace file."
  def complete_onboarding(root, expected) do
    with :ok <- validate_text(expected) do
      with_onboarding(root, fn volume, guide, scope ->
        case read_text(volume, guide, scope) do
          {:ok, ^expected} ->
            with :ok <- ensure_marker(volume, root, scope),
                 do: delete_current_guide(volume, guide, expected, scope)

          {:ok, _changed} ->
            {:error, :conflict}

          {:error, :not_found} ->
            case absent_guide_status(root) do
              {:ok, :complete} -> :ok
              {:ok, :uninitialized} -> {:error, :not_found}
              error -> error
            end

          error ->
            error
        end
      end)
    end
  end

  # An external editor is outside the directory lease. Recheck after marker
  # creation, immediately before the guarded delete.
  defp delete_current_guide(volume, guide, expected, scope) do
    with {:ok, ^expected} <- read_text(volume, guide, scope),
         {:ok, _} <- Local.perform(volume, :file_delete, %{"path" => guide}, scope) do
      :ok
    else
      {:ok, _changed} -> {:error, :conflict}
      {:error, :not_found} -> :ok
      error -> error
    end
  end

  defp with_onboarding(root, fun) do
    with {:ok, volume} <- volume(root) do
      guide = Path.join(root, @guide)

      Local.with_paths(volume, [root, guide, Path.join(root, @marker)], [], fn scope ->
        case artifact(root, @marker) do
          {:error, _} = error -> error
          _ -> fun.(volume, guide, scope)
        end
      end)
    end
  end

  def write(root, name, text, expected) do
    with {:ok, volume, path} <- location(root, name),
         :ok <- validate_text(text),
         :ok <- validate_expected(expected),
         {:ok, ticket} <-
           Local.start_state_operation(volume, path,
             deadline: System.monotonic_time(:millisecond) + 5_000
           ) do
      transition = fn
        %{bytes: ^expected} ->
          rollback = if is_nil(expected), do: :remove, else: {:replace, expected}
          {:ok, %{write: text, rollback: rollback, value: nil}}

        _changed ->
          {:error, :conflict}
      end

      result = Local.run_state_operation(ticket, {:transition_locked, transition})

      case {result, Local.close_state_operation(ticket)} do
        {{:ok, %{publication: :published}}, :ok} ->
          :ok

        {{:error, %{reason: reason, publication: :not_started, cleanup_confirmed: true}}, :ok} ->
          {:error, reason}

        _ ->
          {:error, :save_uncertain}
      end
    end
  end

  defp location(root, name) when name in @names do
    with {:ok, volume} <- volume(root), do: {:ok, volume, Path.join(root, name)}
  end

  defp location(_root, _name), do: {:error, :invalid_input}

  defp volume(root) when is_binary(root) do
    if Path.type(root) == :absolute and Path.expand(root) == root do
      # Check links from the volume root, including any ancestor of the configured workspace.
      {:ok, List.first(Path.split(root))}
    else
      {:error, :invalid_input}
    end
  end

  defp volume(_root), do: {:error, :invalid_input}

  defp validate_expected(nil), do: :ok
  defp validate_expected(text), do: validate_text(text)

  defp validate_text(text) when is_binary(text) and byte_size(text) > @max_bytes,
    do: {:error, :file_limit}

  defp validate_text(text) when is_binary(text) do
    if String.valid?(text), do: :ok, else: {:error, :invalid_encoding}
  end

  defp validate_text(_text), do: {:error, :invalid_input}
end
