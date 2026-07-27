defmodule Regc.Oci.Client.NestedIndexResolutionTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.{Digest, Error}
  alias Regc.RegistryTestTransport

  import Regc.TestFixtures

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"

  @oci_index "application/vnd.oci.image.index.v1+json"

  test "resolves a platform through a platform-neutral nested index" do
    image_body = image_manifest()
    image_digest = Digest.compute(image_body)

    nested_body =
      index_manifest([
        descriptor_for(image_body, @oci_manifest,
          platform: %{"os" => "linux", "architecture" => "amd64"}
        )
      ])

    nested_digest = Digest.compute(nested_body)

    root_body = index_manifest([descriptor_for(nested_body, @oci_index)])

    transport =
      RegistryTestTransport.manifest_graph(root_body, %{
        nested_digest => nested_body,
        image_digest => image_body
      })

    assert {:ok, image} =
             Regc.check_image("registry.example.com/team/app:latest",
               platform: "linux/amd64",
               transport: transport
             )

    assert image.manifest.kind == :image
    assert image.selected_ref.digest == image_digest
  end

  test "rejects ambiguous matches spread across platform-neutral nested indexes" do
    first_image = image_manifest()

    second_image =
      first_image
      |> JSON.decode!()
      |> Map.put("annotations", %{"org.example.selection" => "second"})
      |> JSON.encode!()

    first_image_digest = Digest.compute(first_image)
    second_image_digest = Digest.compute(second_image)

    nested = fn image_digest, image_size ->
      index_manifest([
        descriptor(image_digest, image_size, @oci_manifest,
          platform: %{"os" => "linux", "architecture" => "amd64"}
        )
      ])
    end

    first_nested = nested.(first_image_digest, byte_size(first_image))
    second_nested = nested.(second_image_digest, byte_size(second_image))
    first_nested_digest = Digest.compute(first_nested)
    second_nested_digest = Digest.compute(second_nested)

    root_body =
      index_manifest([
        descriptor_for(first_nested, @oci_index),
        descriptor_for(second_nested, @oci_index)
      ])

    bodies = %{
      first_nested_digest => first_nested,
      second_nested_digest => second_nested,
      first_image_digest => first_image,
      second_image_digest => second_image
    }

    transport = RegistryTestTransport.manifest_graph(root_body, bodies)

    assert {:error, %Error{stage: :platform, code: :ambiguous_platform}} =
             Regc.check_image("registry.example.com/team/app:latest",
               platform: "linux/amd64",
               transport: transport
             )
  end
end

defmodule Regc.Oci.Image.MediaValidationIntegrationTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.{Digest, Error}
  alias Regc.Oci.Transport.Response
  alias Regc.RegistryTestTransport

  import Regc.TestFixtures

  @oci_config "application/vnd.oci.image.config.v1+json"
  @docker_manifest "application/vnd.docker.distribution.manifest.v2+json"
  @docker_config "application/vnd.docker.container.image.v1+json"
  @docker_layer "application/vnd.docker.image.rootfs.diff.tar.gzip"

  test "check and inspect reject an unsupported image config media type" do
    config_body = image_config()
    config_digest = Digest.compute(config_body)

    for media_type <- ["text/plain", @docker_config],
        operation <- [&Regc.check_image/2, &Regc.inspect_image/2] do
      manifest_body =
        image_manifest(config_digest, byte_size(config_body), %{
          "mediaType" => media_type
        })

      transport = RegistryTestTransport.image(manifest_body, config_body)

      assert {:error,
              %Error{
                stage: :config_decode,
                code: :unsupported_media_type,
                details: %{media_type: ^media_type, expected: @oci_config}
              }} =
               operation.("registry.example.com/team/app:latest",
                 transport: transport
               )
    end
  end

  test "rejects unsupported image layer media types" do
    {:ok, document} = JSON.decode(image_manifest())

    manifest_body =
      document
      |> put_in(["layers", Access.at(0), "mediaType"], "text/plain")
      |> JSON.encode!()

    assert {:error,
            %Error{
              stage: :manifest_validate,
              code: :unsupported_media_type,
              details: %{field: {:layers, 0}, media_type: "text/plain"}
            }} =
             Regc.check_image("registry.example.com/team/app:latest",
               transport: fn _request ->
                 {:ok, %Response{status: 200, headers: %{}, body: manifest_body}}
               end
             )
  end

  test "accepts a consistent Docker image media-type family" do
    {:ok, document} = JSON.decode(image_manifest())

    document =
      document
      |> Map.put("mediaType", @docker_manifest)
      |> put_in(["config", "mediaType"], @docker_config)
      |> update_in(["layers"], fn layers ->
        Enum.map(layers, &Map.put(&1, "mediaType", @docker_layer))
      end)

    manifest_body = JSON.encode!(document)

    assert {:ok, image} =
             Regc.check_image("registry.example.com/team/app:latest",
               transport: fn _request ->
                 {:ok, %Response{status: 200, headers: %{}, body: manifest_body}}
               end
             )

    assert image.manifest.descriptor.media_type == @docker_manifest
  end
