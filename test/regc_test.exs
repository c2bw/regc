defmodule Regc.PublicApiTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.{Digest, Image}
  alias Regc.Oci.Transport.Response

  import Regc.TestFixtures

  doctest Regc

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"

  test "checks a tagged single-platform image and pins the result" do
    body = image_manifest()
    digest = Digest.compute(body)

    transport = fn request ->
      send(self(), {:request, request})

      {:ok,
       %Response{
         status: 200,
         headers: %{
           "content-type" => @oci_manifest <> "; charset=utf-8",
           "docker-content-digest" => digest
         },
         body: body
       }}
    end

    assert {:ok, %Image.Resolved{} = image} =
             Regc.check_image("registry.example.com/team/app:v1",
               platform: "linux/amd64",
               transport: transport
             )

    assert image.source_ref.tag == "v1"
    assert image.source_ref.digest == nil
    assert image.root_ref.tag == nil
    assert image.root_ref.digest == digest
    assert image.selected_ref.digest == digest
    assert image.platform == nil
    assert image.config_descriptor.digest == sha256("c")
    assert Enum.map(image.layer_descriptors, & &1.digest) == [sha256("a"), sha256("b")]

    assert_received {:request, request}
    assert request.url == "https://registry.example.com/v2/team/app/manifests/v1"
    assert request.max_body_bytes == 4 * 1024 * 1024
    assert {"accept-encoding", "identity"} in request.headers

    expected_user_agent = "regc/" <> to_string(Application.spec(:regc, :vsn))
    assert {"user-agent", expected_user_agent} in request.headers
  end
end

defmodule Regc.Oci.Client.IndexSelectionIntegrationTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.{Digest, Error}
  alias Regc.Oci.Transport.Response
  alias Regc.TestTransport

  import Regc.TestFixtures

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @oci_index "application/vnd.oci.image.index.v1+json"

  test "resolves an index child by exact platform and only uses its digest afterwards" do
    child_body = image_manifest()
    child_digest = Digest.compute(child_body)
    root_body = image_index(child_digest, byte_size(child_body))
    root_digest = Digest.compute(root_body)
    test_process = self()

    transport = fn request ->
      send(test_process, {:url, request.url})

      if String.ends_with?(request.url, "/v2/team/app/manifests/v2") do
        {:ok,
         %Response{
           status: 200,
           headers: %{
             "content-type" => @oci_index,
             "docker-content-digest" => root_digest
           },
           body: root_body
         }}
      else
        {:ok,
         %Response{
           status: 200,
           headers: %{"content-type" => @oci_manifest},
           body: child_body
         }}
      end
    end

    assert {:ok, image} =
             Regc.check_image("registry.example.com/team/app:v2",
               platform: "linux/amd64",
               transport: transport
             )

    assert image.root_ref.digest == root_digest
    assert image.selected_ref.digest == child_digest
    assert image.root_manifest.kind == :index
    assert image.manifest.kind == :image

    encoded_digest = URI.encode_www_form(child_digest)
    assert_received {:url, "https://registry.example.com/v2/team/app/manifests/v2"}

    assert_received {:url,
                     "https://registry.example.com/v2/team/app/manifests/" <>
                       ^encoded_digest}
  end

  test "resolves an inline child manifest without fetching it from the registry" do
    child_body = image_manifest()
    child_digest = Digest.compute(child_body)

    root_body =
      JSON.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => @oci_index,
        "manifests" => [
          %{
            "mediaType" => @oci_manifest,
            "digest" => child_digest,
            "size" => byte_size(child_body),
            "data" => Base.encode64(child_body),
            "platform" => %{"os" => "linux", "architecture" => "amd64"}
          }
        ]
      })

    test_process = self()

    transport = fn request ->
      send(test_process, {:inline_manifest_url, request.url})

      if String.ends_with?(request.url, "/manifests/latest") do
        {:ok, %Response{status: 200, headers: %{}, body: root_body}}
      else
        flunk("inline child manifest should not be fetched")
      end
    end

    assert {:ok, image} =
             Regc.check_image("registry.example.com/team/app:latest",
               platform: "linux/amd64",
               transport: transport
             )

    assert image.selected_ref.digest == child_digest

    assert_received {:inline_manifest_url,
                     "https://registry.example.com/v2/team/app/manifests/latest"}

    refute_received {:inline_manifest_url, _child_url}
  end

  test "checks an index without selecting a platform or fetching a child" do
    child_body = image_manifest()
    child_digest = Digest.compute(child_body)
    root_body = image_index(child_digest, byte_size(child_body))
    root_digest = Digest.compute(root_body)
    test_process = self()

    transport = fn request ->
      send(test_process, {:platform_neutral_url, request.url})

      {:ok,
       %Response{
         status: 200,
         headers: %{
           "content-type" => @oci_index,
           "docker-content-digest" => root_digest
         },
         body: root_body
       }}
    end

    assert {:ok, image} =
             Regc.check_image("registry.example.com/team/app:v2",
               transport: transport
             )

    assert image.platform == nil
    assert image.selected_ref == nil
    assert image.manifest == nil
    assert image.config_descriptor == nil
    assert image.layer_descriptors == []
    assert image.root_manifest.kind == :index

    assert Enum.map(image.platforms, &{&1.os, &1.architecture, &1.variant}) == [
             {"linux", "arm64", nil},
             {"linux", "amd64", nil}
           ]

    assert_received {:platform_neutral_url,
                     "https://registry.example.com/v2/team/app/manifests/v2"}

    refute_received {:platform_neutral_url, _child_url}
  end

  test "requires a platform to inspect an image index" do
    child_body = image_manifest()
    child_digest = Digest.compute(child_body)
    root_body = image_index(child_digest, byte_size(child_body))

    transport =
      TestTransport.returning(
        {:ok,
         %Response{
           status: 200,
           headers: %{"content-type" => @oci_index},
           body: root_body
         }}
      )

    assert {:error,
            %Error{
              stage: :manifest_resolve,
              code: :platform_required,
              message: "a platform is required to inspect an image index"
            }} =
             Regc.inspect_image("registry.example.com/team/app:v2",
               transport: transport
             )
  end
