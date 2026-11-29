defmodule Synapsis.Provider.TitleClient do
  @moduledoc "One bounded title request to an explicitly configured Backplane provider."
  alias Synapsis.{Providers, Provider.Transport.HTTP}

  def generate(input, generation_id) do
    settings = settings()

    with true <-
           settings["enabled"] == true and is_binary(settings["provider_id"]) and
             settings["provider_id"] != "",
         {:ok, provider} <- Providers.get(settings["provider_id"]),
         true <- backplane?(provider),
         {:ok, config} <- Providers.runtime_config(provider.name),
         {:ok, root} <- service_root(config.base_url),
         {:ok, root} <- named_root(root, settings["endpoint"]),
         {:ok, response} <-
           HTTP.json(root <> "/api/llm/titles",
             method: :post,
             headers: headers(config[:api_key]),
             body: Formata.JSON.encode!(%{input: input, generation_id: generation_id}),
             timeout: 20_000,
             max_bytes: 8_192
           ),
         200 <- response.status,
         {:ok, title} <- validate_response(response.body, generation_id) do
      {:ok, title}
    else
      false -> {:error, :title_service_unavailable}
      status when is_integer(status) -> {:error, {:http_status, status}}
      {:error, _} = error -> error
      _ -> {:error, :invalid_title_response}
    end
  end

  def settings do
    case Synapsis.Config.Store.get(:title_service, "session-titles") do
      {:ok, settings} -> settings
      {:error, :not_found} -> %{"enabled" => false, "provider_id" => "", "endpoint" => ""}
    end
  end

  def configure(attrs) do
    enabled = attrs["enabled"] in [true, "true"]
    provider_id = attrs["provider_id"] || ""
    endpoint = String.trim(attrs["endpoint"] || "")

    with true <-
           endpoint == "" or
             (byte_size(endpoint) <= 63 and Regex.match?(~r/\A[a-z0-9][a-z0-9-]*\z/, endpoint)),
         true <-
           (not enabled and provider_id == "") or
             Enum.any?(connections(), &(&1.id == provider_id)),
         {:ok, _} <-
           Synapsis.Config.Store.put(:title_service, %{
             id: "session-titles",
             enabled: enabled,
             provider_id: if(provider_id == "", do: nil, else: provider_id),
             endpoint: endpoint
           }) do
      :ok
    else
      _ -> {:error, :invalid_title_service}
    end
  end

  def connections do
    {:ok, providers} = Providers.list()
    Enum.filter(providers, &backplane?/1)
  end

  defp backplane?(provider) do
    provider.preset == "backplane" or (provider.config || %{})["managed_by"] == "backplane" or
      (provider.config || %{})["preset"] == "backplane"
  end

  defp named_root(root, endpoint) when endpoint in [nil, ""], do: {:ok, root}

  defp named_root(root, endpoint) do
    case Regex.run(~r{/endpoints/([^/]+)$}, URI.parse(root).path || "") do
      [_, ^endpoint] -> {:ok, root}
      [_, _] -> {:error, :endpoint_mismatch}
      nil -> {:ok, root <> "/endpoints/" <> endpoint}
    end
  end

  def service_root(base_url) when is_binary(base_url) do
    uri = URI.parse(base_url)

    if uri.scheme in ["http", "https"] and is_binary(uri.host) and is_nil(uri.query) and
         is_nil(uri.fragment) and is_nil(uri.userinfo) do
      path = String.trim_trailing(uri.path || "", "/")
      path = String.replace_suffix(path, "/v1", "")
      {:ok, URI.to_string(%{uri | path: path})}
    else
      {:error, :invalid_title_service}
    end
  end

  def service_root(_), do: {:error, :invalid_title_service}

  def validate_response(body, generation_id) when is_map(body) do
    title = body["title"]

    if body["generation_id"] == generation_id and is_binary(title) and String.valid?(title) and
         String.length(title) in 1..80 and String.trim(title) != "" and
         not Regex.match?(~r/[\x00-\x1F\x7F]/u, title) and
         opaque?(body["request_id"]) and opaque?(body["policy_version"]) do
      {:ok, title}
    else
      {:error, :invalid_title_response}
    end
  end

  def validate_response(_, _), do: {:error, :invalid_title_response}

  defp opaque?(value),
    do:
      is_binary(value) and byte_size(value) in 1..128 and
        Regex.match?(~r/\A[\x20-\x7E]+\z/, value)

  defp headers(key) when is_binary(key) and key != "",
    do: [{"content-type", "application/json"}, {"authorization", "Bearer " <> key}]

  defp headers(_), do: [{"content-type", "application/json"}]
end
