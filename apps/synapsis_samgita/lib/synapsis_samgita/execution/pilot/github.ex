defmodule SynapsisSamgita.Execution.Pilot.GitHub do
  @moduledoc """
  Restricted github.com publisher. Mutating requests have no transport retries.
  The caller journals each intent, then independently reads its exact outcome.
  """
  alias SynapsisSamgita.Execution.Pilot.Command
  alias SynapsisSamgita.PilotCredentials

  def repository(source) do
    with {:ok, %{"full_name" => repo, "id" => id}} <- request(source, :get, ""),
         true <- repo == source["repository"] and to_string(id) == source["repository_id"] do
      :ok
    else
      _ -> {:error, :repository_mismatch}
    end
  end

  def head(source, branch) do
    ref = "refs/heads/" <> branch

    case request(source, :get, "/git/ref/heads/" <> branch) do
      {:ok, %{"ref" => ^ref, "object" => %{"type" => "commit", "sha" => sha}}}
      when is_binary(sha) ->
        {:ok, sha}

      {:error, 404} ->
        {:ok, nil}

      _ ->
        {:error, :unconfirmed_ref}
    end
  end

  def pulls(source, branch) do
    [owner, _] = String.split(source["repository"], "/")
    # A closed PR, another base or more than one result all need review.
    query = URI.encode_query(state: "all", head: owner <> ":" <> branch, per_page: 2)
    request(source, :get, "/pulls?" <> query)
  end

  def open(source, branch) do
    request(source, :post, "/pulls", %{
      "base" => source["base_ref"],
      "head" => branch,
      "title" => "Fix issue ##{source["issue_number"]}",
      "body" => "Refs ##{source["issue_number"]}. Pending human review."
    })
  end

  # Run authenticated Git only against a new bare repository. Never consult
  # worktree hooks, remotes, helpers or URL rewrites with a credential present.
  # The expected remote tip is either absent or the sole verified parent.
  def push(source, path, branch, parent, sha) do
    dir = Path.join(System.tmp_dir!(), "synapsis-publish-" <> Ecto.UUID.generate())

    with :ok <- File.mkdir(dir) do
      try do
        with :ok <- File.chmod(dir, 0o700),
             {:ok, 0, _} <- Command.run(dir, ["git", "init", "--bare", "--template="], 5_000),
             {:ok, token} <- PilotCredentials.github() do
          ref = "refs/heads/" <> branch
          remote = "https://github.com/#{source["repository"]}.git"
          header = "Authorization: Basic " <> Base.encode64("x-access-token:" <> token)

          env = %{
            "GIT_ALTERNATE_OBJECT_DIRECTORIES" => Path.join(path, ".git/objects"),
            "GIT_ALLOW_PROTOCOL" => "https",
            "SYNAPSIS_GIT_HEADER" => header
          }

          args = [
            "git",
            "-c",
            "http.followRedirects=false",
            "-c",
            "credential.helper=",
            "--config-env=http.extraHeader=SYNAPSIS_GIT_HEADER",
            "push",
            "--no-verify",
            "--force-with-lease=#{ref}:#{parent}",
            remote,
            "#{sha}:#{ref}"
          ]

          case Command.run(dir, args, 20_000, env) do
            {:ok, 0, _} -> :ok
            _ -> {:error, :unconfirmed_push}
          end
        else
          _ -> {:error, :publisher_unavailable}
        end
      after
        File.rm_rf(dir)
      end
    end
  rescue
    _ -> {:error, :unconfirmed_push}
  end

  defp request(source, method, suffix, payload \\ nil) do
    with {:ok, token} <- PilotCredentials.github() do
      headers = [
        {"authorization", "Bearer " <> token},
        {"accept", "application/vnd.github+json"},
        {"user-agent", "synapsis-pilot"}
      ]

      options = [
        method: method,
        headers: headers,
        timeout: 10_000,
        connect_timeout: 5_000,
        retry: false,
        redirect: :manual
      ]

      options =
        if payload,
          do: options ++ [body: Formata.JSON.encode!(payload), content_type: "application/json"],
          else: options

      promise =
        HTTP.fetch("https://api.github.com/repos/" <> source["repository"] <> suffix, options)

      try do
        case HTTP.Promise.await(promise) do
          %HTTP.Response{status: status} = response when status in 200..299 ->
            response |> HTTP.Response.read_all() |> Formata.JSON.decode()

          %HTTP.Response{status: status} ->
            {:error, status}

          _ ->
            {:error, :github_unavailable}
        end
      after
        HTTP.RequestCompletion.abort_and_await(HTTP.Promise.completion(promise), 1_000)
      end
    end
  rescue
    _ -> {:error, :github_unavailable}
  catch
    :exit, _ -> {:error, :github_unavailable}
  end
end
