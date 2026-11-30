defmodule Synapsis.Agent.Tools.Web.Fetch do
  @moduledoc "Native readable fetch using this host's configured acquisition backend."

  alias Backplane.AgentRuntime.{Codex, Error, InputSchema}
  alias Backplane.AgentRuntime.Codex.{Backend, Services}
  alias Synapsis.Agent.Tools.CatalogBinding
  alias Synapsis.BuiltInTools

  @names ["web::fetch"]
  def names, do: @names

  def revision do
    Services.definitions(%{web_fetch_adapter: Synapsis.Web.Fetch})
    |> Enum.find(&(&1.tool_name == "web::fetch"))
    |> Map.fetch!(:tool_revision)
  end

  def permission_level("web::fetch"), do: :read

  def bundles(_context, identity, authority, selection, binding) do
    cond do
      "web::fetch" not in selection ->
        {:ok, []}

      "web::fetch" not in authority.grants ->
        {:error, Error.new(:forbidden, "Fetch exceeds the parent authority ceiling")}

      true ->
        scope = %{identity: identity, config: BuiltInTools.get()["web_fetch"]}

        native_context = %{
          web_allowed_hosts: :all,
          web_transport: Synapsis.Web.Transport,
          web_fetch_adapter: Synapsis.Web.Fetch,
          web_fetch_options: [
            node_executable:
              Application.get_env(:synapsis_agent, :filesystem_node) ||
                System.find_executable("node"),
            fetch_config: scope.config,
            cache_scope: scope
          ],
          web_timeout: Synapsis.Web.Fetch.timeout_ms(scope.config),
          web_scope: scope,
          session_binding: binding
        }

        ceiling = %{
          authority
          | grants: @names,
            tool_revisions: Map.take(authority.tool_revisions, @names)
        }

        with {:ok, bundle} <-
               Codex.profile(:service_compat, native_context, ceiling, tools: @names),
             do: {:ok, [bundle]}
    end
  end

  def classify(
        %{
          tool_name: "web::fetch",
          backend: Backend,
          backend_context: %{family: :service, context: %{web_scope: scope}}
        } = descriptor,
        identity,
        invocation
      ) do
    with true <- scope.identity === identity,
         :ok <- CatalogBinding.descriptor(descriptor, identity, invocation),
         true <- scope.config === BuiltInTools.get()["web_fetch"],
         {:ok, %{"url" => url}} <-
           InputSchema.validate(descriptor.schema, invocation[:arguments]),
         {:ok, uri} <- Synapsis.Web.Fetch.http_uri(url) do
      {:ok, %{action: "web.fetch", resource: "web:" <> URI.to_string(uri)}}
    else
      false -> {:error, :web_configuration_changed}
      error -> error
    end
  end

  def classify(_, _, _), do: {:error, :unsupported_classification}
end