end

defmodule Regc.Oci.Image.ConfigValidationIntegrationTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.{Digest, Error}
  alias Regc.Oci.Transport.Response
  alias Regc.{RegistryTestTransport, TestTransport}

  import Regc.TestFixtures

  @docker_manifest "application/vnd.docker.distribution.manifest.v2+json"
  @docker_config "application/vnd.docker.container.image.v1+json"
  @docker_layer "application/vnd.docker.image.rootfs.diff.tar.gzip"

  test "rejects malformed Docker image config extensions" do
    invalid_configs = [
      %{"OnBuild" => "RUN echo invalid"},
      %{"Shell" => "/bin/sh"},
      %{"AttachStdin" => "true"},
      %{"Hostname" => 123},
      %{"Healthcheck" => "always"},
      %{"Healthcheck" => %{"Test" => "CMD curl localhost"}},
      %{"Healthcheck" => %{"Interval" => -1}}
    ]

    for invalid_config <- invalid_configs do
      config_body = image_config(%{"config" => invalid_config})
      config_digest = Digest.compute(config_body)
      {:ok, document} = JSON.decode(image_manifest(config_digest, byte_size(config_body)))

      manifest_body =
        document
        |> Map.put("mediaType", @docker_manifest)
        |> put_in(["config", "mediaType"], @docker_config)
        |> update_in(["layers"], fn layers ->
          Enum.map(layers, &Map.put(&1, "mediaType", @docker_layer))
        end)
        |> JSON.encode!()

      transport = RegistryTestTransport.image(manifest_body, config_body)

      assert {:error, %Error{stage: :config_decode, code: :invalid_config}} =
               Regc.inspect_image("registry.example.com/team/app:latest",
                 platform: "linux/amd64",
                 transport: transport
               )
    end
  end

  test "rejects a config whose diff IDs do not correspond to manifest layers" do
    config_body =
      image_config(%{
        "rootfs" => %{"type" => "layers", "diff_ids" => []},
        "history" => []
      })

    config_digest = Digest.compute(config_body)
    manifest_body = image_manifest(config_digest, byte_size(config_body))

    transport = RegistryTestTransport.image(manifest_body, config_body)

    assert {:error,
            %Error{
              stage: :config_decode,
              code: :invalid_config,
              details: %{layers: 2, diff_ids: 0}
            }} =
             Regc.inspect_image("registry.example.com/team/app:latest",
               transport: transport
             )
  end

  test "accepts history independently of the rootfs diff ID count" do
    config_body =
      image_config(%{
        "history" => [
          %{"created_by" => "only one non-empty layer"}
        ]
      })

    config_digest = Digest.compute(config_body)
    manifest_body = image_manifest(config_digest, byte_size(config_body))

    transport = RegistryTestTransport.image(manifest_body, config_body)

    assert {:ok, image} =
             Regc.inspect_image("registry.example.com/team/app:latest",
               transport: transport
             )

    assert length(image.config.history) == 1
    assert length(image.config.rootfs_diff_ids) == 2
  end

  test "rejects inline config data above the configured limit" do
    config_body = image_config()

    manifest_body =
      image_manifest(Digest.compute(config_body), byte_size(config_body), %{
        "data" => Base.encode64(config_body)
      })

    transport =
      TestTransport.returning({:ok, %Response{status: 200, headers: %{}, body: manifest_body}})

    assert {:error,
            %Error{
              stage: :config_verify,
              code: :config_too_large,
              details: %{limit: 1}
            }} =
             Regc.inspect_image("registry.example.com/team/app:latest",
               max_config_bytes: 1,
               transport: transport
             )
  end
end

