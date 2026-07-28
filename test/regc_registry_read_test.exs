defmodule Regc.RegistryReadTest do
  use ExUnit.Case, async: true

  alias Regc.{Client, Manifest, Registry}
  alias Regc.Oci.Digest
  alias Regc.Oci.Transport.{Request, Response}
  alias Regc.TestFixtures

  @reference "registry.example/team/app:latest"
  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @oci_index "application/vnd.oci.image.index.v1+json"

  test "pings the Distribution endpoint and exposes auth and rate metadata" do
    test_process = self()

    transport = fn request ->
      send(test_process, {:request, request})

      {:ok,
       %Response{
         status: 401,
         body: "",
         headers: %{
           "docker-distribution-api-version" => "registry/2.0",
           "www-authenticate" => ~s(Basic realm="registry", Bearer realm="https://auth/token"),
           "ratelimit-limit" => "100;w=21600",
           "ratelimit-remaining" => "42;w=21600",
           "warning" => ~s(299 registry "maintenance")
         }
       }}
    end

    client = client(transport)

    assert {:ok, ping} = Registry.ping(client, "registry.example")
    assert ping.status == 401
    assert ping.api_version == "registry/2.0"
    assert ping.auth == [:basic, :bearer]
    assert ping.metadata.warnings == [~s(299 registry "maintenance")]
    assert ping.metadata.rate_limit.limit == 100
    assert ping.metadata.rate_limit.remaining == 42
    assert ping.metadata.rate_limit.window_seconds == 21_600

    assert_receive {:request,
                    %Request{
                      method: :get,
                      url: "https://registry.example/v2/"
                    }}
  end

  test "gets and strictly verifies a manifest body" do
    body = TestFixtures.image_manifest()
    digest = Digest.compute(body)
    test_process = self()

    transport = fn request ->
      send(test_process, {:request, request})

      {:ok,
       %Response{
         status: 200,
         body: body,
         headers: %{
           "content-type" => @oci_manifest,
           "docker-content-digest" => digest,
           "warning" => ~s(299 registry "deprecated")
         }
       }}
    end

    assert {:ok, manifest} = Manifest.get(client(transport), @reference)
    assert manifest.raw == body
    assert manifest.descriptor.digest == digest
    assert manifest.metadata.warnings == [~s(299 registry "deprecated")]

    assert_receive {:request, %Request{method: :get, response_mode: {:buffer, _limit}}}
  end

  test "verifies manifest metadata across supported digest algorithms" do
    body = TestFixtures.image_manifest()
    requested_digest = Digest.compute(body, :sha512)
    header_digest = Digest.compute(body, :sha384)

    transport = fn _request ->
      {:ok,
       %Response{
         status: 200,
         body: body,
         headers: %{
           "content-type" => @oci_manifest,
           "docker-content-digest" => header_digest
         }
       }}
    end

    assert {:ok, manifest} =
             Manifest.get(
               client(transport),
               "registry.example/team/app@#{requested_digest}"
             )

    assert manifest.descriptor.digest == requested_digest
  end

  test "rejects malformed manifest digest metadata" do
    body = TestFixtures.image_manifest()

    transport = fn _request ->
      {:ok,
       %Response{
         status: 200,
         body: body,
         headers: %{
           "content-type" => @oci_manifest,
           "docker-content-digest" => "sha512:invalid"
         }
       }}
    end

    assert {:error,
            %Regc.Error{
              stage: :manifest_verify,
              code: :invalid_digest,
              details: %{source: :header}
            }} = Manifest.get(client(transport), @reference)
  end

  test "uses one HEAD when digest metadata is complete" do
    body = TestFixtures.image_manifest()
    digest = Digest.compute(body)
    test_process = self()

    transport = fn request ->
      send(test_process, {:request, request})

      {:ok,
       %Response{
         status: 200,
         body: "",
         headers: %{
           "content-type" => @oci_manifest,
           "content-length" => Integer.to_string(byte_size(body)),
           "docker-content-digest" => digest
         }
       }}
    end

    assert {:ok, metadata} =
             Manifest.head(client(transport), @reference, require_digest: true)

    assert metadata.digest == digest
    assert metadata.size == byte_size(body)
    assert metadata.media_type == @oci_manifest
    refute metadata.verified_body?
    assert_receive {:request, %Request{method: :head}}
    refute_receive {:request, _request}
  end

  test "falls back from HEAD to verified GET when a required digest is missing" do
    body = TestFixtures.image_manifest()
    digest = Digest.compute(body)
    attempts = :counters.new(1, [])
    test_process = self()

    transport = fn request ->
      :counters.add(attempts, 1, 1)
      send(test_process, {:request, request})

      case request.method do
        :head ->
          {:ok,
           %Response{
             status: 200,
             body: "",
             headers: %{"content-type" => @oci_manifest}
           }}

        :get ->
          {:ok,
           %Response{
             status: 200,
             body: body,
             headers: %{"content-type" => @oci_manifest}
           }}
      end
    end

    assert {:ok, metadata} =
             Manifest.head(client(transport), @reference, require_digest: true)

    assert metadata.digest == digest
    assert metadata.verified_body?
    assert_receive {:request, %Request{method: :head}}
    assert_receive {:request, %Request{method: :get}}
    assert :counters.get(attempts, 1) == 2
  end

  test "uses configured GET fallback without issuing HEAD" do
    body = TestFixtures.image_manifest()
    test_process = self()

    transport = fn request ->
      send(test_process, {:request, request})

      {:ok,
       %Response{
         status: 200,
         body: body,
         headers: %{"content-type" => @oci_manifest}
       }}
    end

    client =
      Client.new(
        transport: transport,
        max_retries: 0,
        hosts: %{"registry.example" => %{disable_head: true}}
      )

    assert {:ok, metadata} = Manifest.head(client, @reference)
    assert metadata.verified_body?
    assert_receive {:request, %Request{method: :get}}
    refute_receive {:request, %Request{method: :head}}
  end

  test "returns head_unsupported when configured fallback is disabled" do
    client =
      Client.new(
        transport: fn _request -> flunk("transport must not be called") end,
        hosts: %{"registry.example" => %{disable_head: true}}
      )

    assert {:error,
            %Regc.Error{
              code: :head_unsupported,
              method: :head
            }} = Manifest.head(client, @reference, fallback: false)
  end

  test "resolves platform metadata with HEAD root, GET index, HEAD child" do
    child = TestFixtures.image_manifest()
    child_digest = Digest.compute(child)

    index =
      TestFixtures.index_manifest([
        TestFixtures.descriptor(child_digest, byte_size(child), @oci_manifest,
          platform: %{"os" => "linux", "architecture" => "amd64"}
        )
      ])

    root_digest = Digest.compute(index)
    test_process = self()

    transport = fn request ->
      send(test_process, {:wire, request.method, request.url})

      cond do
        request.method == :head and String.ends_with?(request.url, "/latest") ->
          head_response(root_digest, byte_size(index), @oci_index)

        request.method == :get and String.ends_with?(request.url, "/latest") ->
          manifest_response(index, @oci_index)

        request.method == :head and
            String.ends_with?(request.url, URI.encode_www_form(child_digest)) ->
          head_response(child_digest, byte_size(child), @oci_manifest)

        true ->
          flunk("unexpected request: #{inspect(request)}")
      end
    end

    assert {:ok, metadata} =
             Manifest.head(client(transport), @reference,
               platform: "linux/amd64",
               require_digest: true
             )

    assert metadata.digest == child_digest
    assert metadata.media_type == @oci_manifest
    refute metadata.verified_body?

    assert_receive {:wire, :head, root_url}
    assert String.ends_with?(root_url, "/latest")
    assert_receive {:wire, :get, ^root_url}
    assert_receive {:wire, :head, child_url}
    assert child_url =~ URI.encode_www_form(child_digest)
    refute_receive {:wire, :get, ^child_url}
  end

  test "uses compatible_best ranking while keeping exact matching as the default" do
    v1_body = TestFixtures.image_manifest(TestFixtures.sha256("d"), 123)
    v2_body = TestFixtures.image_manifest(TestFixtures.sha256("e"), 123)
    v1_digest = Digest.compute(v1_body)
    v2_digest = Digest.compute(v2_body)

    index =
      TestFixtures.index_manifest([
        TestFixtures.descriptor(v1_digest, byte_size(v1_body), @oci_manifest,
          platform: %{
            "os" => "linux",
            "architecture" => "amd64",
            "variant" => "v1"
          }
        ),
        TestFixtures.descriptor(v2_digest, byte_size(v2_body), @oci_manifest,
          platform: %{
            "os" => "linux",
            "architecture" => "amd64",
            "variant" => "v2"
          }
        )
      ])

    root_digest = Digest.compute(index)

    transport = fn request ->
      cond do
        request.method == :head and String.ends_with?(request.url, "/latest") ->
          head_response(root_digest, byte_size(index), @oci_index)

        request.method == :get and String.ends_with?(request.url, "/latest") ->
          manifest_response(index, @oci_index)

        request.method == :head and
            String.ends_with?(request.url, URI.encode_www_form(v2_digest)) ->
          head_response(v2_digest, byte_size(v2_body), @oci_manifest)

        true ->
          flunk("unexpected request: #{inspect(request)}")
      end
    end

    assert {:ok, metadata} =
             Manifest.head(client(transport), @reference,
               platform: "linux/amd64/v3",
               platform_match: :compatible_best
             )

    assert metadata.digest == v2_digest

    exact_transport = fn request ->
      cond do
        request.method == :head -> head_response(root_digest, byte_size(index), @oci_index)
        request.method == :get -> manifest_response(index, @oci_index)
      end
    end

    assert {:error, %Regc.Error{code: :platform_not_found}} =
             Manifest.head(client(exact_transport), @reference, platform: "linux/amd64/v3")
  end

  test "repeats GET index and HEAD child for a nested index" do
    leaf = TestFixtures.image_manifest()
    leaf_digest = Digest.compute(leaf)

    nested =
      TestFixtures.index_manifest([
        TestFixtures.descriptor(leaf_digest, byte_size(leaf), @oci_manifest,
          platform: %{"os" => "linux", "architecture" => "amd64"}
        )
      ])

    nested_digest = Digest.compute(nested)

    root =
      TestFixtures.index_manifest([
        TestFixtures.descriptor(nested_digest, byte_size(nested), @oci_index,
          platform: %{"os" => "linux", "architecture" => "amd64"}
        )
      ])

    root_digest = Digest.compute(root)
    test_process = self()

    transport = fn request ->
      send(test_process, {:wire, request.method, request.url})

      cond do
        String.ends_with?(request.url, "/latest") and request.method == :head ->
          head_response(root_digest, byte_size(root), @oci_index)

        String.ends_with?(request.url, "/latest") and request.method == :get ->
          manifest_response(root, @oci_index)

        request.url =~ URI.encode_www_form(nested_digest) and request.method == :head ->
          head_response(nested_digest, byte_size(nested), @oci_index)

        request.url =~ URI.encode_www_form(nested_digest) and request.method == :get ->
          manifest_response(nested, @oci_index)

        request.url =~ URI.encode_www_form(leaf_digest) and request.method == :head ->
          head_response(leaf_digest, byte_size(leaf), @oci_manifest)

        true ->
          flunk("unexpected request: #{inspect(request)}")
      end
    end

    assert {:ok, metadata} =
             Manifest.head(client(transport), @reference, platform: "linux/amd64")

    assert metadata.digest == leaf_digest

    assert_receive {:wire, :head, _root}
    assert_receive {:wire, :get, _root}
    assert_receive {:wire, :head, _nested}
    assert_receive {:wire, :get, _nested}
    assert_receive {:wire, :head, _leaf}
    refute_receive {:wire, :get, _leaf}
  end

  test "gets the root once when HEAD omits media type during platform resolution" do
    child = TestFixtures.image_manifest()
    child_digest = Digest.compute(child)

    index =
      TestFixtures.index_manifest([
        TestFixtures.descriptor(child_digest, byte_size(child), @oci_manifest,
          platform: %{"os" => "linux", "architecture" => "amd64"}
        )
      ])

    test_process = self()

    transport = fn request ->
      send(test_process, {:wire, request.method, request.url})

      cond do
        request.method == :head and String.ends_with?(request.url, "/latest") ->
          {:ok, %Response{status: 200, body: "", headers: %{}}}

        request.method == :get and String.ends_with?(request.url, "/latest") ->
          manifest_response(index, @oci_index)

        request.method == :head ->
          head_response(child_digest, byte_size(child), @oci_manifest)
      end
    end

    assert {:ok, metadata} =
             Manifest.head(client(transport), @reference, platform: "linux/amd64")

    assert metadata.digest == child_digest
    assert_receive {:wire, :head, root_url}
    assert_receive {:wire, :get, ^root_url}
    assert_receive {:wire, :head, _child_url}
    refute_receive {:wire, :get, ^root_url}
  end

  test "preserves HEAD through bearer authentication" do
    body = TestFixtures.image_manifest()
    digest = Digest.compute(body)
    test_process = self()

    transport = fn request ->
      send(test_process, {:request, request})

      cond do
        String.contains?(request.url, "/token?") ->
          {:ok,
           %Response{
             status: 200,
             body: ~s({"token":"head-token"}),
             headers: %{}
           }}

        List.keyfind(request.headers, "authorization", 0) ==
            {"authorization", "Bearer head-token"} ->
          head_response(digest, byte_size(body), @oci_manifest)

        true ->
          {:ok,
           %Response{
             status: 401,
             body: "",
             headers: %{
               "www-authenticate" =>
                 ~s(Bearer realm="https://registry.example/token",service="registry.example")
             }
           }}
      end
    end

    assert {:ok, metadata} = Manifest.head(client(transport), @reference)
    assert metadata.digest == digest

    assert_receive {:request, %Request{method: :head}}
    assert_receive {:request, %Request{method: :get, url: token_url}}
    assert token_url =~ "/token?"

    assert_receive {:request,
                    %Request{
                      method: :head,
                      headers: authorized_headers
                    }}

    assert {"authorization", "Bearer head-token"} in authorized_headers
  end

  test "rejects conflicting HEAD digest metadata" do
    requested_digest = TestFixtures.sha256("a")
    header_digest = TestFixtures.sha256("b")

    transport = fn _request ->
      head_response(header_digest, 123, @oci_manifest)
    end

    assert {:error,
            %Regc.Error{
              code: :digest_mismatch,
              details: %{sources: sources}
            }} =
             Manifest.head(
               client(transport),
               "registry.example/team/app@#{requested_digest}"
             )

    assert sources.requested == requested_digest
    assert sources.header == header_digest
  end

  test "accepts independently valid HEAD digests using different algorithms" do
    body = TestFixtures.image_manifest()
    requested_digest = Digest.compute(body, :sha512)
    header_digest = Digest.compute(body, :sha256)

    transport = fn _request ->
      head_response(header_digest, byte_size(body), @oci_manifest)
    end

    assert {:ok, metadata} =
             Manifest.head(
               client(transport),
               "registry.example/team/app@#{requested_digest}"
             )

    assert metadata.digest == requested_digest
  end

  defp client(transport) do
    Client.new(transport: transport, max_retries: 0)
  end

  defp head_response(digest, size, media_type) do
    {:ok,
     %Response{
       status: 200,
       body: "",
       headers: %{
         "content-type" => media_type,
         "content-length" => Integer.to_string(size),
         "docker-content-digest" => digest
       }
     }}
  end

  defp manifest_response(body, media_type) do
    {:ok,
     %Response{
       status: 200,
       body: body,
       headers: %{
         "content-type" => media_type,
         "docker-content-digest" => Digest.compute(body)
       }
     }}
  end
end
