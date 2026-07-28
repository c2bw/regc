defmodule Regc.BlobReadTest do
  use ExUnit.Case, async: false

  alias Regc.{Blob, Client}
  alias Regc.Blob.Reader
  alias Regc.Oci.{Descriptor, Digest}
  alias Regc.Oci.Transport.{Request, Response}

  import Regc.HttpTestServer

  @repository "registry.example/team/app"
  @media_type "application/octet-stream"

  test "gets blob metadata with one HEAD request" do
    body = "blob-content"
    descriptor = descriptor(body)
    test_process = self()

    transport = fn request ->
      send(test_process, {:request, request})

      {:ok,
       %Response{
         status: 200,
         body: "",
         headers: %{
           "content-length" => Integer.to_string(byte_size(body)),
           "content-type" => @media_type,
           "docker-content-digest" => descriptor.digest,
           "ratelimit-remaining" => "7"
         }
       }}
    end

    assert {:ok, metadata} = Blob.head(client(transport), @repository, descriptor)
    assert metadata.digest == descriptor.digest
    assert metadata.size == byte_size(body)
    assert metadata.media_type == @media_type
    assert metadata.metadata.rate_limit.remaining == 7

    assert_receive {:request,
                    %Request{
                      method: :head,
                      response_mode: {:buffer, 0},
                      url: url
                    }}

    assert url =~ "/v2/team/app/blobs/"
    assert url =~ URI.encode_www_form(descriptor.digest)
    refute_receive {:request, _request}
  end

  test "returns a streaming reader and verifies content at EOF" do
    body = "abcdefgh"
    descriptor = descriptor(body)
    test_process = self()

    transport = fn request ->
      send(test_process, {:request, request})
      {:ok, %Response{status: 200, body: body, headers: %{}}}
    end

    assert {:ok, %Reader{} = reader} = Blob.get(client(transport), @repository, descriptor)
    assert reader.metadata.digest == descriptor.digest

    assert Reader.read(reader, 3) == {:ok, "abc"}
    assert Reader.read(reader, 3) == {:ok, "def"}
    assert Reader.read(reader, 3) == {:ok, "gh"}
    assert Reader.read(reader, 3) == :eof
    assert Reader.close(reader) == :ok

    assert_receive {:request, %Request{method: :get, response_mode: :stream}}
  end

  test "verifies descriptor and response digests with different algorithms" do
    body = "multi-algorithm blob"

    descriptor = %Descriptor{
      media_type: @media_type,
      digest: Digest.compute(body, :sha512),
      size: byte_size(body)
    }

    response_digest = Digest.compute(body, :sha384)

    transport = fn _request ->
      {:ok,
       %Response{
         status: 200,
         body: body,
         headers: %{"docker-content-digest" => response_digest}
       }}
    end

    assert {:ok, reader} = Blob.get(client(transport), @repository, descriptor)
    assert reader.metadata.digest == response_digest
    assert reader |> Enum.to_list() |> IO.iodata_to_binary() == body
  end

  test "reports a cross-algorithm response digest mismatch at EOF" do
    body = "multi-algorithm blob"

    descriptor = %Descriptor{
      media_type: @media_type,
      digest: Digest.compute(body, :sha256),
      size: byte_size(body)
    }

    response_digest = Digest.compute("different body", :sha512)

    transport = fn _request ->
      {:ok,
       %Response{
         status: 200,
         body: body,
         headers: %{"docker-content-digest" => response_digest}
       }}
    end

    assert {:ok, reader} = Blob.get(client(transport), @repository, descriptor)
    assert Reader.read(reader) == {:ok, body}

    assert {:error,
            %Regc.Error{
              code: :digest_mismatch,
              digest: ^response_digest,
              details: %{
                source: :response,
                actual: actual,
                expected: ^response_digest
              }
            }} = Reader.read(reader)

    assert actual == Digest.compute(body, :sha512)
    assert Reader.close(reader) == :ok
  end

  test "surfaces digest mismatch only after all bytes are consumed" do
    body = "same-size"

    descriptor = %Descriptor{
      media_type: @media_type,
      digest: Digest.compute("different"),
      size: byte_size(body)
    }

    transport = fn _request ->
      {:ok, %Response{status: 200, body: body, headers: %{}}}
    end

    assert {:ok, reader} = Blob.get(client(transport), @repository, descriptor)
    assert Reader.read(reader) == {:ok, body}

    assert {:error,
            %Regc.Error{
              stage: :blob_verify,
              code: :digest_mismatch,
              digest: digest,
              details: %{actual: actual}
            }} = Reader.read(reader)

    assert digest == descriptor.digest
    assert actual == Digest.compute(body)
    assert Reader.close(reader) == :ok
  end

  test "raises a structured verification error during blob enumeration" do
    body = "same-size"

    descriptor = %Descriptor{
      media_type: @media_type,
      digest: Digest.compute("different"),
      size: byte_size(body)
    }

    transport = fn _request ->
      {:ok, %Response{status: 200, body: body, headers: %{}}}
    end

    assert {:ok, reader} = Blob.get(client(transport), @repository, descriptor)

    error =
      assert_raise Reader.Error, "blob digest does not match descriptor", fn ->
        Enum.to_list(reader)
      end

    assert error.error.code == :digest_mismatch
  end

  test "detects long and short blob sizes incrementally" do
    long_descriptor = %Descriptor{
      media_type: @media_type,
      digest: Digest.compute("12345"),
      size: 3
    }

    transport = fn _request ->
      {:ok, %Response{status: 200, body: "12345", headers: %{}}}
    end

    assert {:ok, long_reader} =
             Blob.get(client(transport), @repository, long_descriptor)

    assert {:error,
            %Regc.Error{
              code: :size_mismatch,
              details: %{actual: 5, expected: 3}
            }} = Reader.read(long_reader)

    short_descriptor = %Descriptor{
      media_type: @media_type,
      digest: Digest.compute("12345"),
      size: 8
    }

    assert {:ok, short_reader} =
             Blob.get(client(transport), @repository, short_descriptor)

    assert Reader.read(short_reader) == {:ok, "12345"}

    assert {:error,
            %Regc.Error{
              code: :size_mismatch,
              details: %{actual: 5, expected: 8}
            }} = Reader.read(short_reader)

    Reader.close(long_reader)
    Reader.close(short_reader)
  end

  test "rejects conflicting response digest before returning a reader" do
    descriptor = descriptor("content")

    transport = fn _request ->
      {:ok,
       %Response{
         status: 200,
         body: "content",
         headers: %{"docker-content-digest" => Digest.compute("other!!")}
       }}
    end

    assert {:error,
            %Regc.Error{
              stage: :blob_get,
              code: :digest_mismatch,
              details: %{source: :header}
            }} = Blob.get(client(transport), @repository, descriptor)
  end

  test "uses valid inline descriptor data without a request" do
    body = "inline-content"

    descriptor = %Descriptor{
      media_type: @media_type,
      digest: Digest.compute(body),
      size: byte_size(body),
      data: Base.encode64(body)
    }

    client =
      Client.new(transport: fn _request -> flunk("inline data must not issue a request") end)

    assert {:ok, reader} = Blob.get(client, @repository, descriptor)
    assert reader |> Enum.to_list() |> IO.iodata_to_binary() == body

    assert {:ok, metadata} = Blob.head(client, @repository, descriptor)
    assert metadata.digest == descriptor.digest
    assert metadata.status == nil
  end

  test "falls back from unsupported HEAD to GET and closes the body" do
    body = "fallback"
    descriptor = descriptor(body)
    attempts = :counters.new(1, [])
    test_process = self()

    transport = fn request ->
      :counters.add(attempts, 1, 1)
      send(test_process, {:request, request})

      case request.method do
        :head ->
          {:ok, %Response{status: 405, body: "", headers: %{}}}

        :get ->
          {:ok,
           %Response{
             status: 200,
             body: body,
             headers: %{"content-length" => Integer.to_string(byte_size(body))},
             close: fn -> send(test_process, :fallback_body_closed) end
           }}
      end
    end

    assert {:ok, metadata} = Blob.head(client(transport), @repository, descriptor)
    assert metadata.digest == descriptor.digest
    assert_receive {:request, %Request{method: :head}}
    assert_receive {:request, %Request{method: :get, response_mode: :stream}}
    assert_receive :fallback_body_closed
    assert :counters.get(attempts, 1) == 2
  end

  test "returns structured blob-not-found errors" do
    descriptor = descriptor("missing")

    transport = fn _request ->
      {:ok, %Response{status: 404, body: "", headers: %{}}}
    end

    assert {:error,
            %Regc.Error{
              code: :blob_not_found,
              operation: :blob_head,
              status: 404,
              digest: digest
            }} = Blob.head(client(transport), @repository, descriptor)

    assert digest == descriptor.digest
  end

  test "streams through the built-in HTTP transport" do
    body = String.duplicate("blob-", 20_000)
    descriptor = descriptor(body)

    {port, server} =
      start_server([
        "HTTP/1.1 200 OK\r\n",
        "Content-Length: #{byte_size(body)}\r\n",
        "Docker-Content-Digest: #{descriptor.digest}\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Connection: close\r\n\r\n",
        body
      ])

    client =
      Client.new(
        allow_insecure: true,
        timeout: 5_000,
        connect_timeout: 2_000,
        max_retries: 0
      )

    repository = "http://127.0.0.1:#{port}/team/app"
    assert {:ok, reader} = Blob.get(client, repository, descriptor)
    assert reader |> Enum.to_list() |> IO.iodata_to_binary() == body
    Task.await(server, 5_000)
  end

  defp descriptor(body) do
    %Descriptor{
      media_type: @media_type,
      digest: Digest.compute(body),
      size: byte_size(body)
    }
  end

  defp client(transport) do
    Client.new(transport: transport, max_retries: 0)
  end
end
