defmodule Regc.RegistryWriteTest do
  use ExUnit.Case, async: true

  alias Regc.{Client, Manifest, Tag}
  alias Regc.Oci.Digest
  alias Regc.Oci.Transport.{Request, Response}

  @media_type "application/vnd.oci.image.manifest.v1+json"
  @reference "registry.example/team/app:latest"

  test "puts replayable manifest bytes with pull and push bearer scope" do
    body = ~s({"schemaVersion":2,"mediaType":"#{@media_type}","config":{},"layers":[]})
    digest = Digest.compute(body)
    test_process = self()

    transport = fn request ->
      send(test_process, {:request, request})

      cond do
        String.starts_with?(request.url, "https://auth.example/token") ->
          {:ok,
           %Response{
             status: 200,
             body: JSON.encode!(%{"token" => "push-token"}),
             headers: %{}
           }}

        {"authorization", "Bearer push-token"} in request.headers ->
          {:ok,
           %Response{
             status: 201,
             body: "",
             headers: %{"docker-content-digest" => digest}
           }}

        true ->
          {:ok,
           %Response{
             status: 401,
             body: "",
             headers: %{
               "www-authenticate" =>
                 ~s(Bearer realm="https://auth.example/token",service="registry.example")
             }
           }}
      end
    end

    client = Client.new(transport: transport, max_retries: 0)

    assert {:ok, metadata} =
             Manifest.put(client, @reference, body, media_type: @media_type)

    assert metadata.digest == digest
    assert metadata.size == byte_size(body)
    assert metadata.media_type == @media_type
    assert metadata.status == 201
    assert metadata.verified_body?

    assert_receive {:request,
                    %Request{
                      method: :put,
                      url: "https://registry.example/v2/team/app/manifests/latest",
                      body: {:iodata, ^body},
                      content_length: body_size,
                      retry_policy: :idempotent,
                      metadata: metadata
                    }}

    assert body_size == byte_size(body)
    assert metadata[:mirror_candidates] == nil

    assert_receive {:request,
                    %Request{
                      method: :get,
                      url: token_url
                    }}

    query = token_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert query["scope"] == "repository:team/app:pull,push"

    assert_receive {:request,
                    %Request{
                      method: :put,
                      body: {:iodata, ^body},
                      headers: headers
                    }}

    assert {"authorization", "Bearer push-token"} in headers
    assert {"content-type", @media_type} in headers
  end

  test "encodes a manifest map and derives its media type" do
    document = %{
      "schemaVersion" => 2,
      "mediaType" => @media_type,
      "config" => %{},
      "layers" => []
    }

    test_process = self()

    client =
      Client.new(
        credentials: {:bearer, "direct-token"},
        transport: fn request ->
          send(test_process, {:put_request, request})
          {:ok, %Response{status: 201, body: "", headers: %{}}}
        end,
        max_retries: 0
      )

    assert {:ok, metadata} = Manifest.put(client, @reference, document)
    assert metadata.digest == Digest.compute(JSON.encode!(document))

    assert_receive {:put_request,
                    %Request{
                      body: {:iodata, encoded},
                      headers: headers
                    }}

    assert JSON.decode!(encoded) == document
    assert {"authorization", "Bearer direct-token"} in headers
    assert {"content-type", @media_type} in headers
  end

  test "rejects requested and response digest mismatches" do
    body = ~s({"schemaVersion":2})
    wrong_digest = Digest.compute("different")

    client =
      Client.new(transport: fn _request -> flunk("invalid content must not be sent") end)

    assert {:error,
            %Regc.Error{
              stage: :manifest_put,
              code: :digest_mismatch,
              details: %{source: :reference}
            }} =
             Manifest.put(
               client,
               "registry.example/team/app@#{wrong_digest}",
               body,
               media_type: @media_type
             )

    response_client =
      Client.new(
        transport: fn _request ->
          {:ok,
           %Response{
             status: 201,
             body: "",
             headers: %{"docker-content-digest" => wrong_digest}
           }}
        end,
        max_retries: 0
      )

    assert {:error,
            %Regc.Error{
              stage: :manifest_put,
              code: :digest_mismatch,
              details: %{source: :header}
            }} =
             Manifest.put(response_client, @reference, body, media_type: @media_type)
  end

  test "deletes manifests only by digest" do
    body = "manifest"
    digest = Digest.compute(body)
    test_process = self()

    client =
      Client.new(
        credentials: {:bearer, "delete-token"},
        transport: fn request ->
          send(test_process, {:delete_request, request})
          {:ok, %Response{status: 202, body: "", headers: %{}}}
        end,
        max_retries: 0
      )

    assert :ok =
             Manifest.delete(
               client,
               "registry.example/team/app@#{digest}"
             )

    encoded_digest = URI.encode_www_form(digest)

    assert_receive {:delete_request,
                    %Request{
                      method: :delete,
                      url:
                        "https://registry.example/v2/team/app/manifests/" <>
                          ^encoded_digest,
                      body: :none,
                      headers: headers
                    }}

    assert {"authorization", "Bearer delete-token"} in headers

    assert {:error,
            %Regc.Error{
              stage: :manifest_delete,
              code: :digest_required
            }} =
             Manifest.delete(client, @reference)

    refute_receive {:delete_request, _request}
  end

  test "deletes a tag directly when the registry supports the OCI operation" do
    test_process = self()

    client =
      Client.new(
        credentials: {:bearer, "delete-token"},
        transport: fn request ->
          send(test_process, {:tag_delete_request, request})
          {:ok, %Response{status: 202, body: "", headers: %{}}}
        end,
        max_retries: 0
      )

    assert :ok = Tag.delete(client, @reference)

    assert_receive {:tag_delete_request,
                    %Request{
                      method: :delete,
                      url: "https://registry.example/v2/team/app/manifests/latest",
                      retry_policy: :idempotent,
                      headers: headers
                    }}

    assert {"authorization", "Bearer delete-token"} in headers
    refute_receive {:tag_delete_request, _request}
  end

  test "can disable the tag deletion compatibility fallback" do
    test_process = self()

    client =
      Client.new(
        transport: fn request ->
          send(test_process, {:tag_delete_request, request})
          {:ok, %Response{status: 405, body: "", headers: %{}}}
        end,
        max_retries: 0
      )

    assert {:error,
            %Regc.Error{
              stage: :tag_delete,
              code: :registry_error,
              status: 405
            }} = Tag.delete(client, @reference, fallback: false)

    assert_receive {:tag_delete_request, %Request{method: :delete}}
    refute_receive {:tag_delete_request, _request}
  end

  test "replaces and removes only the selected tag when direct deletion is unsupported" do
    test_process = self()

    transport = fn request ->
      send(test_process, {:tag_fallback_request, request})
      uri = URI.parse(request.url)
      query = if uri.query, do: URI.decode_query(uri.query), else: %{}

      cond do
        request.method == :delete and String.ends_with?(uri.path, "/manifests/latest") ->
          {:ok, %Response{status: 405, body: "", headers: %{}}}

        request.method == :head and String.ends_with?(uri.path, "/manifests/latest") ->
          {:ok,
           %Response{
             status: 200,
             body: "",
             headers: %{"content-type" => @media_type}
           }}

        request.method == :post and Map.has_key?(query, "mount") ->
          {:ok, %Response{status: 201, body: "", headers: %{}}}

        request.method == :put and String.ends_with?(uri.path, "/manifests/latest") ->
          {:iodata, body} = request.body
          digest = Digest.compute(body)

          {:ok,
           %Response{
             status: 201,
             body: "",
             headers: %{"docker-content-digest" => digest}
           }}

        request.method == :delete and
            String.contains?(uri.path, "/manifests/sha256%3A") ->
          {:ok, %Response{status: 202, body: "", headers: %{}}}

        true ->
          flunk("unexpected tag fallback request: #{inspect(request)}")
      end
    end

    client =
      Client.new(
        credentials: {:bearer, "delete-token"},
        transport: transport,
        max_retries: 0
      )

    assert :ok = Tag.delete(client, @reference)

    assert_receive {:tag_fallback_request,
                    %Request{
                      method: :delete,
                      url: "https://registry.example/v2/team/app/manifests/latest"
                    }}

    assert_receive {:tag_fallback_request,
                    %Request{
                      method: :head,
                      url: "https://registry.example/v2/team/app/manifests/latest"
                    }}

    mounted =
      for _index <- 1..2 do
        assert_receive {:tag_fallback_request, %Request{method: :post, url: mount_url}}

        mount_url
        |> URI.parse()
        |> Map.fetch!(:query)
        |> URI.decode_query()
        |> Map.fetch!("mount")
      end

    assert Enum.all?(mounted, &String.starts_with?(&1, "sha256:"))
    assert length(Enum.uniq(mounted)) == 2

    assert_receive {:tag_fallback_request,
                    %Request{
                      method: :put,
                      url: "https://registry.example/v2/team/app/manifests/latest",
                      body: {:iodata, temporary_body}
                    }}

    temporary = JSON.decode!(temporary_body)
    assert temporary["schemaVersion"] == 2
    assert temporary["mediaType"] == @media_type
    assert temporary["config"]["digest"] in mounted
    assert [layer] = temporary["layers"]
    assert layer["digest"] in mounted

    temporary_digest = Digest.compute(temporary_body)
    encoded_digest = URI.encode_www_form(temporary_digest)

    assert_receive {:tag_fallback_request,
                    %Request{
                      method: :delete,
                      url:
                        "https://registry.example/v2/team/app/manifests/" <>
                          ^encoded_digest
                    }}

    refute_receive {:tag_fallback_request, _request}
  end
end
