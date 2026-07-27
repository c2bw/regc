defmodule Regc.Oci.Transport.Http.SyntaxTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.Transport.Request
  alias Regc.Oci.Transport.Http.{RequestEncoder, Syntax}

  test "parses status lines and response headers without socket IO" do
    assert {:ok, 206} = Syntax.parse_status("HTTP/1.1 206 Partial Content\r\n")
    assert {:error, :invalid_status_line} = Syntax.parse_status("HTTP/2 200 OK\r\n")

    assert {:ok, "content-type", "application/json"} =
             Syntax.parse_header("Content-Type:\t application/json \r\n")

    assert {:error, :invalid_response_header} = Syntax.parse_header("invalid\r\n")
  end

  test "parses body framing metadata" do
    assert Syntax.parse_content_length(%{}) == :none
    assert Syntax.parse_content_length(%{"content-length" => "12"}) == {:ok, 12}
    assert Syntax.parse_content_length(%{"content-length" => "+12"}) == :invalid

    assert Syntax.chunked?(" Chunked ")
    refute Syntax.chunked?("gzip, chunked")

    assert Syntax.parse_chunk_size("a;extension=value\r\n") == {:ok, 10}
    assert Syntax.parse_chunk_size("+a\r\n") == {:error, :invalid_chunk_size}
  end

  test "validates URLs and serializes safe HTTP requests" do
    assert {:ok, uri} =
             RequestEncoder.parse_url("https://registry.example.com/v2/app?tag=latest")

    request = %Request{
      method: :get,
      url: URI.to_string(uri),
      headers: [{"Host", "ignored.example.com"}, {"accept", "application/json"}]
    }

    encoded = request |> RequestEncoder.encode(uri) |> IO.iodata_to_binary()

    assert encoded =~ "GET /v2/app?tag=latest HTTP/1.1\r\n"
    assert encoded =~ "host: registry.example.com\r\n"
    assert encoded =~ "accept: application/json\r\n"
    refute encoded =~ "ignored.example.com"

    assert {:error, {:invalid_url, _url}} =
             RequestEncoder.parse_url("https://user@example.com/path")

    assert_raise ArgumentError, fn ->
      RequestEncoder.encode(%{request | headers: [{"x-test", "unsafe\r\nvalue"}]}, uri)
    end

    for invalid_value <- ["unsafe\0value", "unsafe" <> <<0x7F>> <> "value"] do
      assert_raise ArgumentError, fn ->
        RequestEncoder.encode(%{request | headers: [{"x-test", invalid_value}]}, uri)
      end
    end

    assert_raise ArgumentError, fn ->
      RequestEncoder.encode(%{request | headers: [{"bad:name", "value"}]}, uri)
    end
  end
end