defmodule Regc.Oci.Client.IndexPolicyIntegrationTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.{Digest, Error}
  alias Regc.Oci.Transport.Response

  import Regc.TestFixtures

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @oci_index "application/vnd.oci.image.index.v1+json"
  @docker_index "application/vnd.docker.distribution.manifest.list.v2+json"
  @docker_manifest "application/vnd.docker.distribution.manifest.v2+json"

  test "rejects invalid index traversal limits before fetching a manifest" do
    transport = fn _request -> flunk("transport should not be called") end

    assert {:error,
            %Error{
              stage: :manifest_resolve,
              code: :invalid_option,
              message: "max_index_depth must be a non-negative integer"
            }} =
             Regc.check_image("registry.example.com/team/app:latest",
               max_index_depth: "unbounded",
               transport: transport
             )

    assert {:error, %Error{code: :invalid_option}} =
             Regc.check_image("registry.example.com/team/app:latest",
               max_index_manifests: -1,
               transport: transport
             )
  end

  test "limits nested manifest fetches during platform resolution" do
    child_body = image_manifest()
    child_digest = Digest.compute(child_body)
    root_body = image_index(child_digest, byte_size(child_body))
    test_process = self()

    transport = fn request ->
      send(test_process, {:budget_url, request.url})
      {:ok, %Response{status: 200, headers: %{}, body: root_body}}
    end

    assert {:error,
            %Error{
              stage: :manifest_resolve,
              code: :index_manifest_limit_exceeded
            }} =
             Regc.check_image("registry.example.com/team/app:latest",
               platform: "linux/amd64",
               max_index_manifests: 0,
               transport: transport
             )

    assert_received {:budget_url, "https://registry.example.com/v2/team/app/manifests/latest"}

    refute_received {:budget_url, _child_url}
  end

  test "deduplicates platform-neutral nested indexes and prefers inline data" do
    nested_body =
      JSON.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => @oci_index,
        "manifests" => []
      })

    nested_digest = Digest.compute(nested_body)

    descriptor = %{
      "mediaType" => @oci_index,
      "digest" => nested_digest,
      "size" => byte_size(nested_body)
    }

    inline_descriptor = Map.put(descriptor, "data", Base.encode64(nested_body))

    root_body =
      JSON.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => @oci_index,
        "manifests" => [descriptor, inline_descriptor]
      })

    test_process = self()

    transport = fn request ->
      if String.ends_with?(request.url, "/manifests/latest") do
        {:ok, %Response{status: 200, headers: %{}, body: root_body}}
      else
        send(test_process, :nested_fetch)
        {:ok, %Response{status: 200, headers: %{}, body: nested_body}}
      end
    end

    assert {:error, %Error{code: :platform_not_found}} =
             Regc.check_image("registry.example.com/team/app:latest",
               platform: "linux/amd64",
               transport: transport
             )

    refute_received :nested_fetch
  end

  test "rejects malformed index platform metadata" do
    child_body = image_manifest()

    root_body =
      JSON.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => @oci_index,
        "manifests" => [
          %{
            "mediaType" => @oci_manifest,
            "digest" => Digest.compute(child_body),
            "size" => byte_size(child_body),
            "platform" => %{"os" => 123, "architecture" => "amd64"}
          }
        ]
      })

    transport = fn _request ->
      {:ok, %Response{status: 200, headers: %{}, body: root_body}}
    end

    assert {:error,
            %Error{
              stage: :manifest_validate,
              code: :invalid_manifest,
              details: %{reason: :invalid_platform}
            }} =
             Regc.check_image("registry.example.com/team/app:latest",
               transport: transport
             )
  end

  test "requires platform metadata in Docker manifest lists" do
    child_body = image_manifest()

    root_body =
      JSON.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => @docker_index,
        "manifests" => [
          %{
            "mediaType" => @docker_manifest,
            "digest" => Digest.compute(child_body),
            "size" => byte_size(child_body)
          }
        ]
      })

    assert {:error,
            %Error{
              stage: :manifest_validate,
              code: :invalid_manifest,
              details: %{field: {:manifests, 0}, reason: :invalid_platform}
            }} =
             Regc.check_image("registry.example.com/team/app:latest",
               transport: fn _request ->
                 {:ok, %Response{status: 200, headers: %{}, body: root_body}}
               end
             )
  end
end

defmodule Regc.Oci.Descriptor.AnnotationsIntegrationTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.Error
  alias Regc.Oci.Transport.Response

  import Regc.TestFixtures

  test "rejects non-string descriptor annotations" do
    manifest_body =
      image_manifest(sha256("c"), 123, %{
        "annotations" => %{"example.invalid" => 123}
      })

    transport = fn _request ->
      {:ok, %Response{status: 200, headers: %{}, body: manifest_body}}
    end

    assert {:error,
            %Error{
              stage: :manifest_validate,
              code: :invalid_manifest,
              details: %{reason: :invalid_annotations}
            }} =
             Regc.check_image("registry.example.com/team/app:latest",
               transport: transport
             )
  end
end