end

defmodule Regc.Oci.Registry.ClientBoundaryIntegrationTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.Error
  alias Regc.Oci.Transport.Response
  alias Regc.TestTransport

  import Regc.TestFixtures

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"

  test "rejects a wrong Docker-Content-Digest header" do
    transport =
      TestTransport.returning(
        {:ok,
         %Response{
           status: 200,
           headers: %{
             "content-type" => @oci_manifest,
             "docker-content-digest" => sha256("f")
           },
           body: image_manifest()
         }}
      )

    assert {:error, %Error{code: :digest_mismatch, stage: :manifest_verify}} =
             Regc.check_image("registry.example.com/team/app:v1",
               platform: "linux/amd64",
               transport: transport
             )
  end

  test "maps a missing tag to a structured error" do
    transport =
      TestTransport.returning({:ok, %Response{status: 404, headers: %{}, body: ""}})

    assert {:error,
            %Error{
              code: :manifest_not_found,
              status: 404,
              retryable?: false
            }} =
             Regc.check_image("registry.example.com/team/missing:v1",
               platform: "linux/amd64",
               transport: transport
             )
  end

  test "wraps transport failures in a structured retryable error" do
    transport = TestTransport.returning({:error, :closed})

    assert {:error,
            %Error{
              stage: :manifest_fetch,
              code: :transport_error,
              cause: :closed,
              retryable?: true
            }} =
             Regc.check_image("registry.example.com/team/app:v1",
               platform: "linux/amd64",
               transport: transport
             )
  end
end

