defmodule Regc.Oci.Transport.HttpRequestTest do
  use ExUnit.Case, async: false

  alias Regc.Oci.Transport
  alias Regc.Oci.Transport.{Request, Response}

  test "sends every registry method and treats HEAD responses as bodyless" do
    for method <- [:head, :get, :post, :put, :patch, :delete] do
      response =
        if method == :head do
          "HTTP/1.1 200 OK\r\nContent-Length: 999\r\nConnection: close\r\n\r\n"
        else
          "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"
        end

      {port, server} = start_capture_server([response])

      request = %Request{
        method: method,
        url: "http://127.0.0.1:#{port}/v2/"
      }

      assert {:ok, %Response{body: ""}} =
               Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)

      assert_receive {:captured_request, 0, request_line, headers, ""}
      assert String.starts_with?(request_line, method |> to_string() |> String.upcase())

      if method in [:post, :put, :patch] do
        assert headers["content-length"] == "0"
      end

      Task.await(server)
    end
  end

  test "sends replayable iodata with a computed content length" do
    {port, server} =
      start_capture_server([
        "HTTP/1.1 201 Created\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
      ])

    request = %Request{
      method: :put,
      url: "http://127.0.0.1:#{port}/v2/team/app/manifests/latest",
      body: {:iodata, ["manifest", "-", "bytes"]}
    }

    assert {:ok, %Response{status: 201}} =
             Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)

    assert_receive {:captured_request, 0, "PUT " <> _, headers, "manifest-bytes"}
    assert headers["content-length"] == "14"
    refute Map.has_key?(headers, "transfer-encoding")
    Task.await(server)
  end

  test "streams an unknown-length request with chunked framing" do
    {port, server} =
      start_capture_server([
        "HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
      ])

    chunks = Stream.map([["abc"], ["def"]], & &1)

    request = %Request{
      method: :patch,
      url: "http://127.0.0.1:#{port}/v2/team/app/blobs/uploads/session",
      body: {:stream, chunks}
    }

    assert {:ok, %Response{status: 202}} =
             Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)

    assert_receive {:captured_request, 0, "PATCH " <> _, headers, "abcdef"}
    assert headers["transfer-encoding"] == "chunked"
    refute Map.has_key?(headers, "content-length")
    Task.await(server)
  end

  test "invokes a body factory again for a preserving redirect" do
    {destination_port, destination_server} =
      start_capture_server([
        "HTTP/1.1 201 Created\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
      ])

    {source_port, source_server} =
      start_capture_server([
        [
          "HTTP/1.1 307 Temporary Redirect\r\n",
          "Location: http://127.0.0.1:#{destination_port}/upload\r\n",
          "Content-Length: 0\r\n",
          "Connection: close\r\n\r\n"
        ]
      ])

    test_process = self()

    request = %Request{
      method: :put,
      url: "http://127.0.0.1:#{source_port}/upload",
      body:
        {:factory,
         fn ->
           send(test_process, :body_factory_invoked)
           ["payload"]
         end},
      content_length: 7
    }

    assert {:ok, %Response{status: 201}} =
             Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)

    assert_receive :body_factory_invoked
    assert_receive :body_factory_invoked
    assert_receive {:captured_request, 0, "PUT " <> _, _headers, "payload"}
    assert_receive {:captured_request, 0, "PUT " <> _, _headers, "payload"}
    Task.await(source_server)
    Task.await(destination_server)
  end

  test "refuses to replay a one-shot stream across a preserving redirect" do
    {port, server} =
      start_capture_server([
        [
          "HTTP/1.1 308 Permanent Redirect\r\n",
          "Location: http://127.0.0.1:1/upload\r\n",
          "Content-Length: 0\r\n",
          "Connection: close\r\n\r\n"
        ]
      ])

    request = %Request{
      method: :put,
      url: "http://127.0.0.1:#{port}/upload",
      body: {:stream, ["payload"]},
      content_length: 7
    }

    assert {:error, :non_replayable_body} =
             Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)

    assert_receive {:captured_request, 0, "PUT " <> _, _headers, "payload"}
    Task.await(server)
  end

  test "changes POST to bodyless GET for a 303 redirect" do
    {destination_port, destination_server} =
      start_capture_server([
        "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"
      ])

    {source_port, source_server} =
      start_capture_server([
        [
          "HTTP/1.1 303 See Other\r\n",
          "Location: http://127.0.0.1:#{destination_port}/result\r\n",
          "Content-Length: 0\r\n",
          "Connection: close\r\n\r\n"
        ]
      ])

    request = %Request{
      method: :post,
      url: "http://127.0.0.1:#{source_port}/upload",
      body: {:iodata, "payload"}
    }

    assert {:ok, %Response{status: 204}} =
             Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)

    assert_receive {:captured_request, 0, "POST " <> _, _headers, "payload"}
    assert_receive {:captured_request, 0, "GET /result " <> _, headers, ""}
    refute Map.has_key?(headers, "content-length")
    refute Map.has_key?(headers, "transfer-encoding")
    Task.await(source_server)
    Task.await(destination_server)
  end

  test "rejects an iodata length mismatch before connecting" do
    request = %Request{
      method: :put,
      url: "http://127.0.0.1:1/upload",
      body: {:iodata, "payload"},
      content_length: 3
    }

    assert {:error, {:invalid_body_length, %{actual: 7, expected: 3}}} =
             Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)
  end

  test "rejects an invalid stream before connecting" do
    request = %Request{
      method: :put,
      url: "http://127.0.0.1:1/upload",
      body: {:stream, :not_enumerable}
    }

    assert {:error, {:invalid_request, :body}} =
             Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)
  end

  test "classifies body contract failures as non-retryable" do
    refute Transport.retryable_error?(:non_replayable_body)
    refute Transport.retryable_error?({:invalid_request, :body})
    refute Transport.retryable_error?({:invalid_body_length, %{expected: 1, actual: 2}})
  end

  defp start_capture_server(responses) do
    test_process = self()

    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        packet: :line,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, {_address, port}} = :inet.sockname(listener)

    server =
      Task.async(fn ->
        responses
        |> Enum.with_index()
        |> Enum.each(fn {response, index} ->
          {:ok, socket} = :gen_tcp.accept(listener, 2_000)
          {:ok, request_line} = :gen_tcp.recv(socket, 0, 2_000)
          {:ok, headers} = read_headers(socket, %{})
          {:ok, body} = read_body(socket, headers)

          send(
            test_process,
            {:captured_request, index, trim_line(request_line), headers, body}
          )

          :ok = :gen_tcp.send(socket, response)
          :gen_tcp.close(socket)
        end)

        :gen_tcp.close(listener)
      end)

    {port, server}
  end

  defp read_headers(socket, headers) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, "\r\n"} ->
        {:ok, headers}

      {:ok, line} ->
        [name, value] = String.split(trim_line(line), ":", parts: 2)
        read_headers(socket, Map.put(headers, String.downcase(name), String.trim(value)))

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_body(socket, %{"content-length" => value}) do
    :ok = :inet.setopts(socket, packet: :raw)
    {length, ""} = Integer.parse(value)
    read_exact(socket, length, [])
  end

  defp read_body(socket, %{"transfer-encoding" => "chunked"}) do
    read_chunks(socket, [])
  end

  defp read_body(_socket, _headers), do: {:ok, ""}

  defp read_chunks(socket, chunks) do
    :ok = :inet.setopts(socket, packet: :line)
    {:ok, size_line} = :gen_tcp.recv(socket, 0, 2_000)
    {size, ""} = size_line |> trim_line() |> Integer.parse(16)

    if size == 0 do
      {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}
    else
      :ok = :inet.setopts(socket, packet: :raw)
      {:ok, chunk} = read_exact(socket, size, [])
      {:ok, "\r\n"} = read_exact(socket, 2, [])
      read_chunks(socket, [chunk | chunks])
    end
  end

  defp read_exact(_socket, 0, chunks) do
    {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}
  end

  defp read_exact(socket, remaining, chunks) do
    case :gen_tcp.recv(socket, remaining, 2_000) do
      {:ok, chunk} ->
        read_exact(socket, remaining - byte_size(chunk), [chunk | chunks])

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp trim_line(line), do: String.trim_trailing(line, "\r\n")
end
