defmodule Regc.Mutate.PersistenceTest do
  use ExUnit.Case, async: true

  alias Regc.{Blob, Client, Manifest}
  alias Regc.Mutate
  alias Regc.Mutate.Config
  alias Regc.OCILayout.Reference
  alias Regc.Oci.Digest

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @oci_config "application/vnd.oci.image.config.v1+json"
  @oci_layer "application/vnd.oci.image.layer.v1.tar+gzip"

  test "materializes mutation output only when its blobs and manifest are explicitly written" do
    root = layout_path()
    on_exit(fn -> File.rm_rf!(root) end)

    client = Client.new()
    source = Reference.format(root, "source")
    target = Reference.format(root, "mutated")

    layer_body = "compressed-application-layer"

    assert {:ok, layer_descriptor} =
             Blob.put(client, source, layer_body, media_type: @oci_layer)

    config = %{
      "created" => "2024-01-01T00:00:00Z",
      "architecture" => "amd64",
      "os" => "linux",
      "config" => %{},
      "rootfs" => %{
        "type" => "layers",
        "diff_ids" => [Digest.compute("uncompressed-application-layer")]
      },
      "history" => [
        %{
          "created" => "2024-01-01T00:00:00Z",
          "created_by" => "COPY application /application"
        }
      ]
    }

    config_raw = JSON.encode!(config)

    assert {:ok, config_descriptor} =
             Blob.put(client, source, config_raw, media_type: @oci_config)

    source_document = %{
      "schemaVersion" => 2,
      "mediaType" => @oci_manifest,
      "config" => descriptor_document(config_descriptor),
      "layers" => [descriptor_document(layer_descriptor)]
    }

    assert {:ok, _metadata} = Manifest.put(client, source, source_document)
    assert {:ok, source_manifest} = Manifest.get(client, source)
    assert {:ok, config_reader} = Blob.get(client, source, source_manifest.config)

    fetched_config =
      config_reader
      |> Enum.to_list()
      |> IO.iodata_to_binary()

    assert {:ok, mutation} = Mutate.new(source_manifest, fetched_config)

    assert {:ok, mutation} =
             Config.put_label(mutation, "org.example.release", "stable")

    assert {:ok, result} = Mutate.finalize(mutation)
    assert result.changed?

    assert {:error, %Regc.Error{}} = Manifest.get(client, target)

    assert {:ok, persisted_config} =
             Blob.put(
               client,
               target,
               result.config_raw,
               descriptor: result.config_descriptor
             )

    assert persisted_config == result.config_descriptor

    assert {:ok, persisted_manifest} =
             Manifest.put(
               client,
               target,
               result.manifest_raw,
               media_type: result.manifest_descriptor.media_type
             )

    assert persisted_manifest.digest == result.manifest_descriptor.digest

    assert {:ok, target_manifest} = Manifest.get(client, target)
    assert target_manifest.descriptor.digest == result.manifest_descriptor.digest
    assert target_manifest.config.digest == result.config_descriptor.digest

    assert {:ok, target_config_reader} =
             Blob.get(client, target, target_manifest.config)

    target_config =
      target_config_reader
      |> Enum.to_list()
      |> IO.iodata_to_binary()
      |> JSON.decode!()

    assert target_config["config"]["Labels"]["org.example.release"] == "stable"

    assert {:ok, unchanged_source} = Manifest.get(client, source)
    assert unchanged_source.document == source_document
  end

  defp descriptor_document(descriptor) do
    %{
      "mediaType" => descriptor.media_type,
      "digest" => descriptor.digest,
      "size" => descriptor.size
    }
  end

  defp layout_path do
    unique = System.unique_integer([:positive, :monotonic])
    Path.join(System.tmp_dir!(), "regc-mutate-layout-#{unique}")
  end
end
