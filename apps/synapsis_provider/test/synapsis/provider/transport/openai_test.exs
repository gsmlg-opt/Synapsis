defmodule Synapsis.Provider.Transport.OpenAITest do
  use ExUnit.Case

  alias Synapsis.Provider.Transport.OpenAI

  setup do
    bypass = Gaoxy.Test.open()
    %{bypass: bypass, port: URI.parse(Gaoxy.Test.url(bypass)).port}
  end

  describe "fetch_models/1" do
    test "returns parsed models on success", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(bypass, "GET", "/v1/models", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Formata.JSON.encode!(%{
            "data" => [
              %{"id" => "gpt-4o", "context_length" => 128_000},
              %{"id" => "gpt-4o-mini", "context_length" => 128_000},
              %{"id" => "unknown-model"},
              %{"id" => "gpt-4.1"}
            ]
          })
        )
      end)

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}"}
      assert {:ok, models} = OpenAI.fetch_models(config)
      assert length(models) == 4

      gpt4o = Enum.find(models, &(&1.id == "gpt-4o"))
      assert gpt4o.name == "gpt-4o"
      assert gpt4o.context_window == 128_000

      unknown = Enum.find(models, &(&1.id == "unknown-model"))
      assert unknown.context_window == 256_000
      refute Map.has_key?(unknown, :input)
      known = Enum.find(models, &(&1.id == "gpt-4.1"))
      assert known.context_window == 1_047_576
    end

    test "sends Authorization header with api_key", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(bypass, "GET", "/v1/models", fn conn ->
        headers = Map.new(conn.req_headers)
        assert headers["authorization"] == "Bearer my-secret-key"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Formata.JSON.encode!(%{"data" => []}))
      end)

      config = %{api_key: "my-secret-key", base_url: "http://localhost:#{port}"}
      assert {:ok, []} = OpenAI.fetch_models(config)
    end

    test "returns error on non-200 status", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(bypass, "GET", "/v1/models", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(401, Formata.JSON.encode!(%{"error" => "unauthorized"}))
      end)

      config = %{api_key: "bad-key", base_url: "http://localhost:#{port}"}
      assert {:error, "HTTP 401"} = OpenAI.fetch_models(config)
    end

    test "returns error on connection failure" do
      config = %{api_key: "test-key", base_url: "http://localhost:1"}
      assert {:error, _reason} = OpenAI.fetch_models(config)
    end

    test "works without api_key for local models", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(bypass, "GET", "/v1/models", fn conn ->
        headers = Map.new(conn.req_headers)
        refute Map.has_key?(headers, "authorization")

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Formata.JSON.encode!(%{"data" => [%{"id" => "llama3"}]})
        )
      end)

      config = %{base_url: "http://localhost:#{port}"}
      assert {:ok, [model]} = OpenAI.fetch_models(config)
      assert model.id == "llama3"
    end

    test "uses /models when base_url already includes /v1", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(bypass, "GET", "/v1/models", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Formata.JSON.encode!(%{"data" => [%{"id" => "model-a"}]}))
      end)

      config = %{api_key: "test-key", base_url: "http://localhost:#{port}/v1"}
      assert {:ok, [%{id: "model-a"}]} = OpenAI.fetch_models(config)
    end

    test "uses base plus /models for compatible discovery", %{bypass: bypass, port: port} do
      Gaoxy.Test.expect_once(bypass, "GET", "/llm/v1/models", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Formata.JSON.encode!(%{"data" => [%{"id" => "proxy-model"}]}))
      end)

      config = %{
        "api_key" => "test-key",
        "base_url" => "http://localhost:#{port}/llm/v1",
        "discover_models" => true
      }

      assert {:ok, [%{id: "proxy-model"}]} = OpenAI.fetch_models(config)
    end

    test "uses the Synapsis catalog for explicit Backplane connections" do
      for marker <- [
            %{preset: "backplane"},
            %{"managed_by" => "backplane"},
            %{backplane_source_id: "source-id"}
          ] do
        bypass = Gaoxy.Test.open()

        Gaoxy.Test.expect_once(bypass, "GET", "/proxy/v1/model-catalog/synapsis", fn conn ->
          assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer catalog-token"]

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Formata.JSON.encode!(%{
              "models" => [
                %{
                  "slug" => "provider/model",
                  "display_name" => "Model",
                  "context_window" => 128_000,
                  "input_modalities" => ["text", "image"],
                  "supported_reasoning_levels" => [%{"effort" => "high", "description" => "High"}],
                  "default_reasoning_level" => "high",
                  "priority" => 100,
                  "base_instructions" => "Codex-only instructions"
                }
              ]
            })
          )
        end)

        config =
          Map.merge(marker, %{
            base_url: Gaoxy.Test.url(bypass, "/proxy/v1/"),
            api_key: "catalog-token"
          })

        assert {:ok,
                [
                  %{
                    id: "provider/model",
                    name: "Model",
                    context_window: 128_000,
                    input: ["text", "image"]
                  }
                ]} = OpenAI.fetch_models(config)
      end
    end

    test "Backplane compatible providers add v1 before the dedicated catalog", %{bypass: bypass} do
      Gaoxy.Test.expect_once(bypass, "GET", "/proxy/v1/model-catalog/synapsis", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Formata.JSON.encode!(%{"models" => [%{"slug" => "provider/raw"}]})
        )
      end)

      assert {:ok, [%{id: "provider/raw", name: "provider/raw"}]} =
               OpenAI.fetch_models(%{
                 preset: "backplane",
                 type: "openai_compat",
                 base_url: Gaoxy.Test.url(bypass, "/proxy")
               })
    end

    test "Backplane named endpoints retain their restricted model list", %{bypass: bypass} do
      Gaoxy.Test.expect_once(bypass, "GET", "/proxy/endpoints/coding/v1/models", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Formata.JSON.encode!(%{"data" => []}))
      end)

      assert {:ok, []} =
               OpenAI.fetch_models(%{
                 preset: "backplane",
                 base_url: Gaoxy.Test.url(bypass, "/proxy/endpoints/coding/v1")
               })
    end

    test "an empty or unavailable Backplane catalog never fetches the generic list", %{
      bypass: bypass
    } do
      config = %{preset: "backplane", base_url: Gaoxy.Test.url(bypass)}

      Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Formata.JSON.encode!(%{"models" => []}))
      end)

      assert {:ok, []} = OpenAI.fetch_models(config)

      bypass = Gaoxy.Test.open()
      config = %{preset: "backplane", base_url: Gaoxy.Test.url(bypass)}

      Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
        Plug.Conn.send_resp(conn, 404, "")
      end)

      assert {:error, "HTTP 404"} = OpenAI.fetch_models(config)
    end

    test "malformed catalog rows and envelopes return a discovery error" do
      for body <- [
            %{},
            %{"data" => []},
            %{"models" => nil},
            %{"models" => [%{"slug" => "valid"}, %{}]},
            %{"models" => [nil]},
            %{"models" => [%{"slug" => " "}]},
            %{"models" => [%{"slug" => "a"}, %{"slug" => "a"}]},
            %{"models" => [%{"slug" => "a", "context_window" => -1}]},
            %{"models" => [%{"slug" => "a", "input_modalities" => "image"}]}
          ] do
        bypass = Gaoxy.Test.open()

        Gaoxy.Test.expect_once(bypass, "GET", "/v1/model-catalog/synapsis", fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Formata.JSON.encode!(body))
        end)

        assert {:error, :invalid_models_response} =
                 OpenAI.fetch_models(%{
                   preset: "backplane",
                   base_url: Gaoxy.Test.url(bypass)
                 })
      end
    end
  end

  describe "default_base_url/0" do
    test "returns OpenAI URL" do
      assert OpenAI.default_base_url() == "https://api.openai.com"
    end
  end
end
