defmodule Regc.Oci.Transport.HttpResponseTest do
  use ExUnit.Case, async: false

  alias Regc.Oci.Transport
  alias Regc.Oci.Transport.{Request, Response}
  import Regc.HttpTestServer

  test "assembles a chunked response within the request limit" do
    {port, server} =
      start_server([
        "HTTP/1.1 200 OK\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Transfer-Encoding: chunked\r\n",
        "Connection: close\r\n\r\n",
        "5\r\nhello\r\n",
        "5\r\nworld\r\n",
        "0\r\n\r\n"
      ])

    request = %Request{
      method: :get,
      url: "http://127.0.0.1:#{port}/blob",
      max_body_bytes: 10
    }

    assert {:ok, %Response{status: 200, body: "helloworld"}} =
             Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)

    Task.await(server)
  end

  test "rejects signed Content-Length values" do
    {port, server} =
      start_server([
        "HTTP/1.1 200 OK\r\n",
        "Content-Length: +1\r\n",
        "Connection: close\r\n\r\n",
        "x"
      ])

    request = %Request{
      method: :get,
      url: "http://127.0.0.1:#{port}/blob",
      max_body_bytes: 10
    }

    assert {:error, :invalid_body_framing} =
             Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)

    Task.await(server)
  end

  test "rejects signed chunk sizes" do
    for chunked_body <- [
          ["+1\r\nx\r\n", "0\r\n\r\n"],
          ["-0\r\n\r\n"]
        ] do
      {port, server} =
        start_server([
          "HTTP/1.1 200 OK\r\n",
          "Transfer-Encoding: chunked\r\n",
          "Connection: close\r\n\r\n",
          chunked_body
        ])

      request = %Request{
        method: :get,
        url: "http://127.0.0.1:#{port}/blob",
        max_body_bytes: 10
      }

      assert {:error, :invalid_chunk_size} =
               Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)

      Task.await(server)
    end
  end

  test "validates chunk extensions" do
    {valid_port, valid_server} =
      start_server([
        "HTTP/1.1 200 OK\r\n",
        "Transfer-Encoding: chunked\r\n",
        "Connection: close\r\n\r\n",
        "1 \t; name = \"quoted value\"\r\nx\r\n",
        "0\r\n\r\n"
      ])

    valid_request = %Request{
      method: :get,
      url: "http://127.0.0.1:#{valid_port}/blob",
      max_body_bytes: 10
    }

    assert {:ok, %Response{status: 200, body: "x"}} =
             Transport.Http.request(valid_request,
               timeout: 2_000,
               connect_timeout: 2_000
             )

    Task.await(valid_server)

    for chunk_line <- ["1;\r\n", "1;=value\r\n", "1;name=\r\n"] do
      {port, server} =
        start_server([
          "HTTP/1.1 200 OK\r\n",
          "Transfer-Encoding: chunked\r\n",
          "Connection: close\r\n\r\n",
          chunk_line,
          "x\r\n",
          "0\r\n\r\n"
        ])

      request = %Request{
        method: :get,
        url: "http://127.0.0.1:#{port}/blob",
        max_body_bytes: 10
      }

      assert {:error, :invalid_chunk_size} =
               Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)

      Task.await(server)
    end
  end

  test "compacts large numbers of tiny response chunks" do
    chunk_count = 20_000

    {port, server} =
      start_server([
        "HTTP/1.1 200 OK\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Transfer-Encoding: chunked\r\n",
        "Connection: close\r\n\r\n",
        List.duplicate("1\r\nx\r\n", chunk_count),
        "0\r\n\r\n"
      ])

    request = %Request{
      method: :get,
      url: "http://127.0.0.1:#{port}/blob",
      max_body_bytes: chunk_count
    }

    assert {:ok, %Response{status: 200, body: body}} =
             Transport.Http.request(request, timeout: 5_000, connect_timeout: 2_000)

    assert body == String.duplicate("x", chunk_count)
    Task.await(server, 5_000)
  end

  test "assembles a large close-delimited response through the compact buffer" do
    body = String.duplicate("x", 64 * 1024)

    {port, server} =
      start_server([
        "HTTP/1.1 200 OK\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Connection: close\r\n\r\n",
        body
      ])

    request = %Request{
      method: :get,
      url: "http://127.0.0.1:#{port}/blob",
      max_body_bytes: byte_size(body)
    }

    assert {:ok, %Response{status: 200, body: ^body}} =
             Transport.Http.request(request, timeout: 5_000, connect_timeout: 2_000)

    Task.await(server, 5_000)
  end

  test "continues past informational responses to the final response" do
    {port, server} =
      start_server([
        "HTTP/1.1 103 Early Hints\r\n",
        "Link: </asset.css>; rel=preload\r\n\r\n",
        "HTTP/1.1 200 OK\r\n",
        "Content-Length: 2\r\n",
        "Connection: close\r\n\r\n",
        "ok"
      ])

    request = %Request{
      method: :get,
      url: "http://127.0.0.1:#{port}/manifest",
      max_body_bytes: 10
    }

    assert {:ok, %Response{status: 200, body: "ok"}} =
             Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)

    Task.await(server)
  end
end
