defmodule Regc.Oci.Transport.HttpRedirectTest do
  use ExUnit.Case, async: false

  alias Regc.Oci.Transport
  alias Regc.Oci.Transport.{Address, Request, Response}
  import Regc.HttpTestServer

  test "follows bounded redirects" do
    {destination_port, destination_server} =
      start_server([
        "HTTP/1.1 200 OK\r\n",
        "Content-Length: 5\r\n",
        "Connection: close\r\n\r\n",
        "hello"
      ])

    {port, redirect_server} =
      start_server([
        "HTTP/1.1 302 Found\r\n",
        "Location: http://127.0.0.1:#{destination_port}/redirected\r\n",
        "Content-Length: 0\r\n",
        "Connection: close\r\n\r\n"
      ])

    request = %Request{
      method: :get,
      url: "http://127.0.0.1:#{port}/blob",
      max_body_bytes: 10
    }

    assert {:ok,
            %Response{
              status: 200,
              body: "hello",
              request_url: request_url,
              source_address: {127, 0, 0, 1}
            }} = Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)

    assert request_url == "http://127.0.0.1:#{destination_port}/redirected"

    Task.await(redirect_server)
    Task.await(destination_server)
  end

  test "rejects redirect targets containing request-line control characters" do
    location = "http://127.0.0.1:1/next\tinjected"

    {port, server} =
      start_server([
        "HTTP/1.1 302 Found\r\n",
        "Location: ",
        location,
        "\r\n",
        "Content-Length: 0\r\n",
        "Connection: close\r\n\r\n"
      ])

    request = %Request{
      method: :get,
      url: "http://127.0.0.1:#{port}/manifest",
      max_body_bytes: 10
    }

    assert {:error, {:invalid_redirect, ^location}} =
             Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)

    Task.await(server)
  end

  test "rejects an invalid redirect limit before making a request" do
    request = %Request{
      method: :get,
      url: "http://127.0.0.1:1/blob",
      max_body_bytes: 10
    }

    assert {:error, {:invalid_option, :max_redirects}} =
             Transport.Http.request(request, max_redirects: "unbounded")
  end

  test "returns after non-success headers without buffering the response body" do
    test_process = self()

    {port, server} =
      start_server_after_signal(
        [
          "HTTP/1.1 500 Internal Server Error\r\n",
          "Content-Length: 1000000\r\n",
          "Connection: close\r\n\r\n"
        ],
        String.duplicate("x", 1_000_000),
        test_process
      )

    request = %Request{
      method: :get,
      url: "http://127.0.0.1:#{port}/manifest",
      max_body_bytes: 10
    }

    client =
      Task.async(fn ->
        Transport.Http.request(request, timeout: 2_000, connect_timeout: 2_000)
      end)

    assert_receive {:response_headers_sent, server_pid}, 1_000

    assert {:ok, %Response{status: 500, body: ""}} =
             Task.await(client, 500)

    send(server_pid, :send_body)
    Task.await(server)
  end

  test "classifies resolved hostname redirects from public to private space" do
    resolver = fn host, family ->
      case {to_string(host), family} do
        {_host, :inet6} ->
          {:error, :nxdomain}

        {"public.test", :inet} ->
          {:ok, [{93, 184, 216, 34}]}

        {"private.test", :inet} ->
          {:ok, [{10, 0, 0, 1}]}
      end
    end

    assert {:ok, public_addresses} = Address.resolve("public.test", resolver)
    assert {:ok, private_addresses} = Address.resolve("private.test", resolver)
    assert Address.scope(public_addresses) == :public
    assert Address.scope(private_addresses) == :private
    assert Address.public_to_private?(public_addresses, private_addresses)
  end

  test "classifies non-global and special-use addresses as private redirect targets" do
    special_use_addresses = [
      {198, 18, 0, 1},
      {198, 51, 100, 1},
      {224, 0, 0, 1},
      {240, 0, 0, 1},
      {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 1},
      {0x2002, 0, 0, 0, 0, 0, 0, 1},
      {0x3FFF, 0, 0, 0, 0, 0, 0, 1},
      {0xFF02, 0, 0, 0, 0, 0, 0, 1}
    ]

    for address <- special_use_addresses do
      assert Address.scope([address]) == :private
      assert Address.public_to_private?([{93, 184, 216, 34}], [address])
    end

    assert Address.scope([{0x2606, 0x4700, 0x4700, 0, 0, 0, 0, 0x1111}]) == :public
    assert Address.scope([]) == :private
  end

  test "classifies NAT64 addresses by their embedded IPv4 destination" do
    public_nat64 = {0x0064, 0xFF9B, 0, 0, 0, 0, 0x5DB8, 0xD822}
    private_nat64 = {0x0064, 0xFF9B, 0, 0, 0, 0, 0x0A00, 0x0001}

    assert Address.scope([public_nat64]) == :public
    assert Address.scope([private_nat64]) == :private
    assert Address.public_to_private?([public_nat64], [{10, 0, 0, 1}])
  end

  test "classifies deterministic transport policy errors as non-retryable" do
    refute Transport.retryable_error?({:private_redirect, "private.test"})
    refute Transport.retryable_error?({:redirect_loop, "https://registry.test/v2"})
    refute Transport.retryable_error?(:invalid_body_framing)

    refute Transport.retryable_error?({:tls_alert, {:unknown_ca, ~c"certificate rejected"}})

    refute Transport.retryable_error?(
             {:tls_alert, {:handshake_failure, ~c"{bad_cert,hostname_check_failed}"}}
           )

    refute Transport.retryable_error?({:bad_cert, :hostname_check_failed})
    refute Transport.retryable_error?({:tls_alert, {:protocol_version, ~c"unsupported"}})
    refute Transport.retryable_error?({:invalid_resolver_result, :malformed})

    refute Transport.retryable_error?(
             {:dns_error,
              %{
                host: "registry.test",
                reasons: [{:invalid_resolver_result, :malformed}, :nxdomain]
              }}
           )

    assert Transport.retryable_error?(:timeout)
    assert Transport.retryable_error?({:dns_error, %{host: "registry.test"}})
    assert Transport.retryable_error?({:tls_alert, {:internal_error, ~c"temporary failure"}})
  end
end
