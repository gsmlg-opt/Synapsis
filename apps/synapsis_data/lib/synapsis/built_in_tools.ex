defmodule Synapsis.BuiltInTools do
  @moduledoc "Host-wide defaults and saved credential references for built-in tools."

  alias Synapsis.Config.Store

  @browser %{"port" => 9222, "idle_timeout_seconds" => 300}
  @defaults %{"browser" => @browser, "web_fetch" => %{"backend" => "elixir"}, "web_search" => %{}}
  @search_overrides %{
    "tavily_search" => ~w(tavily),
    "firecrawl_search" => ~w(firecrawl firecrawl-free)
  }
  @names %{
    "browser" => "Browser",
    "web_fetch" => "Web Fetch",
    "web_search" => "Web Search",
    "tavily_search" => "Tavily Search",
    "firecrawl_search" => "Firecrawl Search"
  }

  def get do
    case Store.get(:built_in_tools, "default") do
      {:ok, record} -> Map.merge(@defaults, Map.delete(record, "id"))
      {:error, :not_found} -> @defaults
    end
  end

  @doc "Save changed form sections while preserving independent edits made since the form opened."
  def save(submitted, original) when is_map(submitted) and is_map(original) do
    Store.with_write_lock(fn ->
      current = get()

      with {:ok, updated} <- merge_sections(submitted, original, current) do
        if updated == current do
          {:ok, current}
        else
          case Store.put(:built_in_tools, Map.put(updated, "id", "default")) do
            {:ok, _} -> {:ok, updated}
            error -> error
          end
        end
      end
    end)
    |> case do
      {:error, message} when is_binary(message) -> {:error, message}
      {:error, _} -> {:error, "Could not save built-in tool settings."}
      success -> success
    end
  end

  def credential_references(id) when is_binary(id) do
    for {section, %{"credential_id" => ^id}} <- get() do
      %{id: section, name: Map.fetch!(@names, section), kind: :built_in_tool}
    end
  end

  # Config.Store uses this on both writes and external TOML reload. Advanced search
  # options retain their existing provider-specific validation in the search adapter.
  @doc false
  def validate_record(%{"id" => "default"} = record) do
    settings = Map.merge(@defaults, Map.delete(record, "id"))

    with true <- Map.keys(settings) -- Map.keys(@names) == [],
         true <- Enum.all?(settings, fn {_, section} -> is_map(section) end),
         {:ok, browser} <- browser(settings["browser"]),
         {:ok, fetch} <- fetch(settings["web_fetch"]) do
      {:ok, Map.merge(settings, %{"id" => "default", "browser" => browser, "web_fetch" => fetch})}
    else
      _ -> {:error, :invalid_built_in_tools}
    end
  end

  def validate_record(_), do: {:error, :invalid_built_in_tools}

  defp merge_sections(submitted, original, current) do
    Enum.reduce_while(Map.take(submitted, Map.keys(@names)), {:ok, current}, fn {key, params},
                                                                                {:ok, acc} ->
      before = Map.get(original, key, @defaults[key])

      with true <- is_map(params),
           {:ok, value} <- section(key, before, params) do
        cond do
          value == before or value == current[key] ->
            {:cont, {:ok, acc}}

          before != current[key] ->
            {:halt, {:error, "#{@names[key]} changed in another editor. Reload before saving."}}

          is_nil(value) ->
            {:cont, {:ok, Map.delete(acc, key)}}

          true ->
            case validate_credential(key, value) do
              :ok -> {:cont, {:ok, Map.put(acc, key, value)}}
              error -> {:halt, error}
            end
        end
      else
        false -> {:halt, {:error, "Invalid #{@names[key]} settings."}}
        error -> {:halt, error}
      end
    end)
  end

  defp section("browser", before, params), do: browser(Map.merge(before, params))

  defp section("web_fetch", before, params) do
    fetch(
      Map.merge(
        before,
        Map.take(params, ~w(backend lightpanda_executable base_url credential_id))
      )
    )
  end

  defp section("web_search", before, params) do
    provider = params["provider"]

    cond do
      provider in [nil, ""] ->
        {:ok, %{}}

      provider not in ~w(ollama exa tavily) and provider != before["provider"] ->
        {:error, "Select a Web Search backend."}

      true ->
        existing =
          cond do
            provider == before["provider"] -> before
            provider == "ollama" -> %{"mode" => "cloud"}
            true -> %{}
          end

        with {:ok, selected} <- optional_fields(params, ~w(base_url credential_id)),
             :ok <- validate_url(selected["base_url"]) do
          {:ok,
           existing
           |> Map.drop(Map.keys(params))
           |> Map.merge(selected)
           |> Map.put("provider", provider)}
        end
    end
  end

  defp section(key, before, params) when is_map_key(@search_overrides, key) do
    providers = Map.fetch!(@search_overrides, key)
    default = hd(providers)
    existing = before || %{}
    provider = Map.get(params, "provider", if(before, do: existing["provider"] || default))

    cond do
      provider in [nil, ""] ->
        {:ok, nil}

      provider not in providers ->
        {:error, "Select a #{@names[key]} backend."}

      true ->
        fields = ~w(base_url credential_id)
        active_fields = if provider == "firecrawl-free", do: ["base_url"], else: fields

        with {:ok, values} <- optional_fields(Map.merge(existing, params), active_fields),
             :ok <- validate_url(values["base_url"]) do
          updated = Map.merge(Map.drop(existing, fields), values)

          # Legacy dedicated sections infer their provider from the section name.
          if before && not Map.has_key?(before, "provider") && provider == default,
            do: {:ok, updated},
            else: {:ok, Map.put(updated, "provider", provider)}
        end
    end
  end

  defp fetch(%{"backend" => "elixir"}), do: {:ok, %{"backend" => "elixir"}}

  defp fetch(%{"backend" => "lightpanda"} = params) do
    with {:ok, values} <- optional_fields(params, ["lightpanda_executable"]),
         do: {:ok, Map.put(values, "backend", "lightpanda")}
  end

  defp fetch(%{"backend" => "firecrawl"} = params) do
    with {:ok, values} <- optional_fields(params, ~w(credential_id base_url)),
         :ok <- validate_url(values["base_url"]) do
      {:ok, Map.put(values, "backend", "firecrawl")}
    end
  end

  defp fetch(_), do: {:error, "Select a Web Fetch backend."}

  defp browser(params) do
    with {:ok, port} <- integer(params["port"], @browser["port"], 1..65_535, "CDP port"),
         {:ok, idle} <-
           integer(
             params["idle_timeout_seconds"],
             @browser["idle_timeout_seconds"],
             0..4_294_967,
             "Idle timeout"
           ),
         {:ok, values} <- optional_fields(params, ["startup_command"]) do
      {:ok, Map.merge(values, %{"port" => port, "idle_timeout_seconds" => idle})}
    end
  end

  defp optional_fields(params, keys) do
    Enum.reduce_while(Map.take(params, keys), {:ok, %{}}, fn
      {_, nil}, acc ->
        {:cont, acc}

      {key, value}, {:ok, acc} when is_binary(value) ->
        if String.valid?(value) and not String.contains?(value, <<0>>) do
          case String.trim(value) do
            "" -> {:cont, {:ok, acc}}
            text -> {:cont, {:ok, Map.put(acc, key, text)}}
          end
        else
          {:halt, {:error, "Invalid text in built-in tool settings."}}
        end

      _, _ ->
        {:halt, {:error, "Expected text in built-in tool settings."}}
    end)
  end

  defp integer(value, default, _range, _name) when value in [nil, ""], do: {:ok, default}

  defp integer(value, _, first..last//1, _name)
       when is_integer(value) and value >= first and value <= last,
       do: {:ok, value}

  defp integer(value, default, range, name) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> integer(n, default, range, name)
      _ -> {:error, "#{name} must be a whole number in #{inspect(range)}."}
    end
  end

  defp integer(_, _, range, name),
    do: {:error, "#{name} must be a whole number in #{inspect(range)}."}

  defp validate_url(nil), do: :ok

  defp validate_url(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}}
      when scheme in ~w(http https) and is_binary(host) and host != "" ->
        :ok

      _ ->
        {:error, "Enter an HTTP or HTTPS base URL without credentials, query or fragment."}
    end
  end

  defp validate_credential(section, %{"credential_id" => id}) do
    case Store.get(:credential, id) do
      {:ok, _} -> :ok
      _ -> {:error, "Choose an existing credential for #{@names[section]}."}
    end
  end

  defp validate_credential("web_search", %{"provider" => p}) when p in ~w(ollama exa tavily),
    do: {:error, "Choose a saved credential for Web Search."}

  defp validate_credential("firecrawl_search", %{"provider" => "firecrawl-free"}), do: :ok

  defp validate_credential(key, _value) when is_map_key(@search_overrides, key),
    do: {:error, "Choose a saved credential for #{@names[key]}."}

  defp validate_credential("web_fetch", %{"backend" => "firecrawl"} = fetch) do
    if String.downcase(URI.parse(fetch["base_url"] || "https://api.firecrawl.dev").host) ==
         "api.firecrawl.dev",
       do: {:error, "Choose a saved credential for Firecrawl."},
       else: :ok
  end

  defp validate_credential(_section, _value), do: :ok
end
