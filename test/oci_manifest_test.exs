defmodule Regc.Oci.ManifestTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.{Descriptor, Digest, Error, Manifest, Options, Reference}
  alias Regc.Oci.Transport.Response

  import Regc.TestFixtures

  @oci_config "application/vnd.oci.image.config.v1+json"
  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @oci_artifact "application/vnd.oci.artifact.manifest.v1+json"

  test "rejects malformed inline descriptor data without raising" do
    manifest_body =
      image_manifest(sha256("c"), 123, %{
        "data" => 123
      })

    transport = fn _request ->
      {:ok,
       %Response{
         status: 200,
         headers: %{"content-type" => @oci_manifest},
         body: manifest_body
       }}
    end

    assert {:error,
            %Error{
              stage: :manifest_validate,
              code: :invalid_manifest,
              details: %{reason: :invalid_data}
            }} =
             Regc.inspect_image("registry.example.com/team/app:latest",
               platform: "linux/amd64",
               transport: transport
             )
  end

  test "verifies embedded descriptor data encoding, size, and digest" do
    bytes = "embedded config"

    cases = [
      {sha256("c"), byte_size(bytes), "%%%", :invalid_data},
      {Digest.compute(bytes), byte_size(bytes) + 1, Base.encode64(bytes), :data_size_mismatch},
      {sha256("f"), byte_size(bytes), Base.encode64(bytes), :data_digest_mismatch}
    ]

    for {digest, size, data, reason} <- cases do
      manifest_body =
        image_manifest(digest, size, %{
          "data" => data
        })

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

  test "bounds embedded descriptor data before decoding it" do
    descriptor = %{
      "mediaType" => @oci_config,
      "digest" => sha256("c"),
      "size" => 2,
      "data" => String.duplicate("%", 1_024)
    }

    assert {:error, :data_too_large} =
             Descriptor.from_map(descriptor, max_data_bytes: 1)
  end

  test "rejects token characters outside restricted media-type names" do
    for media_type <- [
          "application/vnd.example~metadata+json",
          "application/vnd.example|metadata+json",
          "application/vnd.example`metadata+json",
          "application/vnd.example%metadata+json",
          "application/vnd.example'metadata+json",
          "application/vnd.example*metadata+json"
        ] do
      refute Descriptor.media_type_valid?(media_type)
    end
  end

  test "validates limits in directly constructed option structs" do
    {:ok, reference} = Reference.parse("registry.example.com/team/app:latest")

    for option <- [:max_manifest_bytes, :max_config_bytes] do
      options = struct!(Options, [{option, -1}])

      assert {:error,
              %Error{
                stage: :manifest_fetch,
                code: :invalid_option,
                cause: {:invalid_option, ^option}
              }} = Manifest.fetch(reference, options)
    end
  end

  test "decodes OCI artifact manifests with blobs and a subject" do
    blob = descriptor_for("sbom", "application/vnd.example.sbom")
    subject = descriptor_for("subject", @oci_manifest)

    body =
      JSON.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => @oci_artifact,
        "artifactType" => "application/vnd.example.sbom",
        "blobs" => [blob],
        "subject" => subject,
        "annotations" => %{"org.example.kind" => "test"}
      })

    {:ok, reference} = Reference.parse("registry.example.com/team/app:artifact")

    assert {:ok, manifest} =
             Manifest.fetch(
               reference,
               transport: fn _request ->
                 {:ok,
                  %Response{
                    status: 200,
                    headers: %{"content-type" => @oci_artifact},
                    body: body
                  }}
               end
             )

    assert manifest.kind == :artifact
    assert manifest.artifact_type == "application/vnd.example.sbom"
    assert [decoded_blob] = manifest.blobs
    assert decoded_blob.digest == blob["digest"]
    assert manifest.subject.digest == subject["digest"]
  end

  test "preserves OCI subject relationships on image manifests" do
    config = descriptor_for("config", @oci_config)
    subject = descriptor_for("subject", @oci_manifest)

    body =
      JSON.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => @oci_manifest,
        "artifactType" => "application/vnd.example.attestation",
        "config" => config,
        "layers" => [],
        "subject" => subject
      })

    {:ok, reference} =
      Reference.parse("registry.example.com/team/app:attestation")

    assert {:ok, manifest} =
             Manifest.fetch(
               reference,
               transport: fn _request ->
                 {:ok,
                  %Response{
                    status: 200,
                    headers: %{"content-type" => @oci_manifest},
                    body: body
                  }}
               end
             )

    assert manifest.kind == :image
    assert manifest.artifact_type == "application/vnd.example.attestation"
    assert manifest.subject.digest == subject["digest"]
  end
end
