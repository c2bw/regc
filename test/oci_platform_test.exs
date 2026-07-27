defmodule Regc.Oci.Platform.InspectionIntegrationTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.{Digest, Error, Platform, Reference}
  alias Regc.Oci.Transport.Response
  alias Regc.RegistryTestTransport

  import Regc.TestFixtures

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"

  @oci_index "application/vnd.oci.image.index.v1+json"

  test "discovers and normalizes the local runtime platform" do
    assert {:ok, %Platform{os: os, architecture: architecture}} = Platform.parse(:local)
    assert is_binary(os) and os != ""
    assert is_binary(architecture) and architecture != ""
  end

  test "validates requested OS qualifiers against the decoded image config" do
    config_body =
      image_config(%{
        "os" => "windows",
        "os.version" => "10.0.20348.2402",
        "os.features" => ["win32k"]
      })

    config_digest = Digest.compute(config_body)
    manifest_body = image_manifest(config_digest, byte_size(config_body))

    transport = RegistryTestTransport.image(manifest_body, config_body)

    assert {:ok, image} =
             Regc.inspect_image("registry.example.com/team/app:latest",
               platform: %{
                 os: "windows",
                 architecture: "amd64",
                 os_version: "10.0.20348.2402",
                 os_features: ["win32k"]
               },
               transport: transport
             )

    assert image.platform.os_version == "10.0.20348.2402"
    assert image.platform.os_features == ["win32k"]
  end

  test "preserves and validates the exact platform from the selected descriptor" do
    config_body =
      image_config(%{
        "architecture" => "arm",
        "variant" => "v6"
      })

    config_digest = Digest.compute(config_body)
    manifest_body = image_manifest(config_digest, byte_size(config_body))
    manifest_digest = Digest.compute(manifest_body)

    index_body =
      JSON.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => @oci_index,
        "manifests" => [
          %{
            "mediaType" => @oci_manifest,
            "digest" => manifest_digest,
            "size" => byte_size(manifest_body),
            "platform" => %{
              "os" => "linux",
              "architecture" => "arm",
              "variant" => "v7"
            }
          }
        ]
      })

    transport = fn request ->
      cond do
        String.ends_with?(request.url, "/manifests/latest") ->
          {:ok, %Response{status: 200, headers: %{}, body: index_body}}

        String.contains?(request.url, "/manifests/") ->
          {:ok, %Response{status: 200, headers: %{}, body: manifest_body}}

        true ->
          {:ok, %Response{status: 200, headers: %{}, body: config_body}}
      end
    end

    assert {:ok, checked} =
             Regc.check_image("registry.example.com/team/app:latest",
               platform: "linux/arm",
               transport: transport
             )

    assert checked.platform == %Platform{
             os: "linux",
             architecture: "arm",
             variant: "v7"
           }

    assert {:error,
            %Error{
              stage: :platform,
              code: :platform_mismatch,
              message: "image config does not match the selected descriptor platform",
              details: %{
                requested: %{architecture: "arm", variant: "v7"},
                actual: %{architecture: "arm", variant: "v6"},
                source: :descriptor
              }
            }} =
             Regc.inspect_image("registry.example.com/team/app:latest",
               platform: "linux/arm",
               transport: transport
             )
  end

  test "retains descriptor-only CPU features after inspecting the config" do
    config_body = image_config()
    config_digest = Digest.compute(config_body)
    manifest_body = image_manifest(config_digest, byte_size(config_body))
    manifest_digest = Digest.compute(manifest_body)

    index_body =
      JSON.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => @oci_index,
        "manifests" => [
          %{
            "mediaType" => @oci_manifest,
            "digest" => manifest_digest,
            "size" => byte_size(manifest_body),
            "platform" => %{
              "os" => "linux",
              "architecture" => "amd64",
              "features" => ["sse4"]
            }
          }
        ]
      })

    transport = fn request ->
      cond do
        String.ends_with?(request.url, "/manifests/latest") ->
          {:ok, %Response{status: 200, headers: %{}, body: index_body}}

        String.contains?(request.url, "/manifests/") ->
          {:ok, %Response{status: 200, headers: %{}, body: manifest_body}}

        true ->
          {:ok, %Response{status: 200, headers: %{}, body: config_body}}
      end
    end

    assert {:ok, image} =
             Regc.inspect_image("registry.example.com/team/app:latest",
               platform: %{os: "linux", architecture: "amd64", features: ["sse4"]},
               transport: transport
             )

    assert image.platform.features == ["sse4"]
    assert image.platforms == [image.platform]
  end

  test "replaces a selected advertised platform with config qualifiers" do
    config_body = image_config(%{"variant" => "v2"})
    config_digest = Digest.compute(config_body)
    manifest_body = image_manifest(config_digest, byte_size(config_body))
    manifest_digest = Digest.compute(manifest_body)

    index_body =
      JSON.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => @oci_index,
        "manifests" => [
          %{
            "mediaType" => @oci_manifest,
            "digest" => manifest_digest,
            "size" => byte_size(manifest_body),
            "platform" => %{
              "os" => "linux",
              "architecture" => "amd64"
            }
          }
        ]
      })

    transport = fn request ->
      cond do
        String.ends_with?(request.url, "/manifests/latest") ->
          {:ok, %Response{status: 200, headers: %{}, body: index_body}}

        String.contains?(request.url, "/manifests/") ->
          {:ok, %Response{status: 200, headers: %{}, body: manifest_body}}

        true ->
          {:ok, %Response{status: 200, headers: %{}, body: config_body}}
      end
    end

    assert {:ok, image} =
             Regc.inspect_image("registry.example.com/team/app:latest",
               platform: "linux/amd64",
               transport: transport
             )

    assert image.platform.variant == "v2"
    assert image.platforms == [image.platform]
  end

  test "check and inspect reject unverifiable CPU features for a direct image manifest" do
    manifest_body = image_manifest()

    transport = fn request ->
      if String.contains?(request.url, "/manifests/") do
        {:ok, %Response{status: 200, headers: %{}, body: manifest_body}}
      else
        flunk("config should not be fetched")
      end
    end

    for operation <- [&Regc.check_image/2, &Regc.inspect_image/2] do
      assert {:error,
              %Error{
                stage: :platform,
                code: :platform_features_unverifiable,
                details: %{features: ["sse4"]}
              }} =
               operation.("registry.example.com/team/app:latest",
                 platform: %{os: "linux", architecture: "amd64", features: ["sse4"]},
                 transport: transport
               )
    end
  end
