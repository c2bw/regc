defmodule Regc.HostConfigTest do
  use ExUnit.Case, async: true

  alias Regc.{Client, Credential, Host, Manifest, Registry}
  alias Regc.Oci.Reference
  alias Regc.Oci.Transport.{Request, Response}
  alias Regc.TestFixtures

  @media_type "application/vnd.oci.image.manifest.v1+json"

  test "routes a logical registry through a TLS-disabled alias and path prefix" do
    body = TestFixtures.image_manifest()
    test_process = self()

    transport = fn request ->
      send(test_process, {:request, request})

      {:ok,
       %Response{
         status: 200,
         body: body,
         headers: %{"content-type" => @media_type}
       }}
    end

    client =
      Client.new(
        hosts: %{
          "registry.alias" => %{
            hostname: "registry.internal:5000",
            tls: :disabled,
            path_prefix: "/distribution"
          }
        },
        transport: transport,
        max_retries: 0
      )

    assert {:ok, _manifest} =
             Manifest.get(client, "registry.alias/team/app:latest")

    assert_receive {:request,
                    %Request{
                      url:
                        "http://registry.internal:5000/v2/distribution/team/app/manifests/latest",
                      metadata: %{
                        logical_registry: "registry.alias",
                        regc_host: %Host{tls: :disabled}
                      }
                    }}
  end

  test "applies the same alias and prefix to Distribution ping" do
    test_process = self()

    transport = fn request ->
      send(test_process, {:request, request})
      {:ok, %Response{status: 200, body: "", headers: %{}}}
    end

    client =
      Client.new(
        hosts: %{
          "registry.alias" => %{
            hostname: "registry.internal:5000",
            tls: :disabled,
            path_prefix: "distribution"
          }
        },
        transport: transport,
        max_retries: 0
      )

    assert {:ok, ping} = Registry.ping(client, "registry.alias")
    assert ping.host == "registry.alias"

    assert_receive {:request,
                    %Request{
                      url: "http://registry.internal:5000/v2/distribution/",
                      metadata: %{regc_host: %Host{tls: :disabled}}
                    }}
  end

  test "uses a separate credential lookup host" do
    body = TestFixtures.image_manifest()

    client =
      Client.new(
        hosts: %{
          "registry.alias" => %{
            hostname: "registry.internal",
            credential_host: "credentials.alias"
          }
        },
        credentials: %{
          "credentials.alias" => Credential.new(registry_token: "alias-token")
        },
        transport: fn request ->
          assert {"authorization", "Bearer alias-token"} in request.headers

          {:ok,
           %Response{
             status: 200,
             body: body,
             headers: %{"content-type" => @media_type}
           }}
        end,
        max_retries: 0
      )

    assert {:ok, _manifest} =
             Manifest.get(client, "registry.alias/team/app:latest")
  end

  test "tries content mirrors by priority before the upstream" do
    body = TestFixtures.image_manifest()
    test_process = self()

    transport = fn request ->
      send(test_process, {:request_url, request.url})

      cond do
        String.contains?(request.url, "mirror-high.internal") ->
          {:ok,
           %Response{
             status: 404,
             body: "",
             headers: %{},
             close: fn -> send(test_process, {:closed, :high}) end
           }}

        String.contains?(request.url, "mirror-low.internal") ->
          {:ok,
           %Response{
             status: 503,
             body: "",
             headers: %{},
             close: fn -> send(test_process, {:closed, :low}) end
           }}

        true ->
          {:ok,
           %Response{
             status: 200,
             body: body,
             headers: %{"content-type" => @media_type}
           }}
      end
    end

    client =
      Client.new(
        hosts: %{
          "registry.alias" => %{
            hostname: "registry.internal",
            tls: :disabled,
            path_prefix: "upstream",
            mirrors: ["mirror-low", "mirror-high"]
          },
          "mirror-low" => %{
            hostname: "mirror-low.internal",
            tls: :disabled,
            path_prefix: "low",
            priority: 1
          },
          "mirror-high" => %{
            hostname: "mirror-high.internal",
            tls: :disabled,
            path_prefix: "high",
            priority: 10
          }
        },
        transport: transport,
        max_retries: 0
      )

    assert {:ok, _manifest} =
             Manifest.get(client, "registry.alias/team/app:latest")

    assert_receive {:request_url,
                    "http://mirror-high.internal/v2/high/team/app/manifests/latest?ns=registry.internal"}

    assert_receive {:closed, :high}

    assert_receive {:request_url,
                    "http://mirror-low.internal/v2/low/team/app/manifests/latest?ns=registry.internal"}

    assert_receive {:closed, :low}

    assert_receive {:request_url,
                    "http://registry.internal/v2/upstream/team/app/manifests/latest"}
  end

  test "uses mirror credentials without leaking upstream authorization" do
    body = TestFixtures.image_manifest()
    test_process = self()

    transport = fn request ->
      send(test_process, {:mirror_request, request})

      {:ok,
       %Response{
         status: 200,
         body: body,
         headers: %{"content-type" => @media_type}
       }}
    end

    client =
      Client.new(
        hosts: %{
          "registry.alias" => %{
            hostname: "registry.internal",
            mirrors: ["mirror.alias"]
          },
          "mirror.alias" => %{hostname: "mirror.internal"}
        },
        credentials: %{
          "registry.alias" => Credential.new(registry_token: "upstream-token"),
          "mirror.alias" => Credential.new(registry_token: "mirror-token")
        },
        transport: transport,
        max_retries: 0
      )

    assert {:ok, _manifest} =
             Manifest.get(client, "registry.alias/team/app:latest")

    assert_receive {:mirror_request,
                    %Request{
                      url:
                        "https://mirror.internal/v2/team/app/manifests/latest?ns=registry.internal",
                      headers: headers
                    }}

    assert {"authorization", "Bearer mirror-token"} in headers
    refute {"authorization", "Bearer upstream-token"} in headers
    refute_receive {:mirror_request, %Request{url: "https://registry.internal" <> _rest}}
  end

  test "does not apply a path prefix to the registry catalog" do
    test_process = self()

    client =
      Client.new(
        hosts: %{
          "registry.alias" => %{
            hostname: "registry.internal",
            tls: :disabled,
            path_prefix: "distribution"
          }
        },
        transport: fn request ->
          send(test_process, {:catalog_request, request})

          {:ok,
           %Response{
             status: 200,
             body: ~s({"repositories":[]}),
             headers: %{"content-type" => "application/json"}
           }}
        end,
        max_retries: 0
      )

    assert {:ok, []} = Regc.Repository.list(client, "registry.alias")

    assert_receive {:catalog_request, %Request{url: "http://registry.internal/v2/_catalog"}}
  end

  test "places a path prefix after v2 for repository listings" do
    test_process = self()

    client =
      Client.new(
        hosts: %{
          "registry.alias" => %{
            hostname: "registry.internal",
            tls: :disabled,
            path_prefix: "distribution"
          }
        },
        transport: fn request ->
          send(test_process, {:tag_request, request})

          {:ok,
           %Response{
             status: 200,
             body: ~s({"name":"team/app","tags":[]}),
             headers: %{"content-type" => "application/json"}
           }}
        end,
        max_retries: 0
      )

    assert {:ok, []} = Regc.Tag.list(client, "registry.alias/team/app")

    assert_receive {:tag_request,
                    %Request{
                      url: "http://registry.internal/v2/distribution/team/app/tags/list"
                    }}
  end

  test "host TLS modes produce strict or explicitly insecure socket options" do
    assert {:ok, insecure} =
             Host.new("registry.example",
               tls: :insecure,
               client_certfile: "client.pem",
               client_keyfile: "client-key.pem"
             )

    assert {:ok, options} = Host.tls_options(insecure, "registry.example")
    assert options[:verify] == :verify_none
    assert options[:certfile] == ~c"client.pem"
    assert options[:keyfile] == ~c"client-key.pem"

    assert {:ok, enabled} =
             Host.new("registry.example", tls: :enabled, ca_certfile: "missing.pem")

    assert {:error, {:tls_config, {:ca_certfile, _reason}}} =
             Host.tls_options(enabled, "registry.example")
  end

  test "configured disabled TLS permits an explicit plain HTTP reference" do
    client =
      Client.new(
        hosts: %{"registry.example" => %{tls: :disabled}},
        transport: fn _request -> {:error, :offline} end
      )

    assert {:ok, %Reference{scheme: "http"}} =
             Reference.parse(
               "http://registry.example/team/app:latest",
               Client.option_keyword(client)
             )
  end

  test "rejects malformed host configuration at client construction" do
    for config <- [
          %{tls: :unknown},
          %{path_prefix: "../admin"},
          %{request_concurrency: 0},
          %{request_rate: -1},
          %{client_certfile: "cert.pem"},
          %{mirrors: ["https://mirror.example/path"]}
        ] do
      assert {:error, %Regc.Error{stage: :client, code: :invalid_option}} =
               Client.build(hosts: %{"registry.example" => config})
    end
  end
end
