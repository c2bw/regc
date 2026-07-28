defmodule Regc.ImageCopyTest do
  use ExUnit.Case, async: true

  alias Regc.{Client, Image}
  alias Regc.OCILayout.Reference, as: LayoutReference
  alias Regc.Oci.{Digest, Platform}
  alias Regc.Oci.Transport.{Request, Response}

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @oci_index "application/vnd.oci.image.index.v1+json"
  @config_media_type "application/vnd.oci.image.config.v1+json"
  @layer_media_type "application/vnd.oci.image.layer.v1.tar+gzip"

  test "copies a deduplicated index graph and publishes the root last" do
    config_body = ~s({"architecture":"amd64","os":"linux"})
    layer_body = "shared-layer"
    config_descriptor = descriptor(config_body, @config_media_type)
    layer_descriptor = descriptor(layer_body, @layer_media_type)

    first_manifest =
      image_manifest(config_descriptor, layer_descriptor, %{"variant" => "first"})

    second_manifest =
      image_manifest(config_descriptor, layer_descriptor, %{"variant" => "second"})

    first_descriptor =
      descriptor(first_manifest, @oci_manifest)
      |> Map.put("platform", %{"os" => "linux", "architecture" => "amd64"})

    second_descriptor =
      descriptor(second_manifest, @oci_manifest)
      |> Map.put("platform", %{"os" => "linux", "architecture" => "arm64"})

    root_body =
      JSON.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => @oci_index,
        "manifests" => [first_descriptor, second_descriptor]
      })

    manifests = %{
      "latest" => {@oci_index, root_body},
      first_descriptor["digest"] => {@oci_manifest, first_manifest},
      second_descriptor["digest"] => {@oci_manifest, second_manifest}
    }

    blobs = %{
      config_descriptor["digest"] => config_body,
      layer_descriptor["digest"] => layer_body
    }

    test_process = self()

    transport = fn request ->
      send(test_process, {:image_copy_request, request})
      uri = URI.parse(request.url)
      query = if uri.query, do: URI.decode_query(uri.query), else: %{}

      cond do
        request.method == :get and
            String.contains?(uri.path, "/v2/team/source/manifests/") ->
          selector = uri.path |> path_selector() |> URI.decode_www_form()
          {media_type, body} = Map.fetch!(manifests, selector)

          {:ok,
           %Response{
             status: 200,
             body: body,
             headers: %{
               "content-type" => media_type,
               "content-length" => Integer.to_string(byte_size(body)),
               "docker-content-digest" => Digest.compute(body)
             }
           }}

        request.method == :head and
            String.contains?(uri.path, "/v2/team/target/blobs/") ->
          {:ok, %Response{status: 404, body: "", headers: %{}}}

        request.method == :get and
            String.contains?(uri.path, "/v2/team/source/blobs/") ->
          digest = uri.path |> path_selector() |> URI.decode_www_form()
          body = Map.fetch!(blobs, digest)

          {:ok,
           %Response{
             status: 200,
             body: body,
             headers: %{
               "content-type" => "application/octet-stream",
               "content-length" => Integer.to_string(byte_size(body)),
               "docker-content-digest" => digest
             }
           }}

        request.method == :post and
            uri.path == "/v2/team/target/blobs/uploads/" ->
          {:ok,
           %Response{
             status: 202,
             body: "",
             headers: %{"location" => "/upload/image-copy"}
           }}

        request.method == :patch and uri.path == "/upload/image-copy" ->
          {:iodata, body} = request.body

          {:ok,
           %Response{
             status: 202,
             body: "",
             headers: %{"range" => "0-#{IO.iodata_length(body) - 1}"}
           }}

        request.method == :put and uri.path == "/upload/image-copy" ->
          {:ok,
           %Response{
             status: 201,
             body: "",
             headers: %{"docker-content-digest" => Map.fetch!(query, "digest")}
           }}

        request.method == :put and
            String.contains?(uri.path, "/v2/team/target/manifests/") ->
          {:iodata, body} = request.body
          body = IO.iodata_to_binary(body)

          {:ok,
           %Response{
             status: 201,
             body: "",
             headers: %{"docker-content-digest" => Digest.compute(body)}
           }}

        true ->
          flunk("unexpected image copy request: #{inspect(request)}")
      end
    end

    client = Client.new(transport: transport, max_retries: 0)

    assert :ok =
             Image.copy(
               client,
               "registry.example/team/source:latest",
               "registry.example/team/target:copied",
               concurrency: 2,
               mount: false
             )

    requests = collect_requests([])

    source_manifest_gets =
      Enum.filter(requests, fn request ->
        request.method == :get and
          String.contains?(request.url, "/v2/team/source/manifests/")
      end)

    assert length(source_manifest_gets) == 3

    source_blob_gets =
      Enum.filter(requests, fn request ->
        request.method == :get and
          String.contains?(request.url, "/v2/team/source/blobs/")
      end)

    assert length(source_blob_gets) == 2

    uploaded_blob_bodies =
      requests
      |> Enum.filter(&(&1.method == :patch))
      |> Enum.map(fn %Request{body: {:iodata, body}} -> IO.iodata_to_binary(body) end)
      |> MapSet.new()

    assert uploaded_blob_bodies == MapSet.new([config_body, layer_body])

    manifest_puts =
      Enum.filter(requests, fn request ->
        request.method == :put and
          String.contains?(request.url, "/v2/team/target/manifests/")
      end)

    assert length(manifest_puts) == 3

    [first_put, second_put, root_put] = manifest_puts
    assert first_put.url =~ URI.encode_www_form(first_descriptor["digest"])
    assert second_put.url =~ URI.encode_www_form(second_descriptor["digest"])
    assert String.ends_with?(root_put.url, "/copied")
    assert root_put.body == {:iodata, root_body}
  end

  test "supports cooperative cancellation before mutating the target" do
    client =
      Client.new(
        transport: fn request ->
          flunk("cancelled copy issued a request: #{inspect(request)}")
        end
      )

    assert {:error, %Regc.Error{code: :cancelled}} =
             Image.copy(
               client,
               "registry.example/team/source:latest",
               "registry.example/team/target:copied",
               cancel: fn -> true end
             )
  end

  test "validates image operation options before accessing a backend" do
    client =
      Client.new(
        transport: fn request ->
          flunk("invalid image operation issued a request: #{inspect(request)}")
        end
      )

    source = "registry.example/team/source:latest"
    target = "registry.example/team/target:copied"

    assert {:error, %Regc.Error{code: :invalid_reference}} =
             Image.copy(client, source, :invalid_target)

    assert {:error, %Regc.Error{code: :invalid_reference}} =
             Image.copy(client, source, :invalid_target,
               platforms: [
                 "",
                 %Platform{os: "linux", architecture: "amd64"}
               ]
             )

    assert {:error, %Regc.Error{code: :invalid_reference}} =
             Image.copy(
               client,
               source,
               "registry.example/team/Invalid:latest"
             )

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Image.copy(client, source, target, [:not_keyword])

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Image.copy(client, source, target, :not_a_list)

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Image.copy(client, source, target, concurrency: 0)

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Image.copy(client, source, target, referrer_options: [:not_keyword])

    assert {:error, %Regc.Error{code: :invalid_platform}} =
             Image.copy(client, source, target, platforms: ["linux"])

    assert {:error, %Regc.Error{code: :cancel_callback_failed}} =
             Image.copy(client, source, target, cancel: fn -> raise "cancel callback failed" end)

    assert {:error, %Regc.Error{code: :cancel_callback_failed}} =
             Image.copy(client, source, target, cancel: fn -> throw(:cancel_callback_failed) end)

    digest_target =
      "registry.example/team/source@" <> Digest.compute("manifest")

    assert {:error, %Regc.Error{code: :tag_required}} =
             Image.retag(client, source, digest_target)

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Image.retag(client, source, target, [:not_keyword])

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Image.retag(client, source, target, :not_a_list)

    assert {:error, %Regc.Error{code: :invalid_reference}} =
             Image.retag(client, :invalid_source, target)

    assert {:error, %Regc.Error{code: :invalid_reference}} =
             Image.export(client, source, :invalid_layout)

    layout_value =
      LayoutReference.format(
        Path.join(System.tmp_dir!(), "regc-image-validation-layout"),
        "latest"
      )

    assert {:ok, layout_reference} = LayoutReference.parse(layout_value)

    assert {:error, %Regc.Error{code: :cancelled}} =
             Image.export(client, source, layout_reference, cancel: fn -> true end)

    assert {:error, %Regc.Error{code: :cancelled}} =
             Image.export(client, source, layout_value, cancel: fn -> true end)

    assert {:error, %Regc.Error{code: :invalid_reference}} =
             Image.export(client, source, "ocidir://")

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Image.export(client, source, "layout", [:not_keyword])

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Image.export(client, source, "layout", :not_a_list)

    assert {:error, %Regc.Error{code: :invalid_reference}} =
             Image.import(client, :invalid_layout, target)

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Image.import(client, "layout", target, [:not_keyword])

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Image.import(client, "layout", target, :not_a_list)
  end

  defp descriptor(body, media_type) do
    %{
      "mediaType" => media_type,
      "digest" => Digest.compute(body),
      "size" => byte_size(body)
    }
  end

  defp image_manifest(config, layer, annotations) do
    JSON.encode!(%{
      "schemaVersion" => 2,
      "mediaType" => @oci_manifest,
      "config" => config,
      "layers" => [layer],
      "annotations" => annotations
    })
  end

  defp path_selector(path), do: path |> String.split("/") |> List.last()

  defp collect_requests(requests) do
    receive do
      {:image_copy_request, request} -> collect_requests([request | requests])
    after
      0 -> Enum.reverse(requests)
    end
  end
end
