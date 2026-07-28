defmodule Regc.Oci.Transport.StreamTest do
  use ExUnit.Case, async: false

  alias Regc.Oci.Transport
  alias Regc.Oci.Transport.{Reader, Request, Response}

  import Regc.HttpTestServer

  test "returns before a content-length body completes and reads incrementally" do
    {port, server} = start_gated_server("hello", "world")

    request = streaming_request(port)

    assert {:ok, %Response{body: %Reader{} = reader, close: close}} =
             Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)

    assert_receive {:stream_prefix_sent, server_pid}
    assert Reader.read(reader, 5) == {:ok, "hello"}

    monitor = Process.monitor(reader.pid)
    send(server_pid, :send_stream_rest)

    assert reader |> Enum.to_list() |> IO.iodata_to_binary() == "world"
    assert_receive {:DOWN, ^monitor, :process, _, :normal}
    assert close.() == :ok
    Task.await(server)
  end

  test "parses chunked bodies incrementally and closes when enumeration halts" do
    {port, server} =
      start_server([
        "HTTP/1.1 200 OK\r\n",
        "Transfer-Encoding: chunked\r\n",
        "Connection: close\r\n\r\n",
        "5\r\nhello\r\n",
        "5\r\nworld\r\n",
        "0\r\n\r\n"
      ])

    assert {:ok, %Response{body: %Reader{} = reader}} =
             Transport.Http.request(streaming_request(port),
               timeout: 2_000,
               connect_timeout: 2_000
             )

    monitor = Process.monitor(reader.pid)
    assert Enum.take(reader, 1) == ["hello"]
    assert_receive {:DOWN, ^monitor, :process, _, :normal}
    Task.await(server)
  end

  test "supports explicit close before consuming the body" do
    {port, server} = start_gated_server("hello", "world")

    assert {:ok, %Response{body: %Reader{} = reader, close: close}} =
             Transport.Http.request(streaming_request(port),
               timeout: 2_000,
               connect_timeout: 2_000
             )

    assert_receive {:stream_prefix_sent, server_pid}
    monitor = Process.monitor(reader.pid)
    assert close.() == :ok
    assert_receive {:DOWN, ^monitor, :process, _, :normal}

    send(server_pid, :send_stream_rest)
    Task.await(server)
  end

  test "keeps a reader alive when the request task hands it to another process" do
    {port, server} =
      start_server([
        "HTTP/1.1 200 OK\r\n",
        "Content-Length: 7\r\n",
        "Connection: close\r\n\r\n",
        "payload"
      ])

    task =
      Task.async(fn ->
        Transport.Http.request(streaming_request(port),
          timeout: 2_000,
          connect_timeout: 2_000
        )
      end)

    assert {:ok, %Response{body: %Reader{} = reader}} = Task.await(task)
    assert Process.alive?(reader.pid)
    assert Enum.to_list(reader) == ["payload"]
    Task.await(server)
  end

  test "expires an abandoned reader at the original request deadline" do
    {port, server} = start_gated_server("", "payload")

    assert {:ok, %Response{body: %Reader{} = reader}} =
             Transport.Http.request(streaming_request(port),
               timeout: 50,
               connect_timeout: 2_000
             )

    assert_receive {:stream_prefix_sent, server_pid}
    Process.sleep(75)
    assert Reader.read(reader) == {:error, :deadline_exceeded}
    assert Reader.close(reader) == :ok

    send(server_pid, :send_stream_rest)
    Task.await(server)
  end

  test "surfaces a premature content-length close" do
    {port, server} =
      start_server([
        "HTTP/1.1 200 OK\r\n",
        "Content-Length: 10\r\n",
        "Connection: close\r\n\r\n",
        "short"
      ])

    assert {:ok, %Response{body: %Reader{} = reader}} =
             Transport.Http.request(streaming_request(port),
               timeout: 2_000,
               connect_timeout: 2_000
             )

    assert Reader.read(reader, 10) == {:error, :closed}
    assert Reader.close(reader) == :ok
    Task.await(server)
  end

  test "raises a structured stream error during enumeration" do
    {port, server} =
      start_server([
        "HTTP/1.1 200 OK\r\n",
        "Content-Length: 10\r\n",
        "Connection: close\r\n\r\n",
        "short"
      ])

    assert {:ok, %Response{body: %Reader{} = reader}} =
             Transport.Http.request(streaming_request(port),
               timeout: 2_000,
               connect_timeout: 2_000
             )

    assert_raise Reader.Error, ~r/transport stream failed: :closed/, fn ->
      Enum.to_list(reader)
    end

    Task.await(server)
  end

  test "streams a close-delimited response" do
    {port, server} =
      start_server([
        "HTTP/1.1 200 OK\r\n",
        "Connection: close\r\n\r\n",
        "close-delimited"
      ])

    assert {:ok, %Response{body: %Reader{} = reader}} =
             Transport.Http.request(streaming_request(port),
               timeout: 2_000,
               connect_timeout: 2_000
             )

    assert reader |> Enum.to_list() |> IO.iodata_to_binary() == "close-delimited"
    Task.await(server)
  end

  defp streaming_request(port) do
    %Request{
      method: :get,
      url: "http://127.0.0.1:#{port}/blob",
      response_mode: :stream
    }
  end

  defp start_gated_server(prefix, rest) do
    test_process = self()
    total_length = byte_size(prefix) + byte_size(rest)

    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, {_address, port}} = :inet.sockname(listener)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 2_000)
        {:ok, _request} = :gen_tcp.recv(socket, 0, 2_000)

        :ok =
          :gen_tcp.send(socket, [
            "HTTP/1.1 200 OK\r\n",
            "Content-Length: #{total_length}\r\n",
            "Connection: close\r\n\r\n",
            prefix
          ])

        send(test_process, {:stream_prefix_sent, self()})

        receive do
          :send_stream_rest ->
            _ = :gen_tcp.send(socket, rest)
        after
          2_000 ->
            :ok
        end

        :gen_tcp.close(socket)
        :gen_tcp.close(listener)
      end)

    {port, server}
  end
end
