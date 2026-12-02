defmodule Synapsis.PluginMarketplace.Git do
  @moduledoc false
  @timeout_ms 60_000
  @max_files 10_000
  @max_bytes 33_554_432

  @doc """
  Clone one HTTPS Git repository and return its regular files.

  Accepts GitHub, GitLab, Gitea, and any other HTTPS Git host. A local absolute
  path is accepted only when tests enable `:allow_local_marketplace_git`.
  Symlinks are skipped. Credentials stay in the process environment.
  """
  def snapshot(url, ref, opts \\ []) do
    with :ok <- validate_url(url),
         :ok <- validate_ref(ref) do
      directory = Path.join(System.tmp_dir!(), "synapsis-marketplace-" <> Ecto.UUID.generate())

      try do
        with :ok <- clone(url, ref, directory, opts),
             {:ok, files, modes} <- read_worktree(directory) do
          {:ok, files, modes}
        end
      after
        File.rm_rf(directory)
      end
    end
  end

  def validate_url(url) when is_binary(url) do
    cond do
      local_url?(url) -> :ok
      https_repository?(url) -> :ok
      true -> {:error, :invalid_marketplace_url}
    end
  end

  def validate_url(_), do: {:error, :invalid_marketplace_url}

  def validate_ref(ref) when ref in [nil, "", "HEAD"], do: :ok

  def validate_ref(ref) when is_binary(ref) do
    if byte_size(ref) in 1..255 and
         Regex.match?(~r/\A[A-Za-z0-9._\/-]+\z/, ref) and
         not String.starts_with?(ref, "-") and
         not String.contains?(ref, "..") do
      :ok
    else
      {:error, :invalid_git_ref}
    end
  end

  def validate_ref(_), do: {:error, :invalid_git_ref}

  defp clone(url, ref, directory, opts) do
    ref = if ref in [nil, ""], do: "HEAD", else: ref

    args =
      [
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "protocol.ext.allow=never",
        "clone",
        "--depth",
        "1",
        "--quiet"
      ] ++
        if(ref == "HEAD", do: [], else: ["--branch", ref]) ++
        ["--", url, directory]

    with {:ok, env} <- auth_env(url, opts) do
      case run(args, env) do
        {:ok, _} -> :ok
        {:error, :git_not_found} -> {:error, :git_not_found}
        {:error, :timeout} -> {:error, :marketplace_unreachable}
        {:error, _} -> {:error, :marketplace_unreachable}
      end
    end
  end

  defp auth_env(url, opts) do
    token = Keyword.get(opts, :token)
    username = Keyword.get(opts, :username) || "x-access-token"

    base = %{
      "GIT_TERMINAL_PROMPT" => "0",
      "GIT_CONFIG_NOSYSTEM" => "1",
      "GIT_CONFIG_GLOBAL" => "/dev/null",
      "GIT_CONFIG_SYSTEM" => "/dev/null"
    }

    cond do
      token in [nil, ""] ->
        {:ok, base}

      header_safe?(username) and not String.contains?(username, ":") and header_safe?(token) ->
        {:ok,
         Map.merge(base, %{
           "GIT_CONFIG_COUNT" => "2",
           "GIT_CONFIG_KEY_0" => "http.#{url}.extraheader",
           "GIT_CONFIG_VALUE_0" =>
             "Authorization: Basic " <> Base.encode64(username <> ":" <> token),
           "GIT_CONFIG_KEY_1" => "http.followRedirects",
           "GIT_CONFIG_VALUE_1" => "false"
         })}

      true ->
        {:error, :credential_unavailable}
    end
  end

  defp header_safe?(value) when is_binary(value) do
    value != "" and String.valid?(value) and not Regex.match?(~r/[[:cntrl:]]/, value)
  end

  defp header_safe?(_), do: false

  defp read_worktree(directory) do
    case walk(directory, directory, %{}, %{}, 0) do
      {:ok, files, modes, _total} -> {:ok, files, modes}
      error -> error
    end
  end

  defp walk(root, directory, files, modes, total) do
    case File.ls(directory) do
      {:ok, names} ->
        Enum.reduce_while(names, {:ok, files, modes, total}, fn name,
                                                                {:ok, files, modes, total} ->
          path = Path.join(directory, name)

          cond do
            name == ".git" ->
              {:cont, {:ok, files, modes, total}}

            true ->
              case File.lstat(path) do
                {:ok, %{type: :directory}} ->
                  case walk(root, path, files, modes, total) do
                    {:ok, files, modes, total} -> {:cont, {:ok, files, modes, total}}
                    error -> {:halt, error}
                  end

                {:ok, %{type: :symlink}} ->
                  {:cont, {:ok, files, modes, total}}

                {:ok, %{type: :regular, size: size, mode: mode}} ->
                  relative = Path.relative_to(path, root)

                  if map_size(files) < @max_files and total + size <= @max_bytes do
                    case File.read(path) do
                      {:ok, bytes} ->
                        file_mode = if Bitwise.band(mode, 0o111) == 0, do: 0o644, else: 0o755

                        {:cont,
                         {:ok, Map.put(files, relative, bytes),
                          Map.put(modes, relative, file_mode), total + size}}

                      {:error, _} ->
                        {:halt, {:error, :marketplace_unreachable}}
                    end
                  else
                    {:halt, {:error, :snapshot_too_large}}
                  end

                {:ok, _} ->
                  {:halt, {:error, :unsupported_git_entry}}

                {:error, _} ->
                  {:halt, {:error, :marketplace_unreachable}}
              end
          end
        end)

      {:error, _} ->
        {:error, :marketplace_unreachable}
    end
  end

  defp run(args, extra_env) do
    case System.find_executable("git") do
      nil ->
        {:error, :git_not_found}

      git ->
        try do
          port =
            Port.open({:spawn_executable, git}, [
              :binary,
              :exit_status,
              :stderr_to_stdout,
              {:args, args},
              {:env, port_env(extra_env)}
            ])

          collect(port, 0, System.monotonic_time(:millisecond) + @timeout_ms)
        rescue
          ArgumentError -> {:error, :git_failed}
        end
    end
  end

  # Replace the environment. Passing the process environment through would let a
  # crash report print credentials, and Git would also read the operator's
  # credential helper and insteadOf rules.
  defp port_env(extra) do
    inherited =
      Map.new(
        ~w(PATH HOME TMPDIR LANG LC_ALL http_proxy https_proxy HTTP_PROXY HTTPS_PROXY no_proxy NO_PROXY ALL_PROXY),
        fn key ->
          {key, System.get_env(key)}
        end
      )

    inherited
    |> Map.merge(extra)
    |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
    |> Enum.map(fn {key, value} -> {String.to_charlist(key), String.to_charlist(value)} end)
  end

  defp collect(port, received, deadline) do
    receive do
      {^port, {:data, data}} ->
        if received + byte_size(data) <= 65_536 do
          collect(port, received + byte_size(data), deadline)
        else
          close_port(port)
          {:error, :output_too_large}
        end

      {^port, {:exit_status, 0}} ->
        {:ok, ""}

      {^port, {:exit_status, _status}} ->
        {:error, :git_failed}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        close_port(port)
        {:error, :timeout}
    end
  end

  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp local_url?(url) do
    Application.get_env(:synapsis_mcp, :allow_local_marketplace_git, false) and
      Path.type(url) == :absolute and not String.contains?(url, ["\0", "\\"])
  end

  defp https_repository?(url) do
    with false <- Regex.match?(~r/[[:space:][:cntrl:]\\]/, url),
         {:ok,
          %URI{
            scheme: "https",
            host: host,
            port: port,
            path: path,
            userinfo: nil,
            query: nil,
            fragment: nil
          }} <- URI.new(url),
         true <- valid_host?(host) and is_integer(port) and port in 1..65_535 do
      repository_path?(path)
    else
      _ -> false
    end
  end

  defp repository_path?("/" <> _ = path) do
    case String.split(String.trim_trailing(path, "/"), "/", trim: true) do
      segments when length(segments) >= 2 ->
        Enum.all?(segments, &(&1 not in ["", ".", ".."]))

      _ ->
        false
    end
  end

  defp repository_path?(_), do: false

  defp valid_host?(host) when is_binary(host) and host != "" do
    Regex.match?(~r/\A[A-Za-z0-9.-]+\z/, host) or
      match?({:ok, _}, :inet.parse_ipv6_address(String.to_charlist(host)))
  end

  defp valid_host?(_), do: false
end
