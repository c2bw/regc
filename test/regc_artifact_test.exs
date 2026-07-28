defmodule Regc.ArtifactTest do
  use ExUnit.Case, async: true

  alias Regc.{Artifact, Blob, Client, Image, Manifest, Referrer, Tag}
  alias Regc.OCILayout.Reference
  alias Regc.Oci.{Descriptor, Digest}

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @config_media_type "application/vnd.oci.image.config.v1+json"

  test "pushes, streams, discovers, and recursively copies OCI artifacts" do
    source_root = layout_path("source")
    target_root = layout_path("target")

    on_exit(fn ->
      File.rm_rf!(source_root)
      File.rm_rf!(target_root)
    end)

    client = Client.new()
    source_image = Reference.format(source_root, "image")
    target_image = Reference.format(target_root, "image")

    assert {:ok, config} =
             Blob.put(client, source_image, "{}", media_type: @config_media_type)

    image_document = %{
      "schemaVersion" => 2,
      "mediaType" => @oci_manifest,
      "config" => descriptor_document(config),
      "layers" => []
    }

    assert {:ok, subject_metadata} =
             Manifest.put(client, source_image, image_document)

    source_artifact = Reference.format(source_root, "sbom")

    assert {:ok, artifact_metadata} =
             Artifact.push(
               client,
               source_artifact,
               [
                 {"application/spdx+json", ~s({"spdxVersion":"SPDX-2.3"})},
                 %{
                   media_type: "application/vnd.example.attestation",
                   source: {:stream, ["attestation"]},
                   annotations: %{"org.example.name" => "provenance"}
                 }
               ],
               artifact_type: "application/vnd.example.sbom",
               subject: source_image,
               annotations: %{"org.opencontainers.artifact.description" => "test SBOM"}
             )

    source_subject =
      Reference.format(source_root, {:digest, subject_metadata.digest})

    assert {:ok, [source_referrer]} =
             Referrer.list(client, source_subject, artifact_type: "application/vnd.example.sbom")

    assert source_referrer.digest == artifact_metadata.digest
    assert source_referrer.artifact_type == "application/vnd.example.sbom"

    digest_tag = String.replace(subject_metadata.digest, ":", "-", global: false) <> ".sbom"

    assert :ok =
             Image.retag(
               client,
               source_artifact,
               Reference.format(source_root, digest_tag)
             )

    assert {:ok, pulled} = Artifact.pull(client, source_artifact)
    assert pulled.manifest.subject.digest == subject_metadata.digest
    assert length(pulled.blobs) == 2

    assert Enum.map(pulled.blobs, fn content ->
             content.reader |> Enum.to_list() |> IO.iodata_to_binary()
           end) == [
             ~s({"spdxVersion":"SPDX-2.3"}),
             "attestation"
           ]

    assert :ok = Artifact.close(pulled)

    assert :ok =
             Image.copy(client, source_image, target_image,
               include_referrers: true,
               include_digest_tags: true,
               concurrency: 2
             )

    assert {:ok, target_subject_metadata} = Manifest.head(client, target_image)
    assert target_subject_metadata.digest == subject_metadata.digest

    target_subject =
      Reference.format(target_root, {:digest, target_subject_metadata.digest})

    assert {:ok, [target_referrer]} =
             Referrer.list(client, target_subject, artifact_type: "application/vnd.example.sbom")

    assert target_referrer.digest == artifact_metadata.digest

    assert {:ok, target_tags} = Tag.list(client, target_image)
    assert digest_tag in target_tags

    target_artifact =
      Reference.format(target_root, {:digest, target_referrer.digest})

    assert {:ok, copied} = Artifact.pull(client, target_artifact)
    assert copied.manifest.subject.digest == target_subject_metadata.digest

    assert Enum.map(copied.blobs, fn content ->
             content.reader |> Enum.to_list() |> IO.iodata_to_binary()
           end) == [
             ~s({"spdxVersion":"SPDX-2.3"}),
             "attestation"
           ]

    assert :ok = Artifact.close(copied)
  end

  test "rejects invalid artifact types without writing a layout" do
    root = layout_path("invalid")
    on_exit(fn -> File.rm_rf!(root) end)

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Artifact.push(
               Client.new(),
               Reference.format(root, "artifact"),
               [],
               artifact_type: "not a media type"
             )

    refute File.exists?(root)
  end

  test "validates artifact options and supports descriptor subject forms" do
    root = layout_path("validation")
    target_root = layout_path("copy")

    on_exit(fn ->
      File.rm_rf!(root)
      File.rm_rf!(target_root)
    end)

    client = Client.new()
    artifact = Reference.format(root, "artifact")
    artifact_type = "application/vnd.example.artifact"

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Artifact.push(client, artifact, [])

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Artifact.push(client, artifact, [], [:not_keyword])

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Artifact.push(client, artifact, :not_a_list, [])

    for invalid_options <- [
          [artifact_type: artifact_type, annotations: %{"name" => 1}],
          [artifact_type: artifact_type, blob_options: :invalid],
          [artifact_type: artifact_type, manifest_options: [:not_keyword]]
        ] do
      assert {:error, %Regc.Error{code: :invalid_option}} =
               Artifact.push(client, artifact, [], invalid_options)
    end

    for invalid_blob <- [
          {"not a media type", "payload"},
          {"application/octet-stream", "payload", %{"name" => 1}},
          %{
            media_type: "application/octet-stream",
            source: "payload",
            descriptor: :invalid
          },
          :invalid
        ] do
      assert {:error, %Regc.Error{code: :invalid_blob}} =
               Artifact.push(
                 client,
                 artifact,
                 [invalid_blob],
                 artifact_type: artifact_type
               )
    end

    assert {:error, %Regc.Error{}} =
             Artifact.push(
               client,
               artifact,
               [{"application/octet-stream", :invalid_source}],
               artifact_type: artifact_type
             )

    for invalid_subject <- [
          :invalid,
          %{"mediaType" => "application/octet-stream"}
        ] do
      assert {:error, %Regc.Error{code: :invalid_subject}} =
               Artifact.push(
                 client,
                 artifact,
                 [],
                 artifact_type: artifact_type,
                 subject: invalid_subject
               )
    end

    assert {:error, %Regc.Error{code: :manifest_not_found}} =
             Artifact.push(
               client,
               artifact,
               [],
               artifact_type: artifact_type,
               subject: Reference.format(root, "missing")
             )

    payload = "payload"

    expected = %Descriptor{
      media_type: "application/octet-stream",
      digest: Digest.compute(payload),
      size: byte_size(payload)
    }

    assert {:ok, _metadata} =
             Artifact.push(
               client,
               artifact,
               [
                 %{
                   media_type: expected.media_type,
                   source: payload,
                   descriptor: expected
                 }
               ],
               artifact_type: artifact_type
             )

    assert {:ok, manifest} = Manifest.get(client, artifact)
    assert manifest.subject == nil

    assert {:ok, metadata_only} =
             Artifact.pull(client, artifact, fetch_blobs: false)

    assert metadata_only.blobs == []
    assert :ok = Artifact.close(metadata_only)

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Artifact.pull(client, artifact, [:not_keyword])

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Artifact.pull(client, artifact, :not_a_list)

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Artifact.pull(client, artifact, fetch_blobs: :invalid)

    assert {:ok, _metadata} =
             Artifact.push(
               client,
               Reference.format(root, "descriptor-subject"),
               [],
               artifact_type: artifact_type,
               subject: manifest.descriptor
             )

    assert {:ok, _metadata} =
             Artifact.push(
               client,
               Reference.format(root, "manifest-subject"),
               [],
               artifact_type: artifact_type,
               subject: manifest
             )

    assert {:ok, _metadata} =
             Artifact.push(
               client,
               Reference.format(root, "map-subject"),
               [],
               artifact_type: artifact_type,
               subject: descriptor_document(manifest.descriptor)
             )

    copied = Reference.format(target_root, "copied")
    assert :ok = Artifact.copy(client, artifact, copied)
    assert {:ok, copied_artifact} = Artifact.pull(client, copied, fetch_blobs: false)
    assert copied_artifact.manifest.artifact_type == artifact_type
  end

  test "rejects non-artifacts and closes already opened blobs after pull failure" do
    root = layout_path("pull-errors")
    on_exit(fn -> File.rm_rf!(root) end)

    client = Client.new()
    image = Reference.format(root, "image")

    assert {:ok, config} =
             Blob.put(client, image, "{}", media_type: @config_media_type)

    assert {:ok, _metadata} =
             Manifest.put(client, image, %{
               "schemaVersion" => 2,
               "mediaType" => @oci_manifest,
               "config" => descriptor_document(config),
               "layers" => []
             })

    assert {:error, %Regc.Error{code: :not_an_artifact}} =
             Artifact.pull(client, image)

    first_payload = "first"

    assert {:ok, first} =
             Blob.put(
               client,
               image,
               first_payload,
               media_type: "application/octet-stream"
             )

    missing_payload = "missing"

    missing = %Descriptor{
      media_type: "application/octet-stream",
      digest: Digest.compute(missing_payload),
      size: byte_size(missing_payload)
    }

    partial = Reference.format(root, "partial")

    assert {:ok, _metadata} =
             Manifest.put(client, partial, %{
               "schemaVersion" => 2,
               "mediaType" => "application/vnd.oci.artifact.manifest.v1+json",
               "artifactType" => "application/vnd.example.partial",
               "blobs" => [
                 descriptor_document(first),
                 descriptor_document(missing)
               ]
             })

    assert {:error, %Regc.Error{code: :blob_not_found}} =
             Artifact.pull(client, partial)
  end

  defp descriptor_document(descriptor) do
    %{
      "mediaType" => descriptor.media_type,
      "digest" => descriptor.digest,
      "size" => descriptor.size
    }
  end

  defp layout_path(suffix) do
    unique = System.unique_integer([:positive, :monotonic])
    Path.join(System.tmp_dir!(), "regc-artifact-#{suffix}-#{unique}")
  end
end
