defmodule Regc.Oci.Registry.FetchTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.{Error, Options, Reference}
  alias Regc.Oci.Registry.{Fetch, RequestBuilder}
  alias Regc.Oci.Transport.{Adapter, Failure, Request, Response}
  alias Regc.TestTransport

  @reference %Reference{
    scheme: "https",
    registry: "registry.example.com",
    repository: "team/app",
    tag: "latest",
    original: "registry.example.com/team/app:latest"
  }

  @docker_reference %Reference{
    scheme: "https",
    registry: "docker.io",
    repository: "library/redis",
    tag: "latest",
    original: "redis:latest"
  }

  @ghcr_reference %Reference{
    scheme: "https",
    registry: "ghcr.io",
    repository: "esphome/esphome",
    tag: "latest",
    original: "ghcr.io/esphome/esphome:latest"
  }

  test "normalizes successful custom transport responses" do
    transport =
      TestTransport.returning(
        {:ok, %{status: 200, headers: [{"Content-Length", "2"}], body: "ok"}}
      )

    assert {:ok,
            %Response{
              status: 200,
              headers: %{"content-length" => "2"},
              body: "ok"
            }} = fetch(transport, :manifest)
  end

  test "preserves valid headers on non-success responses" do
    request = %Request{method: :get, url: "https://registry.example.com/v2/"}

    {:ok, options} =
      Options.parse(
        transport: fn _request ->
          {:ok,
           %{
             status: 401,
             headers: [
               {"WWW-Authenticate", "Bearer realm=\"https://registry.example.com/token\""}
             ]
           }}
        end
      )

    assert {:ok,
            %Response{
              status: 401,
              headers: %{
                "www-authenticate" => "Bearer realm=\"https://registry.example.com/token\""
              }
            }} = Adapter.request(request, options)
  end

  test "preserves subject-specific registry errors before response normalization" do
    malformed_not_found =
      TestTransport.returning({:ok, %Response{status: 404, headers: nil, body: ""}})

    assert {:error,
            %Error{
              stage: :manifest_fetch,
              code: :manifest_not_found,
              message: "image manifest was not found",
              status: 404
            }} = fetch(malformed_not_found, :manifest)

    digest = "sha256:" <> String.duplicate("a", 64)

    assert {:error,
            %Error{
              stage: :config_fetch,
              code: :blob_not_found,
              message: "image config blob was not found",
              digest: ^digest,
              status: 404
            }} = fetch(malformed_not_found, {:config, digest})
  end

  test "maps response limits using the subject's verification stage" do
    transport =
      TestTransport.returning({:ok, %Response{status: 200, headers: %{}, body: "too large"}})

    digest = "sha256:" <> String.duplicate("b", 64)

    assert {:error,
            %Error{
              stage: :config_verify,
              code: :config_too_large,
              digest: ^digest
            }} = fetch(transport, {:config, digest}, 2)
  end

  test "classifies authentication, authorization, and retryable registry statuses" do
    digest = "sha256:" <> String.duplicate("c", 64)

    cases = [
      {401, :manifest, :unauthorized, false},
      {403, :manifest, :denied, false},
      {403, {:config, digest}, :denied, false},
      {429, :manifest, :registry_error, true},
      {500, {:config, digest}, :registry_error, true},
      {400, :manifest, :registry_error, false}
    ]

    for {status, subject, code, retryable?} <- cases do
      transport =
        TestTransport.returning({:ok, %Response{status: status, headers: %{}, body: ""}})

      assert {:error,
              %Error{
                code: ^code,
                status: ^status,
                retryable?: ^retryable?
              }} = fetch(transport, subject)
    end
  end

  test "maps Docker Hub references to its registry API endpoint" do
    request = RequestBuilder.manifest(@docker_reference, 1024)

    assert request.url ==
             "https://registry-1.docker.io/v2/library/redis/manifests/latest"
  end

  test "obtains and uses an anonymous Docker Hub pull token" do
    test_process = self()

    transport = fn request ->
      send(test_process, {:docker_hub_request, request})

      cond do
        String.starts_with?(request.url, "https://auth.docker.io/token?") ->
          {:ok,
           %Response{
             status: 200,
             headers: %{},
             body: ~s({"token":"pull-token"})
           }}

        List.keyfind(request.headers, "authorization", 0) ==
            {"authorization", "Bearer pull-token"} ->
          {:ok, %Response{status: 200, headers: %{}, body: "manifest"}}

        true ->
          {:ok,
           %Response{
             status: 401,
             headers: %{
               "www-authenticate" =>
                 ~s(Bearer realm="https://auth.docker.io/token",service="registry.docker.io",scope="repository:library/redis:pull")
             },
             body: ""
           }}
      end
    end

    request = RequestBuilder.manifest(@docker_reference, 1024)
    {:ok, options} = Options.parse(transport: transport)

    assert {:ok, %Response{status: 200, body: "manifest"}} =
             Fetch.request(request, options, @docker_reference, :manifest)

    assert_received {:docker_hub_request, %Request{url: registry_url, headers: first_headers}}
    assert registry_url == "https://registry-1.docker.io/v2/library/redis/manifests/latest"
    refute List.keymember?(first_headers, "authorization", 0)

    assert_received {:docker_hub_request, %Request{url: token_url}}
    assert token_url =~ "https://auth.docker.io/token?"
    assert token_url =~ "service=registry.docker.io"
    assert token_url =~ "scope=repository%3Alibrary%2Fredis%3Apull"

    assert_received {:docker_hub_request,
                     %Request{url: ^registry_url, headers: authorized_headers}}

    assert {"authorization", "Bearer pull-token"} in authorized_headers
  end

  test "uses a safe same-origin OCI bearer challenge for GHCR-style registries" do
    test_process = self()

    transport = fn request ->
      send(test_process, {:ghcr_request, request})

      cond do
        String.starts_with?(request.url, "https://ghcr.io/token?") ->
          {:ok,
           %Response{
             status: 200,
             headers: %{},
             body: ~s({"token":"ghcr-token"})
           }}

        List.keyfind(request.headers, "authorization", 0) ==
            {"authorization", "Bearer ghcr-token"} ->
          {:ok, %Response{status: 200, headers: %{}, body: "manifest"}}

        true ->
          {:ok,
           %Response{
             status: 401,
             headers: %{
               "www-authenticate" =>
                 ~s(Bearer realm="https://ghcr.io/token",service="ghcr.io",scope="repository:esphome/esphome:pull")
             },
             body: ""
           }}
      end
    end

    request = RequestBuilder.manifest(@ghcr_reference, 1024)
    {:ok, options} = Options.parse(transport: transport)

    assert {:ok, %Response{status: 200, body: "manifest"}} =
             Fetch.request(request, options, @ghcr_reference, :manifest)

    assert_received {:ghcr_request, %Request{url: registry_url, headers: first_headers}}
    assert registry_url == "https://ghcr.io/v2/esphome/esphome/manifests/latest"
    refute List.keymember?(first_headers, "authorization", 0)

    assert_received {:ghcr_request, %Request{url: token_url}}
    assert token_url =~ "https://ghcr.io/token?"
    assert token_url =~ "service=ghcr.io"
    assert token_url =~ "scope=repository%3Aesphome%2Fesphome%3Apull"

    assert_received {:ghcr_request, %Request{url: ^registry_url, headers: authorized_headers}}
    assert {"authorization", "Bearer ghcr-token"} in authorized_headers
  end

  test "uses a standards-compliant challenge with an external token service" do
    test_process = self()

    transport = fn request ->
      send(test_process, {:external_auth_request, request})

      cond do
        String.starts_with?(request.url, "https://auth.example.com/token?") ->
          {:ok,
           %Response{
             status: 200,
             headers: %{},
             body: ~s({"access_token":"external-token"})
           }}

        List.keyfind(request.headers, "authorization", 0) ==
            {"authorization", "Bearer external-token"} ->
          {:ok, %Response{status: 200, headers: %{}, body: "manifest"}}

        true ->
          {:ok,
           %Response{
             status: 401,
             headers: %{
               "www-authenticate" =>
                 ~s(Basic realm="legacy", Bearer realm = "https://auth.example.com/token", service=registry.example.com)
             },
             body: ""
           }}
      end
    end

    assert {:ok, %Response{status: 200, body: "manifest"}} =
             fetch(transport, :manifest)

    assert_received {:external_auth_request,
                     %Request{
                       url: "https://registry.example.com/v2/team/app/manifests/latest"
                     }}

    assert_received {:external_auth_request,
                     %Request{
                       url: token_url,
                       resolved_addresses: nil
                     }}

    assert token_url =~ "https://auth.example.com/token?"
    assert token_url =~ "service=registry.example.com"
    assert token_url =~ "scope=repository%3Ateam%2Fapp%3Apull"

    assert_received {:external_auth_request, %Request{headers: authorized_headers}}

    assert {"authorization", "Bearer external-token"} in authorized_headers
  end

  test "combines repeated authentication challenges from custom transports" do
    transport = fn request ->
      cond do
        String.contains?(request.url, "/token?") ->
          {:ok,
           %Response{
             status: 200,
             headers: %{},
             body: ~s({"token":"combined-token"})
           }}

        List.keyfind(request.headers, "authorization", 0) ==
            {"authorization", "Bearer combined-token"} ->
          {:ok, %Response{status: 200, headers: %{}, body: "manifest"}}

        true ->
          {:ok,
           %{
             status: 401,
             headers: [
               {"WWW-Authenticate", ~s(Basic realm="legacy")},
               {"WWW-Authenticate", ~s(Bearer realm="https://registry.example.com/token")}
             ]
           }}
      end
    end

    assert {:ok, %Response{status: 200, body: "manifest"}} =
             fetch(transport, :manifest)
  end

  test "rejects tokens that cannot be represented as Bearer credentials" do
    transport = fn request ->
      cond do
        String.contains?(request.url, "/token?") ->
          {:ok,
           %Response{
             status: 200,
             headers: %{},
             body: JSON.encode!(%{"token" => "safe\r\nx-evil: yes"})
           }}

        List.keymember?(request.headers, "authorization", 0) ->
          flunk("an invalid token must not be added to a request")

        true ->
          {:ok,
           %Response{
             status: 401,
             headers: %{
               "www-authenticate" => ~s(Bearer realm="https://registry.example.com/token")
             },
             body: ""
           }}
      end
    end

    assert {:error,
            %Error{
              stage: :manifest_fetch,
              code: :unauthorized,
              message: "registry returned an invalid token"
            }} = fetch(transport, :manifest)
  end

  test "rejects oversized token responses from custom transports" do
    token_response =
      JSON.encode!(%{
        "token" => String.duplicate("a", 70_000)
      })

    transport = fn request ->
      cond do
        String.contains?(request.url, "/token?") ->
          {:ok,
           %Response{
             status: 200,
             headers: %{},
             body: token_response
           }}

        List.keymember?(request.headers, "authorization", 0) ->
          flunk("an oversized token must not be used")

        true ->
          {:ok,
           %Response{
             status: 401,
             headers: %{
               "www-authenticate" => ~s(Bearer realm="https://registry.example.com/token")
             },
             body: ""
           }}
      end
    end

    assert {:error,
            %Error{
              stage: :manifest_fetch,
              code: :unauthorized,
              message: "registry token response exceeds the configured byte limit",
              details: %{actual: actual, limit: 65_536}
            }} = fetch(transport, :manifest)

    assert actual == byte_size(token_response)
  end

  test "isolates custom transport control flow" do
    transport = fn _request -> throw(:failed) end

    assert {:error,
            %Error{
              stage: :manifest_fetch,
              code: :transport_error,
              cause: {:throw, :failed},
              retryable?: false
            }} = fetch(transport, :manifest)
  end

  test "does not confuse custom transport errors with adapter failures" do
    for cause <- [
          {:adapter, :invalid_response, :custom},
          {:callback_exception, :custom},
          {:invalid_result, :custom}
        ] do
      transport = TestTransport.returning({:error, cause})

      assert {:error,
              %Error{
                stage: :manifest_fetch,
                code: :transport_error,
                cause: ^cause
              }} = fetch(transport, :manifest)
    end
  end

  test "passes validated options to transport modules" do
    request = %Request{
      method: :get,
      url: "https://registry.example.com/v2/team/app/manifests/latest"
    }

    assert {:ok, options} =
             Options.parse(
               transport: Regc.ModuleTestTransport,
               transport_options: [test_process: self()],
               timeout: 321
             )

    assert {:ok, %Response{status: 200, body: "ok"}} = Adapter.request(request, options)
    assert_received {:module_transport, ^request, 321}
  end

  test "uses the transport field from a directly constructed options struct" do
    request = %Request{
      method: :get,
      url: "https://registry.example.com/v2/team/app/manifests/latest"
    }

    options = %Options{
      transport: fn ^request ->
        {:ok, %Response{status: 200, headers: %{}, body: "from callback"}}
      end
    }

    assert {:ok, %Response{status: 200, body: "from callback"}} =
             Adapter.request(request, options)
  end

  test "rejects transport modules that do not implement the transport callback" do
    request = %Request{
      method: :get,
      url: "https://registry.example.com/v2/team/app/manifests/latest"
    }

    assert {:ok, options} = Options.parse(transport: String)

    assert {:error,
            %Failure{
              kind: :invalid_option,
              cause: {:invalid_option, :transport},
              retryable?: false
            }} = Adapter.request(request, options)
  end

  defp fetch(transport, subject, max_body_bytes \\ 16) do
    request = %Request{
      method: :get,
      url: "https://registry.example.com/v2/team/app/manifests/latest",
      max_body_bytes: max_body_bytes
    }

    {:ok, options} = Options.parse(transport: transport)
    Fetch.request(request, options, @reference, subject)
  end
end
