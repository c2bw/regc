defmodule Regc.BlobCopyTest do
  use ExUnit.Case, async: true

  alias Regc.{Blob, Client}
  alias Regc.Oci.{Descriptor, Digest}
  alias Regc.Oci.Transport.{Request, Response}

  @source "registry.example/team/source"
  @target "registry.example/team/target"

  test "skips a blob already present in the target" do
    body = "existing"
    descriptor = descriptor(body)
    test_process = self()
    progress = fn event -> send(test_process, {:progress, event}) end

    client =
      Client.new(
        transport: fn request ->
          send(test_process, {:copy_request, request})

          {:ok,
           %Response{
             status: 200,
             body: "",
             headers: %{
               "content-length" => Integer.to_string(descriptor.size),
               "docker-content-digest" => descriptor.digest
             }
           }}
        end,
        max_retries: 0
      )

    assert :ok = Blob.copy(client, @source, @target, descriptor, progress: progress)

    assert_receive {:copy_request,
                    %Request{
                      method: :head,
                      url: "https://registry.example/v2/team/target/blobs/" <> _
                    }}

    assert_receive {:progress,
                    %{
                      operation: :blob_copy,
                      event: :skipped,
                      digest: digest,
                      target: @target
                    }}

    assert digest == descriptor.digest
    refute_receive {:copy_request, _request}
  end

  test "uses a same-registry mount before transferring content" do
    descriptor = descriptor("mounted")
    test_process = self()

    client =
      Client.new(
        transport: fn request ->
          send(test_process, {:mount_copy_request, request})

          case request.method do
            :head ->
              {:ok, %Response{status: 404, body: "", headers: %{}}}

            :post ->
              {:ok, %Response{status: 201, body: "", headers: %{}}}
          end
        end,
        max_retries: 0
      )

    assert :ok = Blob.copy(client, @source, @target, descriptor)

    assert_receive {:mount_copy_request, %Request{method: :head}}
    assert_receive {:mount_copy_request, %Request{method: :post, url: mount_url}}

    query = mount_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert query["mount"] == descriptor.digest
    assert query["from"] == "team/source"
    refute_receive {:mount_copy_request, _request}
  end

  test "streams and verifies a blob when the mount is rejected" do
    body = "streamed-copy"
    descriptor = descriptor(body)
    test_process = self()

    transport = fn request ->
      send(test_process, {:stream_copy_request, request})
      uri = URI.parse(request.url)
      query = if uri.query, do: URI.decode_query(uri.query), else: %{}

      cond do
        request.method == :head ->
          {:ok, %Response{status: 404, body: "", headers: %{}}}

        request.method == :post and Map.has_key?(query, "from") ->
          {:ok,
           %Response{
             status: 202,
             body: "",
             headers: %{"location" => "/upload/rejected-mount"}
           }}

        request.method == :delete and uri.path == "/upload/rejected-mount" ->
          {:ok, %Response{status: 202, body: "", headers: %{}}}

        request.method == :get and String.contains?(uri.path, "/team/source/blobs/") ->
          {:ok,
           %Response{
             status: 200,
             body: body,
             headers: %{
               "content-length" => Integer.to_string(byte_size(body)),
               "content-type" => "application/octet-stream",
               "docker-content-digest" => descriptor.digest
             }
           }}

        request.method == :post and uri.path == "/v2/team/target/blobs/uploads/" ->
          {:ok,
           %Response{
             status: 202,
             body: "",
             headers: %{"location" => "/upload/copy"}
           }}

        request.method == :patch and uri.path == "/upload/copy" ->
          {:iodata, ^body} = request.body

          {:ok,
           %Response{
             status: 202,
             body: "",
             headers: %{"range" => "0-#{byte_size(body) - 1}"}
           }}

        request.method == :put and uri.path == "/upload/copy" ->
          assert query["digest"] == descriptor.digest

          {:ok,
           %Response{
             status: 201,
             body: "",
             headers: %{"docker-content-digest" => descriptor.digest}
           }}

        true ->
          flunk("unexpected blob copy request: #{inspect(request)}")
      end
    end

    client = Client.new(transport: transport, max_retries: 0)

    assert :ok = Blob.copy(client, @source, @target, descriptor)

    assert_receive {:stream_copy_request, %Request{method: :head}}
    assert_receive {:stream_copy_request, %Request{method: :post}}
    assert_receive {:stream_copy_request, %Request{method: :delete}}
    assert_receive {:stream_copy_request, %Request{method: :get}}
    assert_receive {:stream_copy_request, %Request{method: :post}}
    assert_receive {:stream_copy_request, %Request{method: :patch}}
    assert_receive {:stream_copy_request, %Request{method: :put}}
    refute_receive {:stream_copy_request, _request}
  end

  test "does not treat target transport or server failures as a missing blob" do
    descriptor = descriptor("never-copied")
    test_process = self()

    client =
      Client.new(
        transport: fn request ->
          send(test_process, {:failed_head_request, request})
          {:ok, %Response{status: 500, body: "", headers: %{}}}
        end,
        max_retries: 0
      )

    assert {:error, %Regc.Error{status: 500}} =
             Blob.copy(client, @source, @target, descriptor)

    assert_receive {:failed_head_request, %Request{method: :head}}
    refute_receive {:failed_head_request, _request}
  end

  test "rejects malformed copy options without issuing a request" do
    descriptor = descriptor("never-copied")

    client =
      Client.new(
        transport: fn request ->
          flunk("invalid blob copy issued a request: #{inspect(request)}")
        end
      )

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Blob.copy(client, @source, @target, descriptor, [:not_keyword])

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Blob.copy(client, @source, @target, descriptor, :not_a_list)
  end

  defp descriptor(body) do
    %Descriptor{
      media_type: "application/octet-stream",
      digest: Digest.compute(body),
      size: byte_size(body)
    }
  end
end
