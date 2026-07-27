defmodule Regc.Oci.Transport.HttpTimeoutTest do
  use ExUnit.Case, async: false

  alias Regc.Oci.Transport
  alias Regc.Oci.Transport.{Request, Response}
  import Regc.HttpTestServer

  test "passes binary hostnames to custom resolvers" do
    test_process = self()

    {port, server} =
      start_server([
        "HTTP/1.1 200 OK\r\n",
        "Content-Length: 2\r\n",
        "Connection: close\r\n\r\n",
        "ok"
      ])

    resolver = fn host, family when is_binary(host) ->
      send(test_process, {:resolved, host, family})

      case family do
        :inet6 -> {:error, :nxdomain}
        :inet -> {:ok, [{127, 0, 0, 1}]}
      end
    end

    request = %Request{
      method: :get,
      url: "http://binary-host.test:#{port}/manifest",
      max_body_bytes: 10
    }

    assert {:ok, %Response{status: 200, body: "ok"}} =
             Transport.Http.request(request,
               timeout: 2_000,
               connect_timeout: 2_000,
               resolver: resolver
             )

    assert_receive {:resolved, "binary-host.test", :inet6}
    assert_receive {:resolved, "binary-host.test", :inet}
    Task.await(server)
  end

  test "rejects invalid addresses returned by custom resolvers" do
    resolver = fn _host, _family -> {:ok, ["invalid-address"]} end

    request = %Request{
      method: :get,
      url: "http://invalid-address.test:1/manifest",
      max_body_bytes: 10
    }

    assert {:error, {:dns_error, %{reasons: reasons}} = error} =
             Transport.Http.request(request,
               timeout: 2_000,
               connect_timeout: 2_000,
               resolver: resolver
             )

    assert Enum.all?(
             reasons,
             &match?({:invalid_resolver_result, ["invalid-address"]}, &1)
           )

    refute Transport.retryable_error?(error)
  end

  test "isolates custom resolver throws and exits with an infinite timeout" do
    request = %Request{
      method: :get,
      url: "http://resolver-failure.test:1/manifest",
      max_body_bytes: 10
    }

    for {resolver, expected} <- [
          {fn _host, _family -> throw(:resolver_failed) end, {:throw, :resolver_failed}},
          {fn _host, _family -> exit(:resolver_failed) end, {:exit, :resolver_failed}}
        ] do
      assert {:error, ^expected} =
               Transport.Http.request(request,
                 timeout: :infinity,
                 connect_timeout: 2_000,
                 resolver: resolver
               )
    end
  end

  test "rejects timeout values above the VM limit" do
    request = %Request{
      method: :get,
      url: "http://127.0.0.1:1/manifest",
      max_body_bytes: 10
    }

    for option <- [:timeout, :connect_timeout] do
      assert {:error, {:invalid_option, ^option}} =
               Transport.Http.request(request, [{option, 0x1_0000_0000}])
    end
  end

  test "rejects control bytes in response status reasons" do
    for control <- [0x00, 0x0B, 0x7F] do
      {port, server} =
        start_server([
          "HTTP/1.1 200 safe",
          <<control>>,
          "unsafe\r\n",
          "Content-Length: 2\r\n",
          "Connection: close\r\n\r\n",
          "ok"
        ])

      request = %Request{
        method: :get,
        url: "http://127.0.0.1:#{port}/manifest",
        max_body_bytes: 10
      }

      assert {:error, :invalid_status_line} =
               Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)

      Task.await(server)
    end
  end

  test "rejects control bytes in response header values" do
    for control <- [0x00, 0x0B, 0x7F] do
      {port, server} =
        start_server([
          "HTTP/1.1 200 OK\r\n",
          "X-Test: safe",
          <<control>>,
          "unsafe\r\n",
          "Content-Length: 2\r\n",
          "Connection: close\r\n\r\n",
          "ok"
        ])

      request = %Request{
        method: :get,
        url: "http://127.0.0.1:#{port}/manifest",
        max_body_bytes: 10
      }

      assert {:error, :invalid_response_header} =
               Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)

      Task.await(server)
    end
  end

  test "includes hostname resolution in the total timeout" do
    test_process = self()

    resolver = fn _host, _family ->
      send(test_process, :resolver_started)

      receive do
        :release_resolver -> {:error, :nxdomain}
      end
    end

    request = %Request{
      method: :get,
      url: "http://slow.test:1/manifest",
      max_body_bytes: 10
    }

    client =
      Task.async(fn ->
        Transport.Http.request(request,
          timeout: 25,
          connect_timeout: 2_000,
          resolver: resolver
        )
      end)

    assert_receive :resolver_started, 1_000
    assert {:error, :timeout} = Task.await(client, 1_000)
  end

  test "includes request sending in the total timeout" do
    {port, server} = start_unread_server(self())
    server_pid = server.pid

    request = %Request{
      method: :get,
      url: "http://127.0.0.1:#{port}/manifest",
      headers: [{"x-padding", String.duplicate("x", 8 * 1024 * 1024)}],
      max_body_bytes: 0
    }

    client =
      Task.async(fn ->
        Transport.Http.request(request, timeout: 50, connect_timeout: 2_000)
      end)

    assert_receive {:unread_server_ready, ^server_pid}, 1_000
    assert {:error, :timeout} = Task.await(client, 500)

    send(server_pid, :close)
    Task.await(server, 1_000)
  end

  test "shares the total deadline across resolved address attempts" do
    {port, listener, server} = start_stalled_tcp_server()

    addresses = [
      {127, 0, 0, 1},
      {127, 0, 0, 2},
      {127, 0, 0, 3},
      {127, 0, 0, 4},
      {127, 0, 0, 5}
    ]

    resolver = fn _host, family ->
      case family do
        :inet6 -> {:error, :nxdomain}
        :inet -> {:ok, addresses}
      end
    end

    request = %Request{
      method: :get,
      url: "https://timeout.test:#{port}/manifest",
      max_body_bytes: 10
    }

    assert {:error, :timeout} =
             Transport.Http.request(request,
               timeout: 80,
               connect_timeout: 80,
               resolver: resolver
             )

    :gen_tcp.close(listener)
    accepted = Task.await(server, 1_000)

    assert accepted > 0
    assert accepted < length(addresses)
  end

  test "cancels a chunked response as soon as it exceeds the request limit" do
    {port, server} =
      start_server([
        "HTTP/1.1 200 OK\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Transfer-Encoding: chunked\r\n",
        "Connection: close\r\n\r\n",
        "8\r\n12345678\r\n",
        "8\r\nabcdefgh\r\n",
        "0\r\n\r\n"
      ])

    request = %Request{
      method: :get,
      url: "http://127.0.0.1:#{port}/blob",
      max_body_bytes: 10
    }

    assert {:error, {:body_too_large, %{actual: actual, limit: 10}}} =
             Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)

    assert actual > 10
    Task.await(server)
  end
end