end

defmodule Regc.Oci.Manifest.ArtifactValidationIntegrationTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.Error
  alias Regc.Oci.Transport.Response

  import Regc.TestFixtures

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"

  test "rejects malformed top-level OCI artifact and subject fields" do
    {:ok, document} = JSON.decode(image_manifest())

    invalid_documents = [
      {
        Map.put(document, "artifactType", "not a media type"),
        %{field: :artifact_type, reason: :invalid_artifact_type}
      },
      {
        Map.put(document, "subject", %{
          "mediaType" => @oci_manifest,
          "digest" => sha256("1"),
          "size" => -1
        }),
        %{field: :subject, reason: :invalid_size}
      }
    ]

    for {invalid_document, expected_details} <- invalid_documents do
      manifest_body = JSON.encode!(invalid_document)

      assert {:error,
              %Error{
                stage: :manifest_validate,
                code: :invalid_manifest,
                details: ^expected_details
              }} =
               Regc.check_image("registry.example.com/team/app:latest",
                 transport: fn _request ->
                   {:ok, %Response{status: 200, headers: %{}, body: manifest_body}}
                 end
               )
    end
  end
end

defmodule Regc.Oci.Platform.SelectionIntegrationTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.{Digest, Error, Reference}
  alias Regc.Oci.Transport.Response

  import Regc.TestFixtures

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @oci_index "application/vnd.oci.image.index.v1+json"

  test "includes the image reference in platform-not-found errors" do
    index_body =
      JSON.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => @oci_index,
        "manifests" => []
      })

    assert {:error,
            %Error{
              stage: :platform,
              code: :platform_not_found,
              reference: %Reference{original: "registry.example.com/team/app:latest"}
            }} =
             Regc.check_image("registry.example.com/team/app:latest",
               platform: "linux/amd64",
               transport: fn _request ->
                 {:ok, %Response{status: 200, headers: %{}, body: index_body}}
               end
             )
  end

  test "skips non-image descriptors when selecting a platform" do
    child_body = image_manifest()
    child_digest = Digest.compute(child_body)
    artifact_digest = sha256("f")

    index_body =
      JSON.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => @oci_index,
        "manifests" => [
          %{
            "mediaType" => "application/vnd.oci.artifact.manifest.v1+json",
            "digest" => artifact_digest,
            "size" => 1,
            "platform" => %{"os" => "linux", "architecture" => "amd64"}
          },
          %{
            "mediaType" => @oci_manifest,
            "digest" => child_digest,
            "size" => byte_size(child_body),
            "platform" => %{"os" => "linux", "architecture" => "amd64"}
          }
        ]
      })

    test_process = self()

    transport = fn request ->
      send(test_process, {:candidate_url, request.url})

      if String.ends_with?(request.url, "/manifests/latest") do
        {:ok, %Response{status: 200, headers: %{}, body: index_body}}
      else
        {:ok, %Response{status: 200, headers: %{}, body: child_body}}
      end
    end

    assert {:ok, image} =
             Regc.check_image("registry.example.com/team/app:latest",
               platform: "linux/amd64",
               transport: transport
             )

    assert image.selected_ref.digest == child_digest
    assert Enum.map(image.platforms, &{&1.os, &1.architecture}) == [{"linux", "amd64"}]

    artifact_url =
      "https://registry.example.com/v2/team/app/manifests/" <>
        URI.encode_www_form(artifact_digest)

    refute_received {:candidate_url, ^artifact_url}
  end
end

defmodule Regc.Oci.Transport.RetryabilityIntegrationTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.Error

  test "does not mark redirect policy failures as retryable" do
    assert {:error,
            %Error{
              stage: :manifest_fetch,
              code: :transport_error,
              cause: {:private_redirect, "private.test"},
              retryable?: false
            }} =
             Regc.check_image("registry.example.com/team/app:latest",
               transport: fn _request ->
                 {:error, {:private_redirect, "private.test"}}
               end
             )
  end
end
