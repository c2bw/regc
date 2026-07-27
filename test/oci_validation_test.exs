defmodule Regc.Oci.Transport.AdapterIntegrationTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.{Digest, Error}
  alias Regc.Oci.Transport.Response

  import Regc.TestFixtures

  test "reports invalid HTTP transport options as non-retryable input errors" do
    assert {:error,
            %Error{
              stage: :manifest_fetch,
              code: :invalid_option,
              cause: {:invalid_option, :max_redirects},
              retryable?: false
            }} =
             Regc.check_image("registry.example.com/team/app:latest",
               max_redirects: "unbounded"
             )

    assert {:error,
            %Error{
              stage: :manifest_fetch,
              code: :invalid_option,
              cause: {:invalid_option, :transport},
              retryable?: false
            }} =
             Regc.check_image("registry.example.com/team/app:latest",
               transport: "invalid"
             )

    assert {:error,
            %Error{
              stage: :manifest_fetch,
              code: :invalid_option,
              cause: {:invalid_option, :max_redirects},
              retryable?: false
            }} =
             Regc.check_image("registry.example.com/team/app:latest",
               max_redirects: "unbounded",
               transport: fn _request -> flunk("transport should not be called") end
             )

    refute Regc.Oci.Transport.retryable_error?({:invalid_option, :timeout})
  end

  test "does not mark custom transport exceptions as retryable" do
    assert {:error,
            %Error{
              stage: :manifest_fetch,
              code: :transport_error,
              cause: %ArgumentError{message: "transport failed"},
              retryable?: false
            }} =
             Regc.check_image("registry.example.com/team/app:latest",
               transport: fn _request -> raise ArgumentError, "transport failed" end
             )
  end

  test "wraps custom transport throws and exits as structured errors" do
    for {callback, expected_cause} <- [
          {fn _request -> throw(:transport_failed) end, {:throw, :transport_failed}},
          {fn _request -> exit(:transport_failed) end, {:exit, :transport_failed}}
        ] do
      assert {:error,
              %Error{
                stage: :manifest_fetch,
                code: :transport_error,
                cause: ^expected_cause,
                retryable?: false
              }} =
               Regc.check_image("registry.example.com/team/app:latest",
                 transport: callback
               )
    end
  end

  test "wraps config transport control-flow failures as structured errors" do
    config_body = image_config()
    config_digest = Digest.compute(config_body)
    manifest_body = image_manifest(config_digest, byte_size(config_body))

    transport = fn request ->
      if String.contains?(request.url, "/manifests/") do
        {:ok, %Response{status: 200, headers: %{}, body: manifest_body}}
      else
        throw(:config_transport_failed)
      end
    end

    assert {:error,
            %Error{
              stage: :config_fetch,
              code: :transport_error,
              cause: {:throw, :config_transport_failed},
              retryable?: false
            }} =
             Regc.inspect_image("registry.example.com/team/app:latest",
               transport: transport
             )
  end

  test "returns structured errors for malformed custom transport responses" do
    manifest_body = image_manifest()
    manifest_digest = Digest.compute(manifest_body)

    assert {:error,
            %Error{
              stage: :manifest_fetch,
              code: :transport_error,
              retryable?: false
            }} =
             Regc.check_image("registry.example.com/team/app:latest",
               transport: fn _request ->
                 {:ok, %Response{status: 200, headers: nil, body: manifest_body}}
               end
             )

    assert {:error,
            %Error{
              stage: :manifest_fetch,
              code: :transport_error,
              retryable?: false
            }} =
             Regc.check_image("registry.example.com/team/app:latest",
               transport: fn _request ->
                 {:ok,
                  %Response{
                    status: 200,
                    headers: [
                      {"docker-content-digest", sha256("f")},
                      {"Docker-Content-Digest", manifest_digest}
                    ],
                    body: manifest_body
                  }}
               end
             )

    for invalid_status <- ["200", 99, 600] do
      assert {:error,
              %Error{
                stage: :manifest_fetch,
                code: :transport_error,
                retryable?: false
              }} =
               Regc.check_image("registry.example.com/team/app:latest",
                 transport: fn _request ->
                   {:ok,
                    %Response{
                      status: invalid_status,
                      headers: %{},
                      body: manifest_body
                    }}
                 end
               )
    end

    config_body = image_config()
    config_digest = Digest.compute(config_body)
    manifest_body = image_manifest(config_digest, byte_size(config_body))

    transport = fn request ->
      if String.contains?(request.url, "/manifests/") do
        {:ok, %Response{status: 200, headers: %{}, body: manifest_body}}
      else
        {:ok, %Response{status: 200, headers: nil, body: config_body}}
      end
    end

    assert {:error,
            %Error{
              stage: :config_fetch,
              code: :transport_error,
              retryable?: false
            }} =
             Regc.inspect_image("registry.example.com/team/app:latest",
               transport: transport
             )

    duplicate_config_headers_transport = fn request ->
      if String.contains?(request.url, "/manifests/") do
        {:ok, %Response{status: 200, headers: %{}, body: manifest_body}}
      else
        {:ok,
         %Response{
           status: 200,
           headers: [
             {"content-length", Integer.to_string(byte_size(config_body))},
             {"Content-Length", Integer.to_string(byte_size(config_body))}
           ],
           body: config_body
         }}
      end
    end

    assert {:error,
            %Error{
              stage: :config_fetch,
              code: :transport_error,
              retryable?: false
            }} =
             Regc.inspect_image("registry.example.com/team/app:latest",
               transport: duplicate_config_headers_transport
             )

    invalid_status_transport = fn request ->
      if String.contains?(request.url, "/manifests/") do
        {:ok, %Response{status: 200, headers: %{}, body: manifest_body}}
      else
        {:ok, %Response{status: "200", headers: %{}, body: config_body}}
      end
    end

    assert {:error,
            %Error{
              stage: :config_fetch,
              code: :transport_error,
              retryable?: false
            }} =
             Regc.inspect_image("registry.example.com/team/app:latest",
               transport: invalid_status_transport
             )
  end