defmodule Regc.Oci.Image.InspectionIntegrationTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.{Digest, Error}
  alias Regc.Oci.Transport.Response
  alias Regc.RegistryTestTransport

  import Regc.TestFixtures

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"

  test "inspects the verified config blob and exposes the image creation timestamp" do
    config_body = image_config()
    config_digest = Digest.compute(config_body)
    manifest_body = image_manifest(config_digest, byte_size(config_body))
    manifest_digest = Digest.compute(manifest_body)
    test_process = self()

    transport = fn request ->
      send(test_process, {:inspect_url, request.url})

      if String.contains?(request.url, "/manifests/") do
        {:ok,
         %Response{
           status: 200,
           headers: %{
             "content-type" => @oci_manifest,
             "docker-content-digest" => manifest_digest
           },
           body: manifest_body
         }}
      else
        {:ok,
         %Response{
           status: 200,
           headers: %{
             "content-type" => "application/vnd.oci.image.config.v1+json",
             "content-length" => Integer.to_string(byte_size(config_body))
           },
           body: config_body
         }}
      end
    end

    opts = [transport: transport]

    assert {:ok, image} =
             Regc.inspect_image("registry.example.com/team/app:latest", opts)

    assert image.platform.os == "linux"
    assert image.platform.architecture == "amd64"
    assert image.platforms == [image.platform]
    assert image.config.created == "2026-07-24T14:15:16.123456789Z"
    assert image.config.os == "linux"
    assert image.config.architecture == "amd64"
    assert image.config.rootfs_type == "layers"
    assert image.config.rootfs_diff_ids == [sha256("d"), sha256("e")]
    assert image.config.raw["config"]["Cmd"] == ["/app/start"]

    encoded_digest = URI.encode_www_form(config_digest)

    assert_received {:inspect_url,
                     "https://registry.example.com/v2/team/app/blobs/" <>
                       ^encoded_digest}

    assert {:ok, "2026-07-24T14:15:16.123456789Z"} =
             Regc.image_created("registry.example.com/team/app:latest", opts)
  end

  test "rejects config bytes that do not match the manifest descriptor" do
    config_body = image_config()
    manifest_body = image_manifest(sha256("f"), byte_size(config_body))

    transport =
      RegistryTestTransport.image(manifest_body, config_body,
        manifest_headers: %{"content-type" => @oci_manifest}
      )

    assert {:error,
            %Error{
              stage: :config_verify,
              code: :digest_mismatch,
              digest: "sha256:" <> _
            }} =
             Regc.inspect_image("registry.example.com/team/app:latest",
               platform: "linux/amd64",
               transport: transport
             )
  end

  test "rejects an image config whose platform disagrees with the request" do
    config_body = image_config(%{"architecture" => "arm64"})
    config_digest = Digest.compute(config_body)
    manifest_body = image_manifest(config_digest, byte_size(config_body))

    transport =
      RegistryTestTransport.image(manifest_body, config_body,
        manifest_headers: %{"content-type" => @oci_manifest}
      )

    assert {:error,
            %Error{
              stage: :platform,
              code: :platform_mismatch,
              details: %{
                requested: %{os: "linux", architecture: "amd64"},
                actual: %{os: "linux", architecture: "arm64"}
              }
            }} =
             Regc.inspect_image("registry.example.com/team/app:latest",
               platform: "linux/amd64",
               transport: transport
             )
  end
end

defmodule Regc.Oci.Client.OptionsIntegrationTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.Error

  test "rejects an invalid manifest byte limit" do
    assert {:error,
            %Error{
              stage: :manifest_resolve,
              code: :invalid_option,
              message: "max_manifest_bytes must be a non-negative integer"
            }} =
             Regc.check_image("registry.example.com/team/app:latest",
               platform: "linux/amd64",
               max_manifest_bytes: "unbounded"
             )
  end

  test "rejects an invalid config byte limit before fetching a manifest" do
    for operation <- [&Regc.check_image/2, &Regc.inspect_image/2] do
      assert {:error,
              %Error{
                stage: :manifest_resolve,
                code: :invalid_option,
                message: "max_config_bytes must be a non-negative integer"
              }} =
               operation.("registry.example.com/team/app:latest",
                 max_config_bytes: "unbounded",
                 transport: fn _request -> flunk("transport should not be called") end
               )
    end
  end
end
