defmodule Regc.Mutate.ManifestTest do
  use ExUnit.Case, async: true

  alias Regc.Mutate
  alias Regc.Mutate.Manifest
  alias Regc.Oci.{Descriptor, Digest}

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @oci_index "application/vnd.oci.image.index.v1+json"
  @oci_config "application/vnd.oci.image.config.v1+json"
  @oci_layer "application/vnd.oci.image.layer.v1.tar+gzip"
  @docker_manifest "application/vnd.docker.distribution.manifest.v2+json"
  @docker_index "application/vnd.docker.distribution.manifest.list.v2+json"
  @docker_config "application/vnd.docker.container.image.v1+json"
  @docker_layer "application/vnd.docker.image.rootfs.diff.tar.gzip"

  test "preserves exact bytes when no mutation is requested" do
    fixture = image_fixture()

    assert {:ok, mutation} =
             Mutate.new(fixture.manifest_raw, fixture.config_raw)

    assert {:ok, result} = Mutate.finalize(mutation)
    refute result.changed?
    assert result.changes == []
    assert result.manifest_raw == fixture.manifest_raw
    assert result.config_raw == fixture.config_raw
    assert result.manifest_descriptor.digest == Digest.compute(fixture.manifest_raw)
    assert result.config_descriptor.digest == fixture.config_descriptor.digest
  end

  test "sets and removes annotations and records base image metadata" do
    fixture = image_fixture()

    assert {:ok, mutation} =
             Mutate.new(fixture.manifest_raw, fixture.config_raw)

    assert {:ok, mutation} =
             Manifest.put_annotation(
               mutation,
               "org.example.release",
               "stable"
             )

    assert {:ok, unchanged} =
             Manifest.put_annotation(
               mutation,
               "org.example.release",
               "stable"
             )

    assert unchanged.changes == mutation.changes

    base_digest = Digest.compute("base")

    assert {:ok, mutation} =
             Manifest.put_base(
               unchanged,
               "registry.example/base:latest",
               base_digest
             )

    assert {:ok, mutation} =
             Manifest.delete_annotation(
               mutation,
               "org.example.release"
             )

    assert {:ok, result} = Mutate.finalize(mutation)
    assert result.changed?
    assert result.config_raw == fixture.config_raw
    refute Map.has_key?(result.manifest["annotations"], "org.example.release")

    assert result.manifest["annotations"]["org.opencontainers.image.base.name"] ==
             "registry.example/base:latest"

    assert result.manifest["annotations"]["org.opencontainers.image.base.digest"] ==
             base_digest

    assert Enum.map(result.changes, & &1.operation) == [
             :manifest_annotation,
             :manifest_base,
             :manifest_annotation
           ]
  end

  test "converts OCI and Docker media types with an explicit loss guard" do
    fixture =
      image_fixture(manifest_annotations: %{"org.example.note" => "OCI only"})

    assert {:ok, mutation} =
             Mutate.new(fixture.manifest_raw, fixture.config_raw)

    assert {:error, %Regc.Error{code: :lossy_conversion}} =
             Manifest.convert_media_types(mutation, :docker)

    assert {:ok, mutation} =
             Manifest.convert_media_types(
               mutation,
               :docker,
               allow_lossy: true
             )

    assert {:ok, docker} = Mutate.finalize(mutation)
    assert docker.manifest["mediaType"] == @docker_manifest
    assert docker.manifest["config"]["mediaType"] == @docker_config
    assert hd(docker.manifest["layers"])["mediaType"] == @docker_layer
    refute Map.has_key?(docker.manifest, "annotations")
    assert docker.config_raw == fixture.config_raw

    assert {:ok, mutation} =
             Mutate.new(docker.manifest_raw, docker.config_raw)

    assert {:ok, mutation} =
             Manifest.convert_media_types(mutation, :oci)

    assert {:ok, oci} = Mutate.finalize(mutation)
    assert oci.manifest["mediaType"] == @oci_manifest
    assert oci.manifest["config"]["mediaType"] == @oci_config
    assert hd(oci.manifest["layers"])["mediaType"] == @oci_layer
  end

  test "recomputes materialized descriptors with a selected digest algorithm" do
    fixture = image_fixture()

    assert {:ok, mutation} =
             Mutate.new(fixture.manifest_raw, fixture.config_raw)

    assert {:ok, result} =
             Mutate.finalize(mutation, digest_algorithm: :sha512)

    assert result.changed?
    assert String.starts_with?(result.config_descriptor.digest, "sha512:")
    assert String.starts_with?(result.manifest_descriptor.digest, "sha512:")

    assert result.manifest["config"]["digest"] ==
             result.config_descriptor.digest

    assert result.manifest["config"]["size"] ==
             byte_size(result.config_raw)

    assert List.last(result.changes) == %{
             operation: :digest_algorithm,
             details: %{algorithm: :sha512}
           }
  end

  test "mutates index annotations and requires converted child descriptors" do
    child = image_fixture()

    assert {:ok, child_mutation} =
             Mutate.new(child.manifest_raw, child.config_raw)

    child_descriptor = child_mutation.manifest_descriptor

    index = %{
      "schemaVersion" => 2,
      "mediaType" => @oci_index,
      "manifests" => [
        %{
          "mediaType" => child_descriptor.media_type,
          "digest" => child_descriptor.digest,
          "size" => child_descriptor.size,
          "platform" => %{
            "os" => "linux",
            "architecture" => "amd64"
          }
        }
      ]
    }

    assert {:ok, index_mutation} = Mutate.new(index)

    assert {:ok, annotated} =
             Manifest.put_annotation(
               index_mutation,
               "org.example.index",
               "value"
             )

    assert {:ok, annotated_result} = Mutate.finalize(annotated)
    assert annotated_result.manifest["annotations"]["org.example.index"] == "value"

    assert {:error, %Regc.Error{code: :child_results_required}} =
             Manifest.convert_media_types(index_mutation, :docker)

    assert {:ok, child_mutation} =
             Manifest.convert_media_types(child_mutation, :docker)

    assert {:ok, child_result} = Mutate.finalize(child_mutation)

    assert {:ok, index_mutation} =
             Manifest.convert_media_types(
               index_mutation,
               :docker,
               child_descriptors: %{
                 child_descriptor.digest => child_result
               }
             )

    assert {:ok, index_result} = Mutate.finalize(index_mutation)
    assert index_result.manifest["mediaType"] == @docker_index

    assert [converted_child] = index_result.manifest["manifests"]
    assert converted_child["mediaType"] == @docker_manifest
    assert converted_child["digest"] == child_result.manifest_descriptor.digest
    assert converted_child["size"] == child_result.manifest_descriptor.size
    assert converted_child["platform"]["architecture"] == "amd64"
  end

  test "rejects config bytes that do not match the manifest descriptor" do
    fixture = image_fixture()

    assert {:error, %Regc.Error{code: :size_mismatch}} =
             Mutate.new(fixture.manifest_raw, fixture.config_raw <> " ")

    wrong_descriptor = %Descriptor{
      media_type: @oci_manifest,
      digest: Digest.compute("wrong"),
      size: byte_size(fixture.manifest_raw)
    }

    assert {:error, %Regc.Error{code: :digest_mismatch}} =
             Mutate.new(
               fixture.manifest_raw,
               fixture.config_raw,
               manifest_descriptor: wrong_descriptor
             )
  end

  test "accepts decoded manifest and config values with strict descriptor checks" do
    fixture = image_fixture()

    manifest_descriptor = %Descriptor{
      media_type: @oci_manifest,
      digest: Digest.compute(fixture.manifest_raw),
      size: byte_size(fixture.manifest_raw)
    }

    decoded = %Regc.Oci.Manifest{
      kind: :image,
      descriptor: manifest_descriptor,
      raw: fixture.manifest_raw,
      document: fixture.manifest,
      reference: mutation_reference()
    }

    config = %Regc.Oci.Image.Config{raw: fixture.config}

    assert {:ok, mutation} = Mutate.new(decoded, config)
    assert mutation.manifest_raw == fixture.manifest_raw
    assert mutation.config_raw == fixture.config_raw

    assert {:ok, verified} =
             Mutate.new(
               decoded,
               fixture.config_raw,
               manifest_descriptor: manifest_descriptor
             )

    assert verified.manifest_descriptor == manifest_descriptor

    assert {:error, %Regc.Error{code: :media_type_mismatch}} =
             Mutate.new(decoded, fixture.config_raw, media_type: @docker_manifest)
  end

  test "validates mutation inputs and options without raising" do
    fixture = image_fixture()

    assert {:ok, mutation} =
             Mutate.new(fixture.manifest_raw, fixture.config_raw)

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Mutate.new(fixture.manifest_raw, fixture.config_raw, [:not_keyword])

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Mutate.new(fixture.manifest_raw, fixture.config_raw, :not_a_list)

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Mutate.new(fixture.manifest_raw, fixture.config_raw, unknown: true)

    assert {:error, %Regc.Error{code: :invalid_manifest}} =
             Mutate.new(:not_a_manifest)

    assert {:error, %Regc.Error{code: :invalid_config}} =
             Mutate.new(fixture.manifest_raw, :not_a_config)

    assert {:error, %Regc.Error{code: :unsupported_media_type}} =
             fixture.manifest
             |> Map.delete("mediaType")
             |> JSON.encode!()
             |> Mutate.new(fixture.config_raw)

    manifest_without_media_type =
      fixture.manifest
      |> Map.delete("mediaType")
      |> JSON.encode!()

    assert {:ok, _mutation} =
             Mutate.new(
               manifest_without_media_type,
               fixture.config_raw,
               media_type: @oci_manifest
             )

    assert {:error, %Regc.Error{code: :media_type_mismatch}} =
             Mutate.new(fixture.manifest_raw, fixture.config_raw, media_type: @docker_manifest)

    assert {:error, %Regc.Error{code: :media_type_mismatch}} =
             Mutate.new(fixture.manifest_raw, fixture.config_raw,
               config_media_type: @docker_config
             )

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Mutate.finalize(mutation, [:not_keyword])

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Mutate.finalize(mutation, :not_a_list)

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Mutate.finalize(mutation, unknown: true)

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Mutate.finalize(mutation, digest_algorithm: :md5)

    assert {:error, %Regc.Error{code: :invalid_mutation}} =
             Mutate.finalize(:not_a_mutation)
  end

  defp image_fixture(opts \\ []) do
    layer = "compressed-layer"
    diff_id = Digest.compute("uncompressed-layer")

    config = %{
      "created" => "2024-01-02T03:04:05Z",
      "architecture" => "amd64",
      "os" => "linux",
      "config" => %{},
      "rootfs" => %{
        "type" => "layers",
        "diff_ids" => [diff_id]
      },
      "history" => [
        %{
          "created" => "2024-01-02T03:04:05Z",
          "created_by" => "COPY layer /layer"
        }
      ]
    }

    config_raw = JSON.encode!(config)

    config_descriptor = %{
      "mediaType" => @oci_config,
      "digest" => Digest.compute(config_raw),
      "size" => byte_size(config_raw)
    }

    manifest =
      %{
        "schemaVersion" => 2,
        "mediaType" => @oci_manifest,
        "config" => config_descriptor,
        "layers" => [
          %{
            "mediaType" => @oci_layer,
            "digest" => Digest.compute(layer),
            "size" => byte_size(layer)
          }
        ]
      }
      |> put_optional(
        "annotations",
        Keyword.get(opts, :manifest_annotations)
      )

    %{
      manifest: manifest,
      manifest_raw: JSON.encode!(manifest),
      config: config,
      config_raw: config_raw,
      config_descriptor: descriptor_struct(config_descriptor)
    }
  end

  defp descriptor_struct(document) do
    {:ok, descriptor} = Descriptor.from_map(document)
    descriptor
  end

  defp put_optional(document, _key, nil), do: document
  defp put_optional(document, key, value), do: Map.put(document, key, value)

  defp mutation_reference do
    %Regc.Oci.Reference{
      scheme: "https",
      registry: "mutate.test",
      repository: "fixture/image",
      tag: "latest",
      original: "mutate.test/fixture/image:latest"
    }
  end
end
