defmodule SynapsisSamgita.Execution.Pilot.Workspace do
  @moduledoc """
  The operator registers a dedicated checkout and two trusted, absolute
  sandbox launchers. Both run with that checkout as cwd. Only the worker may
  write .git. The regression launcher returns 1 for a reproduced defect and 0
  for a fix. No commands, credentials or raw logs come from the Issue.
  """
  alias SynapsisSamgita.Execution.Pilot.Command

  @extensions ~w(.ex .exs .rs .go .ts .tsx .js .jsx .dart .rb .php .py .c .h .cpp .hpp)
  @paths ~w(lib/ src/ test/)
  @git [
    "git",
    "-c",
    "core.hooksPath=/dev/null",
    "-c",
    "core.fsmonitor=false",
    "-c",
    "protocol.allow=never",
    "-c",
    "commit.gpgSign=false",
    "-c",
    "user.name=Synapsis Pilot",
    "-c",
    "user.email=synapsis-pilot@localhost"
  ]

  def valid?(%{"path" => path, "regression" => regression, "test" => test} = cfg)
      when is_binary(path) do
    prefixes = Map.get(cfg, "paths", @paths)

    path == Path.expand(path) and not String.contains?(path, [":", "\n", "\r"]) and
      is_list(prefixes) and prefixes != [] and
      Enum.all?(
        prefixes,
        &(is_binary(&1) and String.starts_with?(&1, @paths) and String.ends_with?(&1, "/"))
      ) and
      Enum.all?([regression, test], fn
        [program | _] = args when is_binary(program) ->
          program == Path.expand(program) and not String.starts_with?(program, path <> "/") and
            Enum.all?(args, &(is_binary(&1) and not String.contains?(&1, <<0>>)))

        _ ->
          false
      end)
  end

  def valid?(_), do: false

  def prepare(%{"path" => path} = cfg, source, branch, previous) do
    parent = if previous, do: previous["head_sha"], else: source["base_sha"]

    with :ok <- origin(path, source),
         {:ok, ^parent} <- git(path, ["rev-parse", "HEAD"]),
         {:ok, ""} <- status(path),
         :ok <- switch(path, branch, parent, previous),
         :ok <- current(path, branch, parent),
         {:ok, baseline} <- baseline(cfg, previous),
         :ok <- current(path, branch, parent),
         {:ok, ""} <- status(path) do
      {:ok, baseline}
    else
      {:error, _} = error -> error
      _ -> {:error, :checkout_dirty}
    end
  end

  defp switch(path, branch, parent, nil) do
    case git(path, ["switch", "--no-overwrite-ignore", "-c", branch, parent]) do
      {:ok, _} -> :ok
      _ -> {:error, :task_branch_occupied}
    end
  end

  defp switch(_, _, _, _), do: :ok

  defp baseline(cfg, nil), do: test(cfg, "regression", 1)

  defp baseline(_, %{"tests" => %{"baseline" => %{"exit_code" => 1} = baseline}}),
    do: {:ok, baseline}

  defp baseline(_, _), do: {:error, :missing_previous_baseline}

  def verify(%{"path" => path} = cfg, source, branch, parent, baseline) do
    with :ok <- checkout(path, source, branch, parent),
         {:ok, changed} <- status(path),
         :ok <- allowed(changed, Map.get(cfg, "paths", @paths)),
         {:ok, _} <- git(path, ["add", "-A", "--", "."]),
         {:ok, tree} <- staged(path, cfg),
         {:ok, regression} <- test(cfg, "regression", 0),
         :ok <- unchanged(path, tree),
         {:ok, suite} <- test(cfg, "test", 0),
         :ok <- unchanged(path, tree),
         :ok <- current(path, branch, parent),
         {:ok, _} <- git(path, ["commit", "-m", "Fix issue ##{source["issue_number"]}"]),
         {:ok, head} <- git(path, ["rev-parse", "HEAD"]),
         {:ok, ^tree} <- git(path, ["rev-parse", "HEAD^{tree}"]),
         {:ok, ^parent} <- git(path, ["show", "-s", "--format=%P", "HEAD"]),
         :ok <- current(path, branch, head),
         {:ok, ""} <- status(path) do
      tests = %{
        "command" => "regression + test",
        "exit_code" => 0,
        "summary" => "Regression reproduced on base, regression and suite passed on candidate.",
        "baseline" => baseline,
        "regression" => regression,
        "suite" => suite,
        "tree_sha" => tree
      }

      {:ok, head, tests}
    else
      {:error, _} = error -> error
      _ -> {:error, :unverified_tree}
    end
  end

  defp origin(path, source) do
    origin = "https://github.com/#{source["repository"]}.git"

    with {:ok, %File.Stat{type: :directory}} <- File.lstat(Path.join(path, ".git")),
         {:ok, ^path} <- git(path, ["rev-parse", "--show-toplevel"]),
         {:ok, ^origin} <- git(path, ["remote", "get-url", "--all", "origin"]),
         {:ok, ^origin} <- git(path, ["remote", "get-url", "--push", "--all", "origin"]) do
      :ok
    else
      _ -> {:error, :checkout_mismatch}
    end
  end

  def checkout(path, source, branch, head) do
    with :ok <- origin(path, source), do: current(path, branch, head)
  end

  defp current(path, branch, head) do
    expected = Enum.join([path, head, branch], "\n")

    case git(path, ["rev-parse", "--show-toplevel", "HEAD", "--abbrev-ref", "HEAD"]) do
      {:ok, ^expected} -> :ok
      _ -> {:error, :checkout_mismatch}
    end
  end

  defp status(path) do
    git(path, ["status", "--porcelain=v1", "--no-renames", "--untracked-files=all", "-z"])
  end

  defp allowed("", _), do: {:error, :no_changes}

  defp allowed(changed, prefixes) do
    if Enum.all?(String.split(changed, <<0>>, trim: true), fn
         <<_::binary-size(2), " ", name::binary>> ->
           String.valid?(name) and String.starts_with?(name, prefixes) and
             Regex.match?(~r/\A[a-zA-Z0-9_-]+(?:\/[a-zA-Z0-9_-]+)*[a-zA-Z0-9_.-]*\z/, name) and
             Path.extname(name) in @extensions and
             not Regex.match?(
               ~r/(?:^|\/)(?:release|deploy|ci|workflows?|publish|config|mix|build)(?:[.\/_-]|$)/i,
               name
             )

         _ ->
           false
       end),
       do: :ok,
       else: {:error, :protected_path}
  end

  defp staged(path, cfg) do
    with {:ok, changed} <- status(path),
         :ok <- allowed(changed, Map.get(cfg, "paths", @paths)),
         {:ok, raw} <- git(path, ["diff", "--cached", "--raw", "--no-renames", "HEAD"]),
         true <-
           raw != "" and
             Enum.all?(
               String.split(raw, "\n"),
               &Regex.match?(~r/^:(100644|000000) (100644|000000) /, &1)
             ) do
      git(path, ["write-tree"])
    else
      _ -> {:error, :invalid_diff}
    end
  end

  defp unchanged(path, tree) do
    with {:ok, ^tree} <- git(path, ["write-tree"]),
         {:ok, ""} <- git(path, ["diff", "--exit-code", "--no-ext-diff"]),
         {:ok, ""} <- git(path, ["ls-files", "--others", "--exclude-standard"]) do
      :ok
    else
      _ -> {:error, :changed_during_verification}
    end
  end

  defp test(cfg, name, expected) do
    case Command.run(cfg["path"], cfg[name], 20_000) do
      {:ok, ^expected, output} ->
        digest = :crypto.hash(:sha256, output) |> Base.encode16(case: :lower)
        {:ok, %{"exit_code" => expected, "log_sha256" => digest}}

      {:ok, _, _} when expected == 1 ->
        {:error, :defect_not_reproduced}

      {:ok, _, _} ->
        {:error, :tests_failed}

      _ ->
        {:error, :test_unavailable}
    end
  end

  defp git(path, args) do
    case Command.run(path, @git ++ args, 20_000) do
      {:ok, 0, data} -> {:ok, String.trim_trailing(data, "\n")}
      _ -> {:error, :git_failed}
    end
  end
end