end

defmodule Regc.Oci.DescriptorIntegrationTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.Error
  alias Regc.Oci.Transport.Response

  import Regc.TestFixtures

  test "rejects descriptors with malformed media types and URLs" do
    for {overrides, reason} <- [
          {%{"mediaType" => "not a media type"}, :invalid_media_type},
          {%{"artifactType" => "not a media type"}, :invalid_artifact_type},
          {%{"urls" => ["/relative/path"]}, :invalid_urls}
        ] do
      manifest_body = image_manifest(sha256("c"), 123, overrides)

      assert {:error,
              %Error{
                stage: :manifest_validate,
                code: :invalid_manifest,
                details: %{reason: ^reason}
              }} =
               Regc.check_image("registry.example.com/team/app:latest",
                 transport: fn _request ->
                   {:ok, %Response{status: 200, headers: %{}, body: manifest_body}}
                 end
               )
    end
  end
end

defmodule Regc.Oci.Platform.IntegrationTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.{Descriptor, Error, Platform}

  import Regc.TestFixtures, only: [sha256: 1]

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"

  test "normalizes common runtime architecture aliases to OCI platforms" do
    assert {:ok, %Platform{os: "linux", architecture: "arm", variant: "v7"}} =
             Platform.parse("linux/armv7l")

    assert {:ok, %Platform{os: "linux", architecture: "386", variant: nil}} =
             Platform.parse("linux/i686")

    assert {:ok, %Platform{os: "linux", architecture: "ppc64le", variant: nil}} =
             Platform.parse("linux/powerpc64le")
  end

  test "normalizes descriptor platform metadata when decoding it" do
    document = %{
      "mediaType" => @oci_manifest,
      "digest" => sha256("1"),
      "size" => 1,
      "platform" => %{
        "os" => "linux",
        "architecture" => "armv7l",
        "os.features" => ["feature-b", "feature-a", "feature-a"]
      }
    }

    assert {:ok,
            %Descriptor{
              platform: %Platform{
                os: "linux",
                architecture: "arm",
                variant: "v7",
                os_features: ["feature-a", "feature-b"]
              }
            }} = Descriptor.from_map(document)

    invalid = Map.put(document, "platform", "linux/arm/v7")

    assert {:error, :invalid_platform} = Descriptor.from_map(invalid)
    assert Platform.advertised([%{platform: invalid["platform"]}]) == []

    assert {:ok, requested} = Platform.parse("linux/arm/v7")

    assert {:error, %Error{code: :platform_not_found}} =
             Platform.select([%{platform: invalid["platform"]}], requested)
  end

  test "preserves platform qualifiers and rejects ambiguous base-platform matches" do
    first =
      %Descriptor{
        media_type: @oci_manifest,
        digest: sha256("1"),
        size: 1,
        platform: %{
          "os" => "windows",
          "architecture" => "amd64",
          "os.version" => "10.0.17763.5458",
          "os.features" => ["win32k"]
        }
      }

    second =
      %Descriptor{
        media_type: @oci_manifest,
        digest: sha256("2"),
        size: 1,
        platform: %{
          "os" => "windows",
          "architecture" => "amd64",
          "os.version" => "10.0.20348.2402",
          "os.features" => ["win32k"]
        }
      }

    assert {:ok, base} = Platform.parse("windows/amd64")

    assert {:error, %Error{stage: :platform, code: :ambiguous_platform}} =
             Platform.select([first, second], base)

    assert {:ok, requested} =
             Platform.parse(%{
               os: "windows",
               architecture: "amd64",
               os_version: "10.0.20348.2402",
               os_features: ["win32k"]
             })

    assert {:ok, ^second} = Platform.select([first, second], requested)

    same_platform = %{second | digest: sha256("3")}

    assert {:error, %Error{stage: :platform, code: :ambiguous_platform}} =
             Platform.select([second, same_platform], requested)

    assert {:ok, ^second} = Platform.select([second, second], requested)

    metadata_duplicate = %{
      second
      | urls: ["https://mirror.example.com/manifest"],
        annotations: %{"org.example.note" => "same content"}
    }

    assert {:ok, ^second} =
             Platform.select([second, metadata_duplicate], requested)

    inline_duplicate = %{metadata_duplicate | data: "embedded"}

    assert {:ok, ^inline_duplicate} =
             Platform.select([second, inline_duplicate], requested)

    assert Platform.advertised([second, metadata_duplicate]) ==
             Platform.advertised([second])

    assert Enum.map(Platform.advertised([first, second]), & &1.os_version) == [
             "10.0.17763.5458",
             "10.0.20348.2402"
           ]
  end
end
