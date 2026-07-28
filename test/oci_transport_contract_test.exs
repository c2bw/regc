defmodule Regc.Oci.Transport.ContractTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.Transport.{Request, Response}

  test "represents every registry method and request body form" do
    for method <- [:head, :get, :post, :put, :patch, :delete] do
      assert %Request{method: ^method} =
               %Request{
                 method: method,
                 url: "https://registry.example/v2/",
                 body: :none
               }
    end

    bodies = [
      :none,
      {:iodata, ["hello", " ", "world"]},
      {:stream, Stream.map([1, 2], &Integer.to_string/1)},
      {:factory, fn -> ["fresh"] end}
    ]

    for body <- bodies do
      assert %Request{body: ^body} =
               %Request{
                 method: :put,
                 url: "https://registry.example/v2/repo/manifests/latest",
                 body: body
               }
    end
  end

  test "maps the legacy response limit to buffered mode" do
    request = %Request{
      method: :get,
      url: "https://registry.example/v2/",
      max_body_bytes: 1024
    }

    assert Request.response_mode(request) == {:buffer, 1024}
  end

  test "prefers an explicit buffered or streaming response mode" do
    buffered = %Request{
      method: :get,
      url: "https://registry.example/v2/",
      max_body_bytes: 1,
      response_mode: {:buffer, 2048}
    }

    streamed = %{buffered | response_mode: :stream}

    assert Request.response_mode(buffered) == {:buffer, 2048}
    assert Request.response_mode(streamed) == :stream
  end

  test "classifies body replayability" do
    assert Request.replayable?(:none)
    assert Request.replayable?({:iodata, ["data"]})
    assert Request.replayable?({:factory, fn -> ["data"] end})
    refute Request.replayable?({:stream, ["data"]})

    assert Request.replayable?(%Request{
             method: :put,
             url: "https://registry.example/v2/repo/manifests/latest",
             body: {:iodata, "manifest"}
           })
  end

  test "response carries stream lifecycle and metadata fields" do
    close = fn -> :ok end

    response = %Response{
      status: 200,
      body: Stream.map(["chunk"], & &1),
      close: close,
      metadata: %{warnings: []}
    }

    assert response.close.() == :ok
    assert response.metadata == %{warnings: []}
  end
end
