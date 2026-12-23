defmodule Regc.ImageLayoutTest do
  use ExUnit.Case, async: true

  alias Regc.{Blob, Client, Image, Manifest, Tag}
  alias Regc.OCILayout.Reference
  alias Regc.Oci.Digest
  alias Regc.Oci.Transport.Response

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @oci_index "application/vnd.oci.image.index.v1+json"
  @config_media_type "application/vnd.oci.image.config.v1+json"
  @layer_media_type "application/vnd.oci.image.layer.v1.tar+gzip"

  @tag :tmp_dir
  test "imports a layout without a top-level index mediaType", %{tmp_dir: dir} do
    client = Client.new()
    root = Path.join(dir, "source")
    source = Reference.format(root, "latest")
    target = Reference.format(Path.join(dir, "target"), "copy")

    assert {:ok, config} = Blob.put(client, source, "{}", media_type: @config_media_type)
    assert {:ok, layer} = Blob.put(client, source, "layer", media_type: @layer_media_type)
    manifest = image_manifest(config, layer)
    assert {:ok, metadata} = Manifest.put(client, source, manifest, media_type: @oci_manifest)

    path = Path.join(root, "index.json")
    index = path |> File.read!() |> JSON.decode!() |> Map.delete("mediaType")
    File.write!(path, JSON.encode!(index))

    assert :ok = Image.import(client, root, target, layout_tag: "latest")
    assert {:ok, copied} = Manifest.get(client, target)
    assert copied.descriptor.digest == metadata.digest
  end

  test "filters and exports an index, imports it, and retags without copying layers" do
    source_root = layout_path("source")
    export_root = layout_path("export")
    import_root = layout_path("import")

    on_exit(fn ->
      File.rm_rf!(source_root)
      File.rm_rf!(export_root)
      File.rm_rf!(import_root)
    end)

    client = Client.new()
    source = Reference.format(source_root, "multi")

    assert {:ok, shared_layer} =
             Blob.put(client, source, "shared-layer", media_type: @layer_media_type)

    assert {:ok, amd_config} =
             Blob.put(
               client,
               source,
               ~s({"architecture":"amd64","os":"linux"}),
               media_type: @config_media_type
             )

    assert {:ok, arm_config} =
             Blob.put(
               client,
               source,
               ~s({"architecture":"arm64","os":"linux"}),
               media_type: @config_media_type
             )

    amd_manifest = image_manifest(amd_config, shared_layer)
    arm_manifest = image_manifest(arm_config, shared_layer)
    amd_descriptor = manifest_descriptor(amd_manifest, "amd64")
    arm_descriptor = manifest_descriptor(arm_manifest, "arm64")

    assert {:ok, _metadata} =
             Manifest.put(
               client,
               Reference.format(source_root, {:digest, amd_descriptor["digest"]}),
               amd_manifest,
               media_type: @oci_manifest
             )

    assert {:ok, _metadata} =
             Manifest.put(
               client,
               Reference.format(source_root, {:digest, arm_descriptor["digest"]}),
               arm_manifest,
               media_type: @oci_manifest
             )

    index = %{
      "schemaVersion" => 2,
      "mediaType" => @oci_index,
      "manifests" => [amd_descriptor, arm_descriptor]
    }

    assert {:ok, source_metadata} = Manifest.put(client, source, index)

    assert {:ok, amd_head} =
             Manifest.head(client, source,
               platform: "linux/amd64",
               platform_match: :exact
             )

    assert amd_head.digest == amd_descriptor["digest"]

    assert :ok =
             Image.export(client, source, export_root,
               layout_tag: "filtered",
               platforms: ["linux/amd64"]
             )

    exported = Reference.format(export_root, "filtered")
    assert {:ok, filtered} = Manifest.get(client, exported)
    assert filtered.kind == :index
    assert filtered.descriptor.digest != source_metadata.digest
    assert [selected] = filtered.manifests
    assert selected.digest == amd_descriptor["digest"]
    assert selected.platform.architecture == "amd64"

    excluded =
      Reference.format(export_root, {:digest, arm_descriptor["digest"]})

    assert {:error, %Regc.Error{code: :blob_not_found}} =
             Manifest.get(client, excluded)

    imported = Reference.format(import_root, "imported")

    assert :ok =
             Image.import(client, export_root, imported, layout_tag: "filtered")

    assert {:ok, imported_manifest} = Manifest.get(client, imported)
    assert imported_manifest.raw == filtered.raw
    assert imported_manifest.descriptor.digest == filtered.descriptor.digest

    retagged = Reference.format(import_root, "stable")
    assert :ok = Image.retag(client, imported, retagged)
    assert {:ok, ["imported", "stable"]} = Tag.list(client, imported)

    assert {:ok, stable_manifest} = Manifest.get(client, retagged)
    assert stable_manifest.raw == imported_manifest.raw

    other_repository = Reference.format(export_root, "other")

    assert {:error, %Regc.Error{code: :repository_mismatch}} =
             Image.retag(client, imported, other_repository)

    assert :ok =
             Image.export(client, source, export_root,
               layout_tag: "both",
               platforms: ["linux/arm64", "linux/amd64"]
             )

    assert {:ok, both} = Manifest.get(client, Reference.format(export_root, "both"))
    assert both.descriptor.digest == source_metadata.digest

    assert {:ok, inner} = Manifest.get(client, source)

    child =
      inner.raw
      |> raw_descriptor(@oci_index)
      |> Map.put("data", Base.encode64(inner.raw))
      |> Map.put("urls", ["https://example.org/original"])
      |> Map.put("annotations", %{"name" => "inner"})

    nested = Reference.format(source_root, "nested")
    assert {:ok, _} = Manifest.put(client, nested, %{index | "manifests" => [child]})

    assert :ok =
             Image.export(client, nested, export_root,
               layout_tag: "nested",
               platforms: ["linux/amd64"]
             )

    assert {:ok, outer} = Manifest.get(client, Reference.format(export_root, "nested"))
    assert [updated] = outer.manifests
    assert updated.digest == filtered.descriptor.digest
    assert updated.annotations == %{"name" => "inner"}
    assert updated.data == nil
    assert updated.urls == nil
  end

  test "copies registry to layout and imports layout back to a registry" do
    layout_root = layout_path("registry-round-trip")
    on_exit(fn -> File.rm_rf!(layout_root) end)

    config_body = ~s({"architecture":"amd64","os":"linux"})
    layer_body = "registry-layer"
    config = raw_descriptor(config_body, @config_media_type)
    layer = raw_descriptor(layer_body, @layer_media_type)
    manifest_body = image_manifest(config, layer)
    manifest_digest = Digest.compute(manifest_body)
    test_process = self()

    blobs = %{
      config["digest"] => config_body,
      layer["digest"] => layer_body
    }

    transport = fn request ->
      send(test_process, {:layout_round_trip_request, request})
      uri = URI.parse(request.url)
      query = if uri.query, do: URI.decode_query(uri.query), else: %{}

      cond do
        request.method == :get and
            uri.path == "/v2/team/source/manifests/latest" ->
          {:ok,
           %Response{
             status: 200,
             body: manifest_body,
             headers: %{
               "content-type" => @oci_manifest,
               "content-length" => Integer.to_string(byte_size(manifest_body)),
               "docker-content-digest" => manifest_digest
             }
           }}

        request.method == :get and
            String.contains?(uri.path, "/v2/team/source/blobs/") ->
          digest = uri.path |> path_selector() |> URI.decode_www_form()
          body = Map.fetch!(blobs, digest)

          {:ok,
           %Response{
             status: 200,
             body: body,
             headers: %{
               "content-length" => Integer.to_string(byte_size(body)),
               "docker-content-digest" => digest
             }
           }}

        request.method == :head and
            String.contains?(uri.path, "/v2/team/target/blobs/") ->
          {:ok, %Response{status: 404, body: "", headers: %{}}}

        request.method == :post and
            uri.path == "/v2/team/target/blobs/uploads/" ->
          {:ok,
           %Response{
             status: 202,
             body: "",
             headers: %{"location" => "/upload/layout-round-trip"}
           }}

        request.method == :patch and
            uri.path == "/upload/layout-round-trip" ->
          {:iodata, body} = request.body

          {:ok,
           %Response{
             status: 202,
             body: "",
             headers: %{"range" => "0-#{IO.iodata_length(body) - 1}"}
           }}

        request.method == :put and
            uri.path == "/upload/layout-round-trip" ->
          {:ok,
           %Response{
             status: 201,
             body: "",
             headers: %{"docker-content-digest" => Map.fetch!(query, "digest")}
           }}

        request.method == :put and
            uri.path == "/v2/team/target/manifests/copied" ->
          {:iodata, body} = request.body
          body = IO.iodata_to_binary(body)

          {:ok,
           %Response{
             status: 201,
             body: "",
             headers: %{"docker-content-digest" => Digest.compute(body)}
           }}

        true ->
          flunk("unexpected layout round-trip request: #{inspect(request)}")
      end
    end

    client = Client.new(transport: transport, max_retries: 0)

    assert :ok =
             Image.export(
               client,
               "registry.example/team/source:latest",
               layout_root,
               mount: false
             )

    assert {:ok, exported} =
             Manifest.get(client, Reference.format(layout_root, "latest"))

    assert exported.raw == manifest_body

    assert :ok =
             Image.import(
               client,
               layout_root,
               "registry.example/team/target:copied",
               layout_tag: "latest",
               mount: false
             )

    requests = collect_layout_requests([])

    uploaded =
      requests
      |> Enum.filter(&(&1.method == :patch))
      |> Enum.map(fn request ->
        {:iodata, body} = request.body
        IO.iodata_to_binary(body)
      end)
      |> MapSet.new()

    assert uploaded == MapSet.new([config_body, layer_body])

    assert Enum.any?(requests, fn request ->
             request.method == :put and
               URI.parse(request.url).path == "/v2/team/target/manifests/copied" and
               request.body == {:iodata, manifest_body}
           end)
  end

  defp image_manifest(config, layer) do
    JSON.encode!(%{
      "schemaVersion" => 2,
      "mediaType" => @oci_manifest,
      "config" => descriptor_document(config),
      "layers" => [descriptor_document(layer)]
    })
  end

  defp manifest_descriptor(body, architecture) do
    %{
      "mediaType" => @oci_manifest,
      "digest" => Digest.compute(body),
      "size" => byte_size(body),
      "platform" => %{"os" => "linux", "architecture" => architecture}
    }
  end

  defp raw_descriptor(body, media_type) do
    %{
      "mediaType" => media_type,
      "digest" => Digest.compute(body),
      "size" => byte_size(body)
    }
  end

  defp descriptor_document(%{"mediaType" => _media_type} = descriptor),
    do: descriptor

  defp descriptor_document(descriptor) do
    %{
      "mediaType" => descriptor.media_type,
      "digest" => descriptor.digest,
      "size" => descriptor.size
    }
  end

  defp layout_path(suffix) do
    unique = System.unique_integer([:positive, :monotonic])
    Path.join(System.tmp_dir!(), "regc-image-layout-#{suffix}-#{unique}")
  end

  defp path_selector(path), do: path |> String.split("/") |> List.last()

  defp collect_layout_requests(requests) do
    receive do
      {:layout_round_trip_request, request} ->
        collect_layout_requests([request | requests])
    after
      0 -> Enum.reverse(requests)
    end
  end
end
