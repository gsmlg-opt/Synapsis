defmodule Synapsis.Provider.WebFetch.Firecrawl do
  @moduledoc "Fetch rendered HTML and navigation metadata from the Firecrawl v2 scrape API."

  alias Synapsis.Credentials
  alias Synapsis.Provider.WebSearch.Transport

  @cloud "https://api.firecrawl.dev"
  @max_body 750_000

  def document(url, config, timeout) when is_integer(timeout) and timeout > 0 do
    with {:ok, endpoint} <- endpoint(config["base_url"] || @cloud),
         {:ok, auth} <- authorization(endpoint, config["credential_id"]),
         headers = [{"accept", "application/json"}, {"content-type", "application/json"} | auth],
         body = %{"url" => url, "formats" => ["rawHtml"], "timeout" => timeout},
         {:ok, payload} <-
           Transport.json(:post, URI.to_string(endpoint), headers, body, timeout,
             max_bytes: 6 * @max_body + 65_536
           ) do
      document(payload)
    end
  end

  def document(_, _, _), do: {:error, :timeout}

  defp endpoint(value) when is_binary(value) do
    with {:ok, %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil} = uri} <-
           URI.new(value),
         true <- scheme in ["http", "https"] and is_binary(host) and host != "",
         true <- String.downcase(host) != "api.firecrawl.dev" or scheme == "https" do
      path = (uri.path || "") |> String.trim_trailing("/") |> String.trim_trailing("/v2")
      {:ok, %{uri | path: path <> "/v2/scrape"}}
    else
      _ -> {:error, :invalid_endpoint}
    end
  end

  defp endpoint(_), do: {:error, :invalid_endpoint}

  defp authorization(endpoint, id) when id in [nil, ""] do
    if String.downcase(endpoint.host) == "api.firecrawl.dev",
      do: {:error, :credential_unavailable},
      else: {:ok, []}
  end

  defp authorization(_endpoint, id) do
    with {:ok, key} <- Credentials.resolve(id), do: {:ok, [{"authorization", "Bearer " <> key}]}
  end

  defp document(%{
         "success" => true,
         "data" => %{"rawHtml" => body, "metadata" => %{"url" => url, "statusCode" => status}}
       })
       when is_binary(body) and byte_size(body) <= @max_body and is_binary(url) and
              status in 200..299 do
    {:ok, %{body: body, status: status, headers: [{"content-type", "text/html; charset=utf-8"}]},
     url}
  end

  defp document(%{"data" => %{"rawHtml" => body}})
       when is_binary(body) and byte_size(body) > @max_body,
       do: {:error, :response_too_large}

  defp document(_), do: {:error, :unsuccessful_scrape}
end
