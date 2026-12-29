defmodule SynapsisSamgita.API do
  @moduledoc """
  Client for the Samgita agent management API (`/api/agent/*`).

  `conn` is `%{base_url, credential, connection_id}`; `connection_id` is nil only
  for `connect/1`. Every write carries a `command_id` (generated unless given via
  `opts[:command_id]`, so callers can retry an uncertain write verbatim).

  Returns `{:ok, data}` (the response's `"data"`) or
  `{:error, %{status: integer | nil, code: String.t(), detail: term}}`.
  """

  @receive_timeout 10_000

  @type conn :: %{base_url: String.t(), credential: String.t(), connection_id: String.t() | nil}
  @type error :: %{status: non_neg_integer() | nil, code: String.t(), detail: term()}
  @type result :: {:ok, term()} | {:error, error}

  @spec connect(conn, keyword) :: result
  def connect(conn, opts \\ []), do: write(conn, "/connect", %{}, opts)

  @spec list_projects(conn) :: result
  def list_projects(conn), do: read(conn, "/projects", limit: 100)

  @spec project_context(conn, String.t()) :: result
  def project_context(conn, project_id), do: read(conn, "/projects/#{project_id}/context", [])

  @spec get_task(conn, String.t(), String.t()) :: result
  def get_task(conn, project_id, task_id),
    do: read(conn, "/projects/#{project_id}/tasks/#{task_id}", [])

  def get_attempt_report(conn, project_id, attempt_id),
    do: read(conn, "/projects/#{project_id}/attempts/#{attempt_id}/report", [])

  # This read includes live, scoped repository and Issue checks on Samgita.
  def get_pilot_source(conn, project_id, source_id) do
    conn = Map.put_new(conn, :receive_timeout, 45_000)
    read(conn, "/projects/#{project_id}/pilot_sources/#{source_id}", [])
  end

  def add_artifact(conn, project_id, task_id, attrs, opts \\ []),
    do: write(conn, "/projects/#{project_id}/tasks/#{task_id}/artifacts", attrs, opts)

  def github_mapping(conn, project_id, mapping_id),
    do: find(conn, "/projects/#{project_id}/github/repositories", &(&1["id"] == mapping_id))

  def github_delivery(conn, project_id, mapping_id, receipt_id),
    do:
      request(
        conn,
        :get,
        "/projects/#{project_id}/github/repositories/#{mapping_id}/deliveries/#{receipt_id}",
        raw: true
      )

  def find_delivery(conn, project_id, event_id),
    do:
      find(conn, "/projects/#{project_id}/deliveries", fn delivery ->
        delivery["event_id"] == event_id and delivery["agent_id"] == conn.agent_id
      end)

  def get_delivery(conn, project_id, id),
    do: read(conn, "/projects/#{project_id}/deliveries/#{id}", [])

  # A large backlog can push the requested delivery beyond page one. Keep the
  # full read under a single deadline, including re-reads after reconnection.
  defp find(conn, path, predicate),
    do: find(conn, path, predicate, 0, System.monotonic_time(:millisecond) + 20_000)

  defp find(conn, path, predicate, offset, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    with true <- remaining > 0,
         {:ok, page} when is_list(page) <-
           read(Map.put(conn, :receive_timeout, min(remaining, @receive_timeout)), path,
             limit: 100,
             offset: offset
           ) do
      case Enum.find(page, predicate) do
        nil when length(page) == 100 -> find(conn, path, predicate, offset + 100, deadline)
        nil -> {:error, :not_found}
        found -> {:ok, found}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :timeout}
    end
  end

  @spec list_tasks(conn, String.t(), String.t()) :: result
  def list_tasks(conn, project_id, agent_id),
    do: read(conn, "/projects/#{project_id}/tasks", assignee_agent_id: agent_id, limit: 100)

  @spec list_deliveries(conn, String.t()) :: result
  def list_deliveries(conn, project_id),
    do: read(conn, "/projects/#{project_id}/deliveries", limit: 100)

  @doc "Report a final processing status for an accepted delivery (`operation_id`/`fence` from the delivery)."
  @spec report_delivery(conn, String.t(), map(), String.t(), String.t(), map() | nil, keyword) ::
          result
  def report_delivery(conn, project_id, delivery, decision_id, status, result, opts \\ []) do
    body =
      %{
        "expected_version" => delivery["version"],
        "operation_id" => delivery["operation_id"],
        "fence" => delivery["fence"],
        "decision_id" => decision_id,
        "processing_status" => status
      }
      |> then(&if(is_map(result), do: Map.put(&1, "result", result), else: &1))

    write(conn, "/projects/#{project_id}/deliveries/#{delivery["id"]}/report", body, opts)
  end

  @doc "Create logical project work. The coordinator supplies a durable command ID."
  def create_task(conn, project_id, attrs, opts \\ []),
    do: write(conn, "/projects/#{project_id}/tasks", attrs, opts)

  def assign_task(conn, project_id, task_id, version, agent_id, opts \\ []),
    do:
      write(
        conn,
        "/projects/#{project_id}/tasks/#{task_id}/assign",
        %{"expected_version" => version, "assignee_agent_id" => agent_id},
        opts
      )

  def list_events(conn, project_id, after_sequence \\ 0),
    do: read(conn, "/projects/#{project_id}/events", limit: 100, after: after_sequence)

  @spec create_session(conn, String.t(), String.t(), keyword) :: result
  def create_session(conn, project_id, external_id, opts \\ []),
    do: write(conn, "/projects/#{project_id}/sessions", %{"external_id" => external_id}, opts)

  @spec claim(conn, String.t(), String.t(), integer, String.t(), keyword) :: result
  def claim(conn, project_id, task_id, expected_version, session_id, opts \\ []) do
    write(
      conn,
      "/projects/#{project_id}/tasks/#{task_id}/claim",
      %{"expected_version" => expected_version, "session_id" => session_id},
      opts
    )
  end

  @spec proof(conn, String.t(), String.t()) :: {:ok, String.t()} | {:error, error}
  def proof(conn, project_id, attempt_id) do
    with {:ok, %{"proof" => proof}} <- owner_proof(conn, project_id, attempt_id) do
      {:ok, proof}
    end
  end

  def owner_proof(conn, project_id, attempt_id),
    do: read(conn, "/projects/#{project_id}/attempts/#{attempt_id}/proof", [])

  def start(conn, project_id, attempt_id, version, proof, opts \\ []),
    do: attempt(conn, project_id, attempt_id, "start", version, proof, %{}, opts)

  def renew(conn, project_id, attempt_id, version, proof, opts \\ []),
    do: attempt(conn, project_id, attempt_id, "renew", version, proof, %{}, opts)

  def rebind(conn, project_id, attempt_id, version, proof, opts),
    do: attempt(conn, project_id, attempt_id, "rebind", version, proof, %{}, opts)

  def progress(conn, project_id, attempt_id, version, proof, summary, opts \\ []) do
    attempt(
      conn,
      project_id,
      attempt_id,
      "progress",
      version,
      proof,
      %{"payload" => %{"summary" => summary}},
      opts
    )
  end

  def report(
        conn,
        project_id,
        attempt_id,
        version,
        proof,
        outcome,
        effects_resolved,
        result,
        opts \\ []
      )
      when outcome in ["succeeded", "failed"] and is_boolean(effects_resolved) do
    body =
      %{"outcome" => outcome, "effects_resolved" => effects_resolved}
      |> then(&if(is_map(result), do: Map.put(&1, "result", result), else: &1))

    attempt(conn, project_id, attempt_id, "report", version, proof, body, opts)
  end

  defp attempt(conn, project_id, attempt_id, action, version, proof, body, opts) do
    body = Map.merge(body, %{"expected_version" => version, "proof" => proof})
    write(conn, "/projects/#{project_id}/attempts/#{attempt_id}/#{action}", body, opts)
  end

  defp read(conn, path, params), do: request(conn, :get, path, params: params)

  defp write(conn, path, body, opts) do
    command_id = Keyword.get_lazy(opts, :command_id, &Ecto.UUID.generate/0)
    request(conn, :post, path, json: Map.put(body, "command_id", command_id))
  end

  defp request(conn, method, path, req_opts) do
    headers =
      [{"authorization", "Bearer " <> conn.credential}] ++
        if(conn.connection_id, do: [{"x-agent-connection", conn.connection_id}], else: [])

    timeout = Map.get(conn, :receive_timeout, @receive_timeout)
    {params, req_opts} = Keyword.pop(req_opts, :params, [])
    {json, _req_opts} = Keyword.pop(req_opts, :json)
    url = conn.base_url <> "/api/agent" <> path
    query = URI.encode_query(params)
    url = if query == "", do: url, else: url <> "?" <> query

    options = [
      method: method,
      headers: headers,
      timeout: timeout,
      connect_timeout: 5_000,
      retry: false,
      redirect: :manual
    ]

    options =
      if json,
        do: options ++ [body: Formata.JSON.encode!(json), content_type: "application/json"],
        else: options

    promise = HTTP.fetch(url, options)

    try do
      case HTTP.Promise.await(promise) do
        %HTTP.Response{} = response ->
          body = HTTP.Response.read_all(response)

          decoded =
            case Formata.JSON.decode(body) do
              {:ok, value} -> value
              {:error, _} -> body
            end

          # GitHubController's single-object response is unwrapped, unlike
          # DomainAPI's management endpoints.
          if req_opts[:raw] && response.status == 200 && is_map(decoded),
            do: {:ok, decoded},
            else: normalize({:ok, %{status: response.status, body: decoded}})

        {:error, _} = error ->
          normalize(error)
      end
    rescue
      error in HTTP.ResponseError -> normalize({:error, error.reason})
    after
      HTTP.RequestCompletion.abort_and_await(HTTP.Promise.completion(promise), 1_000)
    end
  end

  defp normalize({:ok, %{status: status, body: %{"data" => data}}})
       when status in 200..299,
       do: {:ok, data}

  defp normalize({:ok, %{status: status, body: %{"errors" => %{"code" => code} = errors}}}),
    do:
      {:error, %{status: status, code: code, detail: errors["detail"], fields: errors["fields"]}}

  defp normalize({:ok, %{status: status}}),
    do: {:error, %{status: status, code: "unexpected_response", detail: nil}}

  defp normalize({:error, exception}),
    do:
      {:error,
       %{
         status: nil,
         code: "transport_error",
         detail:
           if(is_exception(exception), do: Exception.message(exception), else: inspect(exception))
       }}
end
