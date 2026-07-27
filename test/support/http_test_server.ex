defmodule Regc.HttpTestServer do
  @moduledoc false

  def start_server(response) do
    {:ok, listen_socket} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, {_address, port}} = :inet.sockname(listen_socket)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listen_socket, 2_000)
        {:ok, _request} = :gen_tcp.recv(socket, 0, 2_000)
        :ok = :gen_tcp.send(socket, response)
        :gen_tcp.close(socket)
        :gen_tcp.close(listen_socket)
      end)

    {port, server}
  end

  def start_sequence_server(responses, test_process, tag) when is_list(responses) do
    {:ok, listen_socket} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, {_address, port}} = :inet.sockname(listen_socket)

    server =
      Task.async(fn ->
        responses
        |> Enum.with_index()
        |> Enum.each(fn {response, index} ->
          {:ok, socket} = :gen_tcp.accept(listen_socket, 2_000)
          {:ok, request} = :gen_tcp.recv(socket, 0, 2_000)
          send(test_process, {:sequence_request, tag, index, request})
          :ok = :gen_tcp.send(socket, response)
          :gen_tcp.close(socket)
        end)

        :gen_tcp.close(listen_socket)
      end)

    {port, server}
  end

  def start_server_after_signal(headers, body, test_process) do
    {:ok, listen_socket} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, {_address, port}} = :inet.sockname(listen_socket)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listen_socket, 2_000)
        {:ok, _request} = :gen_tcp.recv(socket, 0, 2_000)
        :ok = :gen_tcp.send(socket, headers)
        send(test_process, {:response_headers_sent, self()})

        receive do
          :send_body -> :ok
        after
          2_000 -> raise "test did not release response body"
        end

        _result = :gen_tcp.send(socket, body)
        :gen_tcp.close(socket)
        :gen_tcp.close(listen_socket)
      end)

    {port, server}
  end

  def start_unread_server(test_process) do
    {:ok, listen_socket} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, {_address, port}} = :inet.sockname(listen_socket)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listen_socket, 2_000)
        :ok = :inet.setopts(socket, recbuf: 1_024)
        send(test_process, {:unread_server_ready, self()})

        receive do
          :close -> :ok
        after
          2_000 -> :ok
        end

        :gen_tcp.close(socket)
        :gen_tcp.close(listen_socket)
      end)

    {port, server}
  end

  def start_stalled_tcp_server do
    {:ok, listen_socket} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        reuseaddr: true,
        ip: {0, 0, 0, 0}
      ])

    {:ok, {_address, port}} = :inet.sockname(listen_socket)

    server =
      Task.async(fn ->
        accept_until_closed(listen_socket, [], 0)
      end)

    {port, listen_socket, server}
  end

  def accept_until_closed(listen_socket, sockets, count) do
    case :gen_tcp.accept(listen_socket, 500) do
      {:ok, socket} ->
        accept_until_closed(listen_socket, [socket | sockets], count + 1)

      {:error, reason} when reason in [:closed, :einval] ->
        Enum.each(sockets, &:gen_tcp.close/1)
        count

      {:error, :timeout} ->
        Enum.each(sockets, &:gen_tcp.close/1)
        count
    end
  end
end
