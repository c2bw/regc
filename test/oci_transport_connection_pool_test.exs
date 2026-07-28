defmodule Regc.Oci.Transport.ConnectionPoolTest do
  use ExUnit.Case, async: false

  alias Regc.Client.State
  alias Regc.Oci.Transport
  alias Regc.Oci.Transport.{Reader, Request, Response}

  test "reuses one HTTP/1.1 connection for buffered requests" do
    {port, server} =
      start_keepalive_server(
        [
          response("one"),
          response("two", "Connection: close\r\n")
        ],
        self()
      )

    state = start_state()
    request = buffered_request(port)
    options = transport_options(state)

    assert {:ok, %Response{body: "one"}} = Transport.Http.request(request, options)
    assert {:ok, %Response{body: "two"}} = Transport.Http.request(request, options)

    assert_receive {:accepted_connections, 1}
    assert_receive {:pooled_request, 0, headers}
    assert headers["connection"] == "keep-alive"
    assert_receive {:pooled_request, 1, _headers}
    Task.await(server)
  end

  test "returns a fully consumed streaming response connection to the pool" do
    {port, server} =
      start_keepalive_server(
        [
          response("streamed"),
          response("buffered", "Connection: close\r\n")
        ],
        self()
      )

    state = start_state()
    options = transport_options(state)

    stream_request = %{
      buffered_request(port)
      | response_mode: :stream,
        max_body_bytes: :infinity
    }

    assert {:ok, %Response{body: %Reader{} = reader}} =
             Transport.Http.request(stream_request, options)

    assert reader |> Enum.to_list() |> IO.iodata_to_binary() == "streamed"

    assert {:ok, %Response{body: "buffered"}} =
             Transport.Http.request(buffered_request(port), options)

    assert_receive {:accepted_connections, 1}
    assert_receive {:pooled_request, 0, _headers}
    assert_receive {:pooled_request, 1, _headers}
    Task.await(server)
  end

  test "closing an unread stream discards its connection" do
    {port, server} = start_abandoned_stream_server(self())
    state = start_state()
    options = transport_options(state)

    stream_request = %{
      buffered_request(port)
      | response_mode: :stream,
        max_body_bytes: :infinity
    }

    assert {:ok, %Response{body: %Reader{} = reader}} =
             Transport.Http.request(stream_request, options)

    assert :ok = Reader.close(reader)

    assert {:ok, %Response{body: "fresh"}} =
             Transport.Http.request(buffered_request(port), options)

    assert_receive :abandoned_connection_closed
    assert_receive {:accepted_connections, 2}
    Task.await(server)
  end

  defp start_state do
    {:ok, state} = State.start()
    on_exit(fn -> State.close(state) end)
    state
  end

  defp transport_options(state) do
    [
      client_state: state,
      timeout: 2_000,
      connect_timeout: 2_000,
      max_retries: 0
    ]
  end

  defp buffered_request(port) do
    %Request{
      method: :get,
      url: "http://127.0.0.1:#{port}/v2/",
      response_mode: {:buffer, 64}
    }
  end

  defp response(body, extra_headers \\ "") do
    [
      "HTTP/1.1 200 OK\r\n",
      "Content-Length: #{byte_size(body)}\r\n",
      extra_headers,
      "\r\n",
      body
    ]
  end

  defp start_keepalive_server(responses, test_process) do
    {:ok, listener} = listen()
    {:ok, {_address, port}} = :inet.sockname(listener)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 2_000)
        send(test_process, {:accepted_connections, 1})

        responses
        |> Enum.with_index()
        |> Enum.each(fn {server_response, index} ->
          {:ok, _request_line, headers} = read_request(socket)
          send(test_process, {:pooled_request, index, headers})
          :ok = :gen_tcp.send(socket, server_response)
        end)

        :gen_tcp.close(socket)
        :gen_tcp.close(listener)
      end)

    {port, server}
  end

  defp start_abandoned_stream_server(test_process) do
    {:ok, listener} = listen()
    {:ok, {_address, port}} = :inet.sockname(listener)

    server =
      Task.async(fn ->
        {:ok, first} = :gen_tcp.accept(listener, 2_000)
        {:ok, _request_line, _headers} = read_request(first)
        :ok = :gen_tcp.send(first, response("unread"))

        case :gen_tcp.recv(first, 0, 2_000) do
          {:error, :closed} -> send(test_process, :abandoned_connection_closed)
          other -> raise "expected abandoned connection to close, got: #{inspect(other)}"
        end

        {:ok, second} = :gen_tcp.accept(listener, 2_000)
        {:ok, _request_line, _headers} = read_request(second)
        :ok = :gen_tcp.send(second, response("fresh", "Connection: close\r\n"))
        send(test_process, {:accepted_connections, 2})

        :gen_tcp.close(second)
        :gen_tcp.close(listener)
      end)

    {port, server}
  end

  defp listen do
    :gen_tcp.listen(0, [
      :binary,
      active: false,
      packet: :line,
      reuseaddr: true,
      ip: {127, 0, 0, 1}
    ])
  end

  defp read_request(socket) do
    with {:ok, request_line} <- :gen_tcp.recv(socket, 0, 2_000),
         {:ok, headers} <- read_headers(socket, %{}) do
      {:ok, request_line, headers}
    end
  end

  defp read_headers(socket, headers) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, line} when line in ["\r\n", "\n"] ->
        {:ok, headers}

      {:ok, line} ->
        [name, value] =
          line
          |> String.trim_trailing()
          |> String.split(":", parts: 2)

        read_headers(
          socket,
          Map.put(headers, String.downcase(name), String.trim(value))
        )

      {:error, reason} ->
        {:error, reason}
    end
  end
end
