defmodule Synapsis.Backplane.SkillDirectory do
  @moduledoc """
  Registers current Backplane skill sources with the shared notification directory.
  """

  use GenServer

  alias Backplane.SkillProtocol.{Client, Directory, Source.Backplane}
  alias Synapsis.Backplane.Connection
  alias Synapsis.Providers

  @directory __MODULE__.Index
  @max_json_bytes 4 * 1_024 * 1_024
  @call_timeout 5_000

  defmodule Supervisor do
    use Elixir.Supervisor

    def start_link(opts), do: Elixir.Supervisor.start_link(__MODULE__, opts)

    @impl true
    def init(_opts) do
      Elixir.Supervisor.init(
        [
          {Directory, name: Synapsis.Backplane.SkillDirectory.Index, watch: false},
          Synapsis.Backplane.SkillDirectory
        ],
        strategy: :rest_for_one
      )
    end
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def sources_changed, do: GenServer.cast(__MODULE__, :sources_changed)

  @doc "Read the Always return projection for a source with the current authorization."
  def catalog(%Connection{} = source, deadline) do
    cond do
      is_nil(Process.whereis(@directory)) ->
        if Application.get_env(:synapsis_mcp, :skill_directory_enabled, true),
          do: {:error, :temporarily_unavailable},
          else: :http

      legacy?(source) ->
        :http

      true ->
        read_catalog(source, deadline)
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {:noproc, _} -> {:error, :temporarily_unavailable}
    :exit, {:shutdown, _} -> {:error, :temporarily_unavailable}
  end

  @impl true
  def init(_opts) do
    :ok = Providers.subscribe()
    {:ok, %{}, {:continue, :reconcile}}
  end

  @impl true
  def handle_continue(:reconcile, scopes), do: {:noreply, reconcile(scopes)}

  @impl true
  def handle_cast(:sources_changed, scopes), do: {:noreply, reconcile(scopes)}

  @impl true
  def handle_info({:provider_catalog_changed}, scopes), do: {:noreply, reconcile(scopes)}

  @impl true
  def handle_call({:register, id}, _from, scopes) do
    {result, scopes} = register(scopes, id, current_source(id))
    {:reply, result, scopes}
  end

  defp read_catalog(source, deadline) do
    key = scope(source)

    with {:ok, first} <- first_snapshot(source.id, key, deadline),
         {:ok, snapshot} <- await_snapshot(first, key, deadline),
         {:ok, current} <- current_source(source.id),
         true <- scope(current) == key do
      case snapshot.sources[source.id] do
        %{status: status} when status in [:ready, :stale] -> {:ok, snapshot.automatic}
        %{error: %{code: :unsupported_capability}} -> :http
        %{error: %{code: code}} -> {:error, code}
        _ -> {:error, :temporarily_unavailable}
      end
    else
      false -> {:error, :source_unavailable}
      {:error, _} = error -> error
    end
  end

  defp first_snapshot(id, key, deadline) do
    case Directory.snapshot(@directory, key) do
      {:ok, _} = result ->
        result

      {:error, :unknown_scope} ->
        with {:ok, timeout} <- remaining(deadline),
             {:ok, ^key} <- GenServer.call(__MODULE__, {:register, id}, timeout) do
          Directory.snapshot(@directory, key)
        else
          {:ok, _different_scope} -> {:error, :source_unavailable}
          {:error, _} = error -> error
        end
    end
  end

  defp await_snapshot(%{status: :warming}, key, deadline) do
    with {:ok, snapshot} <- Directory.subscribe(@directory, key) do
      try do
        wait_for_snapshot(snapshot, Process.whereis(@directory), key, deadline)
      after
        Directory.unsubscribe(@directory, key)
      end
    end
  end

  defp await_snapshot(snapshot, _key, _deadline), do: {:ok, snapshot}

  defp wait_for_snapshot(%{status: :warming, revision: seen}, directory, key, deadline) do
    with {:ok, timeout} <- remaining(deadline) do
      receive do
        {:skill_directory_updated, ^directory, ^key, revision} when revision > seen ->
          with {:ok, snapshot} <- Directory.snapshot(directory, key),
               do: wait_for_snapshot(snapshot, directory, key, deadline)
      after
        timeout -> {:error, :timeout}
      end
    end
  end

  defp wait_for_snapshot(snapshot, _directory, _key, _deadline), do: {:ok, snapshot}

  defp remaining(deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      ms when ms > 0 -> {:ok, min(ms, @call_timeout)}
      _ -> {:error, :timeout}
    end
  end

  defp reconcile(scopes) do
    sources = Map.new(Connection.list(), &{&1.id, &1})

    Enum.reduce(Enum.uniq(Map.keys(sources) ++ Map.keys(scopes)), scopes, fn id, scopes ->
      {_result, scopes} = register(scopes, id, runtime_source(sources[id]))
      scopes
    end)
  end

  defp register(scopes, id, {:ok, source}) do
    key = scope(source)

    case Map.get(scopes, id) do
      ^key ->
        {{:ok, key}, scopes}

      _other ->
        scopes = unregister(scopes, id)

        with {:ok, client} <-
               Client.new(
                 endpoint: source.endpoint,
                 source_id: id,
                 access_context_id: elem(key, 1),
                 credential_supplier: fn -> current_credential(id, key) end,
                 max_json_bytes: @max_json_bytes,
                 overall_timeout_ms: @call_timeout
               ),
             :ok <-
               Directory.register_scope(@directory, key, sources: [{id, Backplane.new!(client)}]) do
          {{:ok, key}, Map.put(scopes, id, key)}
        else
          error -> {error, scopes}
        end
    end
  end

  defp register(scopes, id, {:error, _} = error), do: {error, unregister(scopes, id)}

  defp unregister(scopes, id) do
    case Map.pop(scopes, id) do
      {nil, scopes} ->
        scopes

      {key, scopes} ->
        :ok = Directory.unregister_scope(@directory, key)
        scopes
    end
  end

  defp current_source(id) do
    with {:ok, source} <- Connection.get(id), do: runtime_source(source)
  end

  defp runtime_source(%Connection{enabled: true} = source) do
    if Connection.surface_enabled?(source, "skills") and not legacy?(source),
      do: Connection.runtime(source),
      else: {:error, :source_unavailable}
  end

  defp runtime_source(_), do: {:error, :source_unavailable}

  defp current_credential(id, key) do
    with {:ok, current} <- current_source(id),
         ^key <- scope(current) do
      {:ok, current.credential}
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp scope(source) do
    identity = {source.provider_id, source.endpoint, source.credential}
    fingerprint = :crypto.hash(:sha256, :erlang.term_to_binary(identity))
    {source.id, Base.url_encode64(fingerprint, padding: false)}
  end

  defp legacy?(source), do: source.connection_options["skill_protocol"] == "legacy"
end
