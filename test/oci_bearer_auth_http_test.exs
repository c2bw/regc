defmodule Regc.Oci.Registry.BearerAuthHttpTest do
  use ExUnit.Case, async: false

  alias Regc.Oci.{Error, Options, Reference}
  alias Regc.Oci.Registry.{Fetch, RequestBuilder}
  alias Regc.Oci.Transport.Response

  import Regc.HttpTestServer

  test "authenticates against a separately resolved and pinned token origin" do
    token_body = ~s({"token":"local-token"})

    {auth_port, auth_server} =
      start_sequence_server(
        [
          [
            "HTTP/1.1 200 OK\r\n",
            "Content-Length: #{byte_size(token_body)}\r\n",
            "Connection: close\r\n\r\n",
            token_body
          ]
        ],
        self(),
        :auth
      )

    challenge =
      ~s(Bearer realm="http://127.0.0.1:#{auth_port}/token",service="local-registry")

    {registry_port, registry_server} =
      start_sequence_server(
        [
          [
            "HTTP/1.1 401 Unauthorized\r\n",
            "WWW-Authenticate: ",
            challenge,
            "\r\n",
            "Content-Length: 0\r\n",
            "Connection: close\r\n\r\n"
          ],
          [
            "HTTP/1.1 200 OK\r\n",
            "Content-Length: 8\r\n",
            "Connection: close\r\n\r\n",
            "manifest"
          ]
        ],
        self(),
        :registry
      )

    reference = %Reference{
      scheme: "http",
      registry: "127.0.0.1:#{registry_port}",
      repository: "team/app",
      tag: "latest",
      original: "http://127.0.0.1:#{registry_port}/team/app:latest"
    }

    request = RequestBuilder.manifest(reference, 1_024)

    {:ok, options} =
      Options.parse(
        timeout: 2_000,
        connect_timeout: 2_000
      )

    assert {:ok, %Response{status: 200, body: "manifest"}} =
             Fetch.request(request, options, reference, :manifest)

    assert_receive {:sequence_request, :registry, 0, first_request}
    refute first_request =~ "authorization:"

    assert_receive {:sequence_request, :auth, 0, token_request}
    assert token_request =~ "GET /token?"
    assert token_request =~ "service=local-registry"

    assert_receive {:sequence_request, :registry, 1, authorized_request}
    assert authorized_request =~ "authorization: Bearer local-token"

    Task.await(auth_server)
    Task.await(registry_server)
  end

  test "preserves retryable DNS failures from an external token origin" do
    challenge = ~s(Bearer realm="https://auth.test/token",service="local-registry")

    {registry_port, registry_server} =
      start_sequence_server(
        [
          [
            "HTTP/1.1 401 Unauthorized\r\n",
            "WWW-Authenticate: ",
            challenge,
            "\r\n",
            "Content-Length: 0\r\n",
            "Connection: close\r\n\r\n"
          ]
        ],
        self(),
        :registry_dns_failure
      )

    resolver = fn _host, _family -> {:error, :timeout} end

    {:ok, options} =
      Options.parse(
        resolver: resolver,
        timeout: 2_000,
        connect_timeout: 2_000
      )

    assert {:error,
            %Error{
              stage: :manifest_fetch,
              code: :transport_error,
              message: "registry authentication request failed",
              cause: {:dns_error, %{host: "auth.test"}},
              retryable?: true
            }} =
             registry_port
             |> registry_request()
             |> then(fn {request, reference} ->
               Fetch.request(request, options, reference, :manifest)
             end)

    Task.await(registry_server)
  end

  test "classifies built-in token response limits as authentication errors" do
    {auth_port, auth_server} =
      start_sequence_server(
        [
          [
            "HTTP/1.1 200 OK\r\n",
            "Content-Length: 70000\r\n",
            "Connection: close\r\n\r\n"
          ]
        ],
        self(),
        :oversized_auth
      )

    challenge =
      ~s(Bearer realm="http://127.0.0.1:#{auth_port}/token",service="local-registry")

    {registry_port, registry_server} =
      start_sequence_server(
        [
          [
            "HTTP/1.1 401 Unauthorized\r\n",
            "WWW-Authenticate: ",
            challenge,
            "\r\n",
            "Content-Length: 0\r\n",
            "Connection: close\r\n\r\n"
          ]
        ],
        self(),
        :registry_oversized_auth
      )

    {:ok, options} =
      Options.parse(
        timeout: 2_000,
        connect_timeout: 2_000
      )

    assert {:error,
            %Error{
              stage: :manifest_fetch,
              code: :unauthorized,
              message: "registry token response exceeds the configured byte limit",
              details: %{declared: 70_000, limit: 65_536}
            }} =
             registry_port
             |> registry_request()
             |> then(fn {request, reference} ->
               Fetch.request(request, options, reference, :manifest)
             end)

    Task.await(auth_server)
    Task.await(registry_server)
  end

  defp registry_request(port) do
    reference = %Reference{
      scheme: "http",
      registry: "127.0.0.1:#{port}",
      repository: "team/app",
      tag: "latest",
      original: "http://127.0.0.1:#{port}/team/app:latest"
    }

    {RequestBuilder.manifest(reference, 1_024), reference}
  end
end
