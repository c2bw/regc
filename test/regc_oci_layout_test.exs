defmodule Regc.OCILayoutTest do
  use ExUnit.Case, async: true

  alias Regc.{Blob, Client, Manifest, Page, Referrer, Tag}
  alias Regc.Backend.OCILayout
  alias Regc.Blob.Upload
  alias Regc.OCILayout.Reference
  alias Regc.Oci.{Descriptor, Digest}

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @oci_artifact "application/vnd.oci.artifact.manifest.v1+json"
  @config_media_type "application/vnd.oci.image.config.v1+json"
  @layer_media_type "application/vnd.oci.image.layer.v1.tar+gzip"

  test "parses local paths, tags, digests, and Windows drive letters" do
    assert {:ok, tagged} = Reference.parse("ocidir://D:/images/layout:release")
    assert tagged.scheme == "ocidir"
    assert tagged.tag == "release"
    assert tagged.digest == nil

    assert tagged.registry
           |> String.replace("\\", "/")
           |> String.downcase()
           |> String.ends_with?("d:/images/layout")

    digest = Digest.compute("manifest")

    assert {:ok, pinned} =
             Reference.parse("ocidir:///tmp/images/layout@#{digest}")

    assert pinned.tag == nil
    assert pinned.digest == digest
    assert String.ends_with?(String.replace(pinned.registry, "\\", "/"), "/tmp/images/layout")

    special_path = Path.join(System.tmp_dir!(), "layout @ 100%")
    assert {:ok, special} = special_path |> Reference.format("tag") |> Reference.parse()
    assert special.registry == Path.expand(special_path)
  end

  test "round trips blobs and manifests and updates tags without buffering readers" do
    root = layout_path()
    on_exit(fn -> File.rm_rf!(root) end)

    client = Client.new()
    tagged = Reference.format(root, "latest")

    config_body = ~s({"architecture":"amd64","os":"linux"})
    layer_body = String.duplicate("layer-", 20_000)

    assert {:ok, config} =
             Blob.put(client, tagged, config_body, media_type: @config_media_type)

    assert {:ok, layer} =
             Blob.put(
               client,
               tagged,
               {:stream, Stream.map(chunk(layer_body, 8_192), & &1)},
               media_type: @layer_media_type
             )

    manifest = %{
      "schemaVersion" => 2,
      "mediaType" => @oci_manifest,
      "config" => descriptor_document(config),
      "layers" => [descriptor_document(layer)]
    }

    assert {:ok, metadata} = Manifest.put(client, tagged, manifest)
    assert metadata.verified_body?

    assert File.regular?(Path.join(root, "oci-layout"))
    assert File.regular?(Path.join(root, "index.json"))

    assert {:ok, decoded} = Manifest.get(client, tagged)
    assert decoded.kind == :image
    assert decoded.descriptor.digest == metadata.digest
    assert decoded.config.digest == config.digest
    assert [decoded_layer] = decoded.layers
    assert decoded_layer.digest == layer.digest

    assert {:ok, head} = Manifest.head(client, tagged)
    assert head.digest == metadata.digest
    refute head.verified_body?

    assert {:ok, ["latest"]} = Tag.list(client, tagged)

    assert {:ok, reader} = Blob.get(client, tagged, layer)
    assert reader.metadata.size == byte_size(layer_body)
    assert reader |> Enum.to_list() |> IO.iodata_to_binary() == layer_body

    assert :ok = Tag.delete(client, tagged)
    assert {:ok, []} = Tag.list(client, tagged)

    pinned = Reference.format(root, {:digest, metadata.digest})
    assert {:ok, by_digest} = Manifest.get(client, pinned)
    assert by_digest.raw == decoded.raw

    assert :ok = Manifest.delete(client, pinned)

    assert {:error, %Regc.Error{code: :blob_not_found}} =
             Manifest.get(client, pinned)
  end

  test "discovers OCI artifact manifests that refer to a local subject" do
    root = layout_path()
    on_exit(fn -> File.rm_rf!(root) end)

    client = Client.new()
    image_ref = Reference.format(root, "image")

    assert {:ok, config} =
             Blob.put(client, image_ref, "{}", media_type: @config_media_type)

    image = %{
      "schemaVersion" => 2,
      "mediaType" => @oci_manifest,
      "config" => descriptor_document(config),
      "layers" => []
    }

    assert {:ok, image_metadata} = Manifest.put(client, image_ref, image)

    artifact_ref = Reference.format(root, "sbom")

    assert {:ok, sbom_blob} =
             Blob.put(
               client,
               artifact_ref,
               ~s({"spdxVersion":"SPDX-2.3"}),
               media_type: "application/spdx+json"
             )

    artifact = %{
      "schemaVersion" => 2,
      "mediaType" => @oci_artifact,
      "artifactType" => "application/spdx+json",
      "blobs" => [descriptor_document(sbom_blob)],
      "subject" => %{
        "mediaType" => @oci_manifest,
        "digest" => image_metadata.digest,
        "size" => image_metadata.size
      }
    }

    assert {:ok, artifact_metadata} =
             Manifest.put(client, artifact_ref, artifact)

    subject_ref = Reference.format(root, {:digest, image_metadata.digest})

    assert {:ok, [descriptor]} =
             Referrer.list(client, subject_ref, artifact_type: "application/spdx+json")

    assert descriptor.digest == artifact_metadata.digest
    assert descriptor.artifact_type == "application/spdx+json"

    assert {:ok, artifact_manifest} = Manifest.get(client, artifact_ref)
    assert artifact_manifest.kind == :artifact
    assert artifact_manifest.subject.digest == image_metadata.digest
    assert [blob] = artifact_manifest.blobs
    assert blob.digest == sbom_blob.digest
  end

  test "paginates local tag listings without dropping remaining entries" do
    root = layout_path()
    on_exit(fn -> File.rm_rf!(root) end)

    client = Client.new()
    reference = Reference.format(root, "alpha")

    assert {:ok, config} =
             Blob.put(client, reference, "{}", media_type: @config_media_type)

    image = %{
      "schemaVersion" => 2,
      "mediaType" => @oci_manifest,
      "config" => descriptor_document(config),
      "layers" => []
    }

    for tag <- ["alpha", "beta", "gamma"] do
      assert {:ok, _metadata} =
               Manifest.put(client, Reference.format(root, tag), image)
    end

    assert {:ok, %Page{items: ["alpha"]} = first} =
             Tag.list(client, reference, page_size: 1)

    assert {:ok, %Page{items: ["beta"]} = second} = Page.next(client, first)
    assert {:ok, %Page{items: ["gamma"]} = third} = Page.next(client, second)
    assert :done = Page.next(client, third)

    assert {:ok, ["alpha", "beta", "gamma"]} =
             Tag.list(client, reference, page_size: 1, all: true)
  end

  test "supports local blob primitives and reports unsupported session operations" do
    root = layout_path()
    on_exit(fn -> File.rm_rf!(root) end)

    client = Client.new()
    reference_string = Reference.format(root, "latest")
    {:ok, reference} = Reference.parse(reference_string)

    assert {:ok, descriptor} =
             Blob.put(client, reference, "local-blob", media_type: "application/octet-stream")

    assert :ok = Blob.mount(client, reference, reference, descriptor)

    assert {:error, %Regc.Error{code: :digest_required}} =
             Manifest.delete(client, reference)

    digest_reference =
      Reference.format(root, {:digest, descriptor.digest})

    assert {:error, %Regc.Error{code: :tag_required}} =
             Tag.delete(client, digest_reference)

    assert :ok = Blob.delete(client, reference, descriptor)

    assert {:error, %Regc.Error{code: :blob_not_found}} =
             Blob.head(client, reference, descriptor)

    inline_body = "inline"

    inline = %Descriptor{
      media_type: "application/octet-stream",
      digest: Digest.compute(inline_body),
      size: byte_size(inline_body),
      data: Base.encode64(inline_body)
    }

    assert {:ok, inline_metadata} = Blob.head(client, reference, inline)
    assert inline_metadata.size == byte_size(inline_body)
    assert {:ok, inline_reader} = Blob.get(client, reference, inline)
    assert Enum.to_list(inline_reader) == [inline_body]

    for options <- [
          [mode: :invalid],
          [chunk_size: 0],
          [mount: :invalid],
          [progress: :invalid]
        ] do
      assert {:error, %Regc.Error{code: :invalid_option}} =
               Blob.put(client, reference, "invalid", options)
    end

    assert {:ok, ping} = OCILayout.ping(client, reference, [])
    assert ping.status == 200

    assert {:error, %Regc.Error{code: :backend_unsupported}} =
             Upload.start(client, reference)

    upload = %Upload{
      repository: reference,
      endpoint: reference,
      location: "ocidir://unsupported-upload"
    }

    assert {:error, %Regc.Error{code: :backend_unsupported}} =
             Upload.status(client, upload)

    assert {:error, %Regc.Error{code: :backend_unsupported}} =
             Upload.chunk(client, upload, "chunk")

    assert {:error, %Regc.Error{code: :backend_unsupported}} =
             Upload.finalize(client, upload, descriptor.digest)

    assert {:error, %Regc.Error{code: :backend_unsupported}} =
             Upload.cancel(client, upload)

    assert {:error, %Regc.Error{code: :backend_unsupported}} =
             OCILayout.repository_list(client, host: reference_string)

    invalid_page = %Page{
      items: [],
      backend: OCILayout,
      operation: :tag_list,
      request_url: reference_string,
      next_url: "invalid",
      context: %{}
    }

    assert {:error, %Regc.Error{code: :invalid_next_link}} =
             OCILayout.page_next(client, invalid_page)
  end

  @tag :tmp_dir
  test "concurrent first writers preserve every tag", %{tmp_dir: root} do
    client = Client.new()

    index = %{
      "schemaVersion" => 2,
      "mediaType" => "application/vnd.oci.image.index.v1+json",
      "manifests" => []
    }

    tags = Enum.map(1..6, &"tag-#{&1}")

    tags
    |> Task.async_stream(fn tag -> Manifest.put(client, Reference.format(root, tag), index) end,
      max_concurrency: 6,
      timeout: 15_000
    )
    |> Enum.each(fn result -> assert {:ok, {:ok, _}} = result end)

    assert {:ok, ^tags} = Tag.list(client, Reference.format(root, "latest"))
  end

  @tag :tmp_dir
  test "oversized tag updates leave the original index readable", %{tmp_dir: root} do
    client = Client.new()

    index = %{
      "schemaVersion" => 2,
      "mediaType" => "application/vnd.oci.image.index.v1+json",
      "manifests" => []
    }

    assert {:ok, _} = Manifest.put(client, Reference.format(root, "first"), index)
    path = Path.join(root, "index.json")
    doc = path |> File.read!() |> JSON.decode!() |> Map.put("padding", "")
    limit = 16 * 1024 * 1024
    padding = String.duplicate("x", limit - byte_size(JSON.encode!(doc)))
    original = JSON.encode!(%{doc | "padding" => padding})
    File.write!(path, original)

    second = Reference.format(root, "second")

    assert {:error, %Regc.Error{code: :response_too_large, details: %{limit: ^limit}}} =
             Manifest.put(client, second, index)

    assert File.read!(path) == original
    assert {:ok, ["first"]} = Tag.list(client, second)
  end

  @tag :tmp_dir
  test "digest lookups report malformed layout entries as index errors", %{tmp_dir: root} do
    client = Client.new()

    index = %{
      "schemaVersion" => 2,
      "mediaType" => "application/vnd.oci.image.index.v1+json",
      "manifests" => []
    }

    assert {:ok, metadata} = Manifest.put(client, Reference.format(root, "first"), index)
    pinned = Reference.format(root, {:digest, metadata.digest})
    path = Path.join(root, "index.json")
    doc = JSON.decode!(File.read!(path))

    for entry <- [42, nil, %{"digest" => metadata.digest}] do
      File.write!(path, JSON.encode!(%{doc | "manifests" => [entry | doc["manifests"]]}))
      assert {:error, %Regc.Error{code: :invalid_index}} = Manifest.get(client, pinned)
    end
  end

  test "rejects malformed OCI layout metadata" do
    root = layout_path()
    on_exit(fn -> File.rm_rf!(root) end)

    File.mkdir_p!(root)
    File.write!(Path.join(root, "oci-layout"), ~s({"imageLayoutVersion":"2.0.0"}))

    File.write!(
      Path.join(root, "index.json"),
      ~s({"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[]})
    )

    client = Client.new()
    reference = Reference.format(root, "latest")

    assert {:error, %Regc.Error{code: :unsupported_layout_version}} =
             OCILayout.ping(client, reference, [])

    File.write!(Path.join(root, "oci-layout"), ~s({"imageLayoutVersion":"1.0.0"}))

    for media_type <- ["application/vnd.oci.image.manifest.v1+json", nil] do
      index = %{"schemaVersion" => 2, "mediaType" => media_type, "manifests" => []}
      File.write!(Path.join(root, "index.json"), JSON.encode!(index))

      assert {:error, %Regc.Error{code: :invalid_index}} =
               OCILayout.ping(client, reference, [])
    end

    File.write!(Path.join(root, "index.json"), "not-json")

    assert {:error, %Regc.Error{code: :invalid_json}} =
             OCILayout.ping(client, reference, [])
  end

  defp descriptor_document(descriptor) do
    %{
      "mediaType" => descriptor.media_type,
      "digest" => descriptor.digest,
      "size" => descriptor.size
    }
  end

  defp chunk(binary, size), do: chunk(binary, size, [])
  defp chunk("", _size, chunks), do: Enum.reverse(chunks)

  defp chunk(binary, size, chunks) do
    amount = min(byte_size(binary), size)
    <<chunk::binary-size(^amount), rest::binary>> = binary
    chunk(rest, size, [chunk | chunks])
  end

  defp layout_path do
    unique = System.unique_integer([:positive, :monotonic])
    Path.join(System.tmp_dir!(), "regc-oci-layout-#{unique}")
  end
end
