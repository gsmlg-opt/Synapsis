defmodule Synapsis.Provider.TitleClientTest do
  use Synapsis.DataCase, async: false
  alias Synapsis.{Credentials, Providers}
  alias Synapsis.Provider.TitleClient

  setup do
    for type <- [:provider, :credential, :model], do: clear_config_store(type)
    Synapsis.Config.Store.delete(:title_service, "session-titles")
    on_exit(fn -> Synapsis.Config.Store.delete(:title_service, "session-titles") end)
    :ok
  end

  test "named root and current rotated LLM credential are used once" do
    server = Gaoxy.Test.open()
    {:ok, credential} = Credentials.create(%{name: "Titles", key: "first"})

    {:ok, provider} =
      Providers.create(%{
        name: "titles-test",
        type: "openai",
        preset: "backplane",
        base_url: Gaoxy.Test.url(server, "/endpoints/agent/v1"),
        credential_id: credential.id
      })

    :ok =
      TitleClient.configure(%{"enabled" => true, "provider_id" => provider.id, "endpoint" => ""})

    {:ok, _} = Credentials.update(credential.id, %{key: "rotated"})
    generation_id = Ecto.UUID.generate()

    Gaoxy.Test.expect_once(server, "POST", "/endpoints/agent/api/llm/titles", fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer rotated"]
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert %{"input" => "用户任务", "generation_id" => ^generation_id} = Formata.JSON.decode!(body)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Formata.JSON.encode!(%{
          title: "用户任务",
          generation_id: generation_id,
          request_id: "req-1",
          policy_version: "v1",
          future: true
        })
      )
    end)

    assert {:ok, "用户任务"} = TitleClient.generate("用户任务", generation_id)
  end

  test "unrelated chat provider does not receive a title request" do
    {:ok, _} =
      Providers.create(%{name: "titles-test", type: "openai", base_url: "http://127.0.0.1:1/v1"})

    assert {:error, :title_service_unavailable} =
             TitleClient.generate("Task", Ecto.UUID.generate())
  end

  test "HTTP error does not retry or change authentication classification" do
    server = Gaoxy.Test.open()

    {:ok, provider} =
      Providers.create(%{
        name: "titles-test",
        type: "openai",
        preset: "backplane",
        base_url: Gaoxy.Test.url(server, "/v1")
      })

    :ok = TitleClient.configure(%{"enabled" => true, "provider_id" => provider.id})
    Gaoxy.Test.expect_once(server, "POST", "/api/llm/titles", &Plug.Conn.resp(&1, 429, "busy"))
    assert {:error, {:http_status, 429}} = TitleClient.generate("Task", Ecto.UUID.generate())
  end

  test "disabled or absent configuration sends no request and unrelated selection is rejected" do
    assert {:error, :title_service_unavailable} =
             TitleClient.generate("Task", Ecto.UUID.generate())

    {:ok, provider} = Providers.create(%{name: "unrelated", type: "openai"})

    assert {:error, :invalid_title_service} =
             TitleClient.configure(%{"enabled" => true, "provider_id" => provider.id})

    assert :ok = TitleClient.configure(%{"enabled" => false})

    assert {:error, :title_service_unavailable} =
             TitleClient.generate("Task", Ecto.UUID.generate())
  end

  test "validates response identity and bounded fields while ignoring extensions" do
    id = Ecto.UUID.generate()

    body = %{
      "title" => "Title",
      "generation_id" => id,
      "request_id" => "req",
      "policy_version" => "v1"
    }

    assert {:ok, "Title"} = TitleClient.validate_response(body, id)

    assert {:error, :invalid_title_response} =
             TitleClient.validate_response(body, Ecto.UUID.generate())

    assert {:error, :invalid_title_response} =
             TitleClient.validate_response(Map.put(body, "title", "one\ntwo"), id)

    assert {:error, :invalid_title_response} =
             TitleClient.validate_response(
               Map.put(body, "request_id", String.duplicate("a", 129)),
               id
             )
  end

  test "optional slug preserves a reverse proxy prefix" do
    server = Gaoxy.Test.open()

    {:ok, provider} =
      Providers.create(%{
        name: "titles-test",
        type: "openai",
        preset: "backplane",
        base_url: Gaoxy.Test.url(server, "/backplane/v1")
      })

    :ok =
      TitleClient.configure(%{
        "enabled" => true,
        "provider_id" => provider.id,
        "endpoint" => "agent"
      })

    id = Ecto.UUID.generate()

    Gaoxy.Test.expect_once(server, "POST", "/backplane/endpoints/agent/api/llm/titles", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Formata.JSON.encode!(%{
          title: "Named title",
          generation_id: id,
          request_id: "req",
          policy_version: "v1"
        })
      )
    end)

    assert {:ok, "Named title"} = TitleClient.generate("Task", id)

    assert {:error, :invalid_title_service} =
             TitleClient.configure(%{
               "enabled" => true,
               "provider_id" => provider.id,
               "endpoint" => "bad_slug"
             })

    assert {:error, :invalid_title_service} =
             TitleClient.configure(%{
               "enabled" => true,
               "provider_id" => provider.id,
               "endpoint" => String.duplicate("a", 64)
             })
  end

  test "response body is bounded to eight KiB with one request" do
    server = Gaoxy.Test.open()

    {:ok, provider} =
      Providers.create(%{
        name: "titles-test",
        type: "openai",
        preset: "backplane",
        base_url: Gaoxy.Test.url(server, "/v1")
      })

    :ok = TitleClient.configure(%{"enabled" => true, "provider_id" => provider.id})

    Gaoxy.Test.expect_once(
      server,
      "POST",
      "/api/llm/titles",
      &Plug.Conn.resp(&1, 200, String.duplicate("x", 8_193))
    )

    assert {:error, :response_too_large} = TitleClient.generate("Task", Ecto.UUID.generate())
  end

  for status <- [401, 403, 404] do
    test "HTTP #{status} fails once without implicit authentication or route fallback" do
      server = Gaoxy.Test.open()

      {:ok, provider} =
        Providers.create(%{
          name: "titles-test",
          type: "openai",
          preset: "backplane",
          base_url: Gaoxy.Test.url(server, "/v1")
        })

      :ok = TitleClient.configure(%{"enabled" => true, "provider_id" => provider.id})

      Gaoxy.Test.expect_once(
        server,
        "POST",
        "/api/llm/titles",
        &Plug.Conn.resp(&1, unquote(status), "{}")
      )

      assert {:error, {:http_status, unquote(status)}} =
               TitleClient.generate("Task", Ecto.UUID.generate())
    end
  end
end
