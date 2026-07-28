defmodule Regc.BlobUploadTest do
  use ExUnit.Case, async: true

  alias Regc.{Blob, Client, Credential}
  alias Regc.Blob.Upload
  alias Regc.Oci.Digest
  alias Regc.Oci.Transport.{Request, Response}

  @repository "registry.example/team/app"

  test "starts, chunks, queries, finalizes, and cancels an authenticated upload" do
    test_process = self()

    transport = fn request ->
      send(test_process, {:request, request})

      cond do
        String.starts_with?(request.url, "https://auth.example/token") ->
          {:ok,
           %Response{
             status: 200,
             body: JSON.encode!(%{"token" => "upload-token"}),
             headers: %{}
           }}

        request.method == :post and
            {"authorization", "Bearer upload-token"} not in request.headers ->
          {:ok,
           %Response{
             status: 401,
             body: "",
             headers: %{
               "www-authenticate" =>
                 ~s(Bearer realm="https://auth.example/token",service="registry.example")
             }
           }}

        request.method == :post ->
          {:ok,
           %Response{
             status: 202,
             body: "",
             headers: %{
               "location" => "/v2/team/app/blobs/uploads/session",
               "docker-upload-uuid" => "session",
               "oci-chunk-min-length" => "3"
             }
           }}

        request.method == :patch ->
          {:ok,
           %Response{
             status: 202,
             body: "",
             headers: %{
               "location" => "/v2/team/app/blobs/uploads/session?state=next",
               "range" => "0-2",
               "docker-upload-uuid" => "session"
             }
           }}

        request.method == :get ->
          {:ok,
           %Response{
             status: 204,
             body: "",
             headers: %{"range" => "bytes=0-2"}
           }}

        request.method == :put ->
          digest =
            request.url
            |> URI.parse()
            |> Map.fetch!(:query)
            |> URI.decode_query()
            |> Map.fetch!("digest")

          {:ok,
           %Response{
             status: 201,
             body: "",
             headers: %{"docker-content-digest" => digest}
           }}

        request.method == :delete ->
          {:ok, %Response{status: 202, body: "", headers: %{}}}
      end
    end

    client =
      Client.new(
        credentials: %{
          "registry.example" => Credential.new(username: "user", password: "password")
        },
        transport: transport,
        max_retries: 0
      )

    assert {:ok, upload} = Upload.start(client, @repository)
    assert upload.location == "https://registry.example/v2/team/app/blobs/uploads/session"
    assert upload.uuid == "session"
    assert upload.offset == 0
    assert upload.min_chunk_size == 3

    assert {:ok, upload} = Upload.chunk(client, upload, "abc")
    assert upload.offset == 3
    assert upload.location =~ "state=next"

    assert {:ok, status_upload} = Upload.status(client, upload)
    assert status_upload.offset == 3

    digest = Digest.compute("abc")

    assert {:ok, descriptor} =
             Upload.finalize(client, status_upload, digest)

    assert descriptor.digest == digest
    assert descriptor.size == 3
    assert descriptor.media_type == "application/octet-stream"

    assert :ok = Upload.cancel(client, upload)

    assert_receive {:request, %Request{method: :post}}
    assert_receive {:request, %Request{method: :get, url: token_url}}
    assert token_url =~ "scope=repository%3Ateam%2Fapp%3Apull%2Cpush"

    assert_receive {:request,
                    %Request{
                      method: :post,
                      headers: post_headers
                    }}

    assert {"authorization", "Bearer upload-token"} in post_headers

    assert_receive {:request,
                    %Request{
                      method: :patch,
                      body: {:iodata, "abc"},
                      content_length: 3,
                      headers: patch_headers
                    }}

    assert {"authorization", "Bearer upload-token"} in patch_headers
    assert {"content-range", "0-2"} in patch_headers

    assert_receive {:request, %Request{method: :get, headers: status_headers}}
    assert {"authorization", "Bearer upload-token"} in status_headers

    assert_receive {:request, %Request{method: :put, url: finalize_url}}
    finalize_query = finalize_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert finalize_query["state"] == "next"
    assert finalize_query["digest"] == digest

    assert_receive {:request, %Request{method: :delete}}
    refute_receive {:request, _request}
  end

  test "rejects local offset mismatches before sending a chunk" do
    client =
      Client.new(transport: fn _request -> flunk("mismatched chunk must not be sent") end)

    upload = upload_fixture(offset: 4)

    assert {:error,
            %Regc.Error{
              code: :upload_offset_mismatch,
              details: %{actual: 3, expected: 4}
            }} =
             Upload.chunk(client, upload, "chunk", offset: 3)
  end

  test "does not send upstream authorization to a cross-origin upload location" do
    test_process = self()

    transport = fn request ->
      send(test_process, {:cross_origin_request, request})

      case request.method do
        :post ->
          {:ok,
           %Response{
             status: 202,
             body: "",
             source_address: {93, 184, 216, 34},
             headers: %{"location" => "https://uploads.example/session"}
           }}

        :patch ->
          {:ok,
           %Response{
             status: 202,
             body: "",
             headers: %{"range" => "0-2"}
           }}
      end
    end

    resolver = fn
      "uploads.example", :inet -> {:ok, [{93, 184, 216, 35}]}
      _host, _family -> {:ok, []}
    end

    client =
      Client.new(
        credentials: %{
          "registry.example" => Credential.new(registry_token: "upstream-token")
        },
        transport: transport,
        resolver: resolver,
        max_retries: 0
      )

    assert {:ok, upload} = Upload.start(client, @repository)
    assert upload.location == "https://uploads.example/session"

    assert {:ok, _upload} = Upload.chunk(client, upload, "abc")

    assert_receive {:cross_origin_request, %Request{method: :post, headers: post_headers}}

    assert {"authorization", "Bearer upstream-token"} in post_headers

    assert_receive {:cross_origin_request, %Request{method: :patch, headers: patch_headers}}

    refute Enum.any?(patch_headers, fn {name, _value} ->
             String.downcase(name) == "authorization"
           end)
  end

  test "rejects a public-to-private upload location" do
    resolver = fn
      "private.example", :inet -> {:ok, [{10, 0, 0, 1}]}
      _host, _family -> {:ok, []}
    end

    client =
      Client.new(
        transport: fn _request ->
          {:ok,
           %Response{
             status: 202,
             body: "",
             source_address: {93, 184, 216, 34},
             headers: %{"location" => "https://private.example/session"}
           }}
        end,
        resolver: resolver,
        max_retries: 0
      )

    assert {:error,
            %Regc.Error{
              code: :invalid_upload_location,
              cause: {:private_redirect, "private.example"}
            }} = Upload.start(client, @repository)
  end

  test "permits a configured plain HTTP upload endpoint" do
    resolver = fn
      "uploads.example", :inet -> {:ok, [{93, 184, 216, 35}]}
      _host, _family -> {:ok, []}
    end

    client =
      Client.new(
        hosts: %{
          "upload-gateway" => [
            hostname: "uploads.example",
            tls: :disabled
          ]
        },
        transport: fn _request ->
          {:ok,
           %Response{
             status: 202,
             body: "",
             source_address: {93, 184, 216, 34},
             headers: %{"location" => "http://uploads.example/session"}
           }}
        end,
        resolver: resolver,
        max_retries: 0
      )

    assert {:ok, upload} = Upload.start(client, @repository)
    assert upload.location == "http://uploads.example/session"
    assert upload.endpoint.registry == "upload-gateway"
    assert upload.endpoint.host.tls == :disabled
  end

  test "mounts and deletes blobs with write authorization" do
    body = "blob"

    descriptor = %Regc.Oci.Descriptor{
      media_type: "application/octet-stream",
      digest: Digest.compute(body),
      size: byte_size(body)
    }

    test_process = self()

    client =
      Client.new(
        credentials: {:bearer, "write-token"},
        transport: fn request ->
          send(test_process, {:write_request, request})

          status = if request.method == :post, do: 201, else: 202
          {:ok, %Response{status: status, body: "", headers: %{}}}
        end,
        max_retries: 0
      )

    assert :ok =
             Blob.mount(
               client,
               "registry.example/team/target",
               "registry.example/team/source",
               descriptor
             )

    assert_receive {:write_request,
                    %Request{
                      method: :post,
                      url: mount_url,
                      metadata: %{auth_scopes: scopes},
                      headers: mount_headers
                    }}

    mount_query = mount_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert mount_query["mount"] == descriptor.digest
    assert mount_query["from"] == "team/source"

    assert Enum.sort(scopes) ==
             Enum.sort(["repository:team/target:pull,push", "repository:team/source:pull"])

    assert {"authorization", "Bearer write-token"} in mount_headers

    assert :ok = Blob.delete(client, "registry.example/team/target", descriptor)

    assert_receive {:write_request,
                    %Request{
                      method: :delete,
                      url: delete_url,
                      retry_policy: :idempotent,
                      headers: delete_headers
                    }}

    assert delete_url =~ "/v2/team/target/blobs/sha256%3A"
    assert {"authorization", "Bearer write-token"} in delete_headers
  end

  test "cancels the upload session returned by a rejected mount" do
    descriptor = %Regc.Oci.Descriptor{
      media_type: "application/octet-stream",
      digest: Digest.compute("blob"),
      size: 4
    }

    test_process = self()

    client =
      Client.new(
        transport: fn request ->
          send(test_process, {:mount_fallback_request, request})

          case request.method do
            :post ->
              {:ok,
               %Response{
                 status: 202,
                 body: "",
                 headers: %{
                   "location" => "/v2/team/target/blobs/uploads/session",
                   "docker-upload-uuid" => "session"
                 }
               }}

            :delete ->
              {:ok, %Response{status: 202, body: "", headers: %{}}}
          end
        end,
        max_retries: 0
      )

    assert {:error,
            %Regc.Error{
              code: :mount_unsupported,
              details: %{uuid: "session"}
            }} =
             Blob.mount(
               client,
               "registry.example/team/target",
               "registry.example/team/source",
               descriptor
             )

    assert_receive {:mount_fallback_request, %Request{method: :post}}
    assert_receive {:mount_fallback_request, %Request{method: :delete}}
  end

  test "uploads a replayable binary monolithically" do
    body = "monolithic-blob"
    test_process = self()
    progress = fn event -> send(test_process, {:progress, event}) end

    client =
      Client.new(
        credentials: {:bearer, "push-token"},
        transport: fn request ->
          send(test_process, {:monolithic_request, request})

          case request.method do
            :post ->
              {:ok,
               %Response{
                 status: 202,
                 body: "",
                 headers: %{"location" => "/upload/session"}
               }}

            :put ->
              {:ok,
               %Response{
                 status: 201,
                 body: "",
                 headers: %{
                   "docker-content-digest" => Digest.compute(body)
                 }
               }}
          end
        end,
        max_retries: 0
      )

    assert {:ok, descriptor} =
             Blob.put(client, @repository, body, progress: progress)

    assert descriptor.digest == Digest.compute(body)
    assert descriptor.size == byte_size(body)

    assert_receive {:monolithic_request, %Request{method: :post, url: mount_url}}
    assert URI.decode_query(URI.parse(mount_url).query)["mount"] == descriptor.digest

    assert_receive {:monolithic_request,
                    %Request{
                      method: :put,
                      body: {:iodata, ^body},
                      content_length: body_size,
                      retry_policy: :idempotent,
                      url: put_url
                    }}

    assert body_size == byte_size(body)
    assert URI.decode_query(URI.parse(put_url).query)["digest"] == descriptor.digest

    assert_receive {:progress, %{event: :started, current: 0}}
    assert_receive {:progress, %{event: :finished, current: ^body_size, total: ^body_size}}
  end

  test "rejects malformed descriptor structs before starting an upload" do
    invalid = %Regc.Oci.Descriptor{
      media_type: "not a media type",
      digest: "sha256:invalid",
      size: -1
    }

    client =
      Client.new(transport: fn _request -> flunk("invalid descriptor must not be sent") end)

    assert {:error,
            %Regc.Error{
              code: :invalid_descriptor,
              cause: :invalid_media_type
            }} = Blob.put(client, @repository, "blob", descriptor: invalid)
  end

  test "does not replay a one-shot monolithic stream after an authentication challenge" do
    body = "payload"

    descriptor = %Regc.Oci.Descriptor{
      media_type: "application/octet-stream",
      digest: Digest.compute(body),
      size: byte_size(body)
    }

    test_process = self()

    client =
      Client.new(
        credentials: Credential.new(username: "user", password: "password"),
        transport: fn request ->
          send(test_process, {:one_shot_request, request})

          case request.method do
            :post ->
              {:ok,
               %Response{
                 status: 202,
                 body: "",
                 headers: %{"location" => "/upload/session"}
               }}

            :put ->
              {:ok,
               %Response{
                 status: 401,
                 body: "",
                 headers: %{"www-authenticate" => ~s(Basic realm="registry")}
               }}

            :delete ->
              {:ok, %Response{status: 202, body: "", headers: %{}}}
          end
        end,
        max_retries: 0
      )

    assert {:error,
            %Regc.Error{
              code: :non_replayable_body,
              cause: :non_replayable_body
            }} =
             Blob.put(
               client,
               @repository,
               {:stream, Stream.map([body], & &1)},
               descriptor: descriptor,
               mode: :monolithic
             )

    assert_receive {:one_shot_request, %Request{method: :post}}
    assert_receive {:one_shot_request, %Request{method: :put, body: {:stream, _stream}}}
    assert_receive {:one_shot_request, %Request{method: :delete}}
    refute_receive {:one_shot_request, %Request{method: :put}}
  end

  test "cancels the latest rotated upload location after source verification fails" do
    body = "abc"

    descriptor = %Regc.Oci.Descriptor{
      media_type: "application/octet-stream",
      digest: Digest.compute("different"),
      size: byte_size(body)
    }

    test_process = self()

    client =
      Client.new(
        transport: fn request ->
          send(test_process, {:mismatch_request, request})

          case request.method do
            :post ->
              {:ok,
               %Response{
                 status: 202,
                 body: "",
                 headers: %{"location" => "/upload/original"}
               }}

            :patch ->
              {:ok,
               %Response{
                 status: 202,
                 body: "",
                 headers: %{
                   "location" => "/upload/rotated",
                   "range" => "0-2"
                 }
               }}

            :delete ->
              {:ok, %Response{status: 202, body: "", headers: %{}}}
          end
        end,
        max_retries: 0
      )

    assert {:error, %Regc.Error{code: :digest_mismatch}} =
             Blob.put(
               client,
               @repository,
               {:stream, [body]},
               descriptor: descriptor,
               mode: :chunked,
               chunk_size: 3
             )

    assert_receive {:mismatch_request, %Request{method: :post}}
    assert_receive {:mismatch_request, %Request{method: :patch}}

    assert_receive {:mismatch_request,
                    %Request{
                      method: :delete,
                      url: "https://registry.example/upload/rotated"
                    }}

    refute_receive {:mismatch_request, %Request{method: :put}}
  end

  test "honors the registry minimum chunk length" do
    body = "abcdefg"
    test_process = self()

    client =
      Client.new(
        transport: fn request ->
          send(test_process, {:minimum_chunk_request, request})

          case request.method do
            :post ->
              {:ok,
               %Response{
                 status: 202,
                 body: "",
                 headers: %{
                   "location" => "/upload/minimum",
                   "oci-chunk-min-length" => "5"
                 }
               }}

            :patch ->
              {"content-range", range} =
                Enum.find(request.headers, fn {name, _value} ->
                  name == "content-range"
                end)

              [_, end_offset] = String.split(range, "-", parts: 2)

              {:ok,
               %Response{
                 status: 202,
                 body: "",
                 headers: %{"range" => "0-#{end_offset}"}
               }}

            :put ->
              {:ok, %Response{status: 201, body: "", headers: %{}}}
          end
        end,
        max_retries: 0
      )

    assert {:ok, descriptor} =
             Blob.put(
               client,
               @repository,
               {:stream, [body]},
               mode: :chunked,
               chunk_size: 3
             )

    assert descriptor.digest == Digest.compute(body)

    assert_receive {:minimum_chunk_request, %Request{method: :post}}

    assert_receive {:minimum_chunk_request,
                    %Request{
                      method: :patch,
                      body: {:iodata, "abcde"}
                    }}

    assert_receive {:minimum_chunk_request,
                    %Request{
                      method: :patch,
                      body: {:iodata, "fg"}
                    }}

    assert_receive {:minimum_chunk_request, %Request{method: :put}}
  end

  test "validates high-level blob upload options and source forms before I/O" do
    client =
      Client.new(transport: fn _request -> flunk("invalid upload must not perform I/O") end)

    descriptor = %Regc.Oci.Descriptor{
      media_type: "application/octet-stream",
      digest: Digest.compute("blob"),
      size: 4
    }

    invalid_calls = [
      fn -> Blob.put(client, @repository, "blob", mode: :unknown) end,
      fn -> Blob.put(client, @repository, "blob", chunk_size: 0) end,
      fn -> Blob.put(client, @repository, "blob", progress: :not_a_function) end,
      fn -> Blob.put(client, @repository, "blob", mount: :sometimes) end,
      fn -> Blob.put(client, @repository, "blob", media_type: "invalid") end,
      fn ->
        Blob.put(client, @repository, "blob",
          descriptor: descriptor,
          media_type: "application/json"
        )
      end,
      fn -> Blob.put(client, @repository, {:iodata, {:invalid}}) end,
      fn -> Blob.put(client, @repository, {:stream, :not_enumerable}) end,
      fn -> Blob.put(client, @repository, :not_a_source) end
    ]

    for invalid_call <- invalid_calls do
      assert {:error, %Regc.Error{}} = invalid_call.()
    end
  end

  test "uploads from a replayable producer factory" do
    body = "abcdef"
    factory_calls = :counters.new(1, [])

    client =
      Client.new(
        transport: fn request ->
          case request.method do
            :post ->
              {:ok,
               %Response{
                 status: 202,
                 body: "",
                 headers: %{"location" => "/upload/factory"}
               }}

            :patch ->
              {"content-range", range} =
                Enum.find(request.headers, fn {name, _value} ->
                  name == "content-range"
                end)

              [_, end_offset] = String.split(range, "-", parts: 2)

              {:ok,
               %Response{
                 status: 202,
                 body: "",
                 headers: %{"range" => "0-#{end_offset}"}
               }}

            :put ->
              {:ok, %Response{status: 201, body: "", headers: %{}}}
          end
        end,
        max_retries: 0
      )

    factory = fn ->
      :counters.add(factory_calls, 1, 1)
      ["abc", "def"]
    end

    assert {:ok, descriptor} =
             Blob.put(
               client,
               @repository,
               {:factory, factory},
               chunk_size: 3
             )

    assert descriptor.digest == Digest.compute(body)
    assert descriptor.size == byte_size(body)
    assert :counters.get(factory_calls, 1) == 1
  end

  test "falls back from a rejected monolithic upload to fresh chunked upload" do
    body = "abcdefgh"
    test_process = self()

    client =
      Client.new(
        transport: fn request ->
          send(test_process, {:fallback_request, request})
          uri = URI.parse(request.url)
          query = if uri.query, do: URI.decode_query(uri.query), else: %{}

          cond do
            request.method == :post and Map.has_key?(query, "mount") ->
              {:ok,
               %Response{
                 status: 202,
                 body: "",
                 headers: %{"location" => "/upload/old"}
               }}

            request.method == :put and request.body != :none and
                String.ends_with?(uri.path, "/old") ->
              {:ok, %Response{status: 405, body: "", headers: %{}}}

            request.method == :delete ->
              {:ok, %Response{status: 202, body: "", headers: %{}}}

            request.method == :post ->
              {:ok,
               %Response{
                 status: 202,
                 body: "",
                 headers: %{"location" => "/upload/new"}
               }}

            request.method == :patch ->
              {"content-range", range} =
                Enum.find(request.headers, fn {name, _value} ->
                  name == "content-range"
                end)

              [_, end_offset] = String.split(range, "-", parts: 2)

              {:ok,
               %Response{
                 status: 202,
                 body: "",
                 headers: %{"range" => "0-#{end_offset}"}
               }}

            request.method == :put and request.body == :none ->
              {:ok,
               %Response{
                 status: 201,
                 body: "",
                 headers: %{
                   "docker-content-digest" => query["digest"]
                 }
               }}
          end
        end,
        max_retries: 0
      )

    assert {:ok, descriptor} =
             Blob.put(client, @repository, body, chunk_size: 3)

    assert descriptor.digest == Digest.compute(body)
    assert descriptor.size == byte_size(body)

    assert_receive {:fallback_request, %Request{method: :post}}

    assert_receive {:fallback_request, %Request{method: :put, body: {:iodata, ^body}}}

    assert_receive {:fallback_request, %Request{method: :delete}}
    assert_receive {:fallback_request, %Request{method: :post}}

    for {chunk, range} <- [{"abc", "0-2"}, {"def", "3-5"}, {"gh", "6-7"}] do
      assert_receive {:fallback_request,
                      %Request{
                        method: :patch,
                        body: {:iodata, ^chunk},
                        headers: headers
                      }}

      assert {"content-range", range} in headers
    end

    assert_receive {:fallback_request, %Request{method: :put, body: :none, url: final_url}}

    assert URI.decode_query(URI.parse(final_url).query)["digest"] ==
             descriptor.digest
  end

  test "streams unknown content through chunked upload and computes its descriptor" do
    chunks = [["ab"], "cdef", ["gh"]]
    body = "abcdefgh"
    test_process = self()

    client =
      Client.new(
        transport: fn request ->
          send(test_process, {:stream_put_request, request})

          case request.method do
            :post ->
              {:ok,
               %Response{
                 status: 202,
                 body: "",
                 headers: %{"location" => "/upload/stream"}
               }}

            :patch ->
              {"content-range", range} =
                Enum.find(request.headers, fn {name, _value} ->
                  name == "content-range"
                end)

              [_, end_offset] = String.split(range, "-", parts: 2)

              {:ok,
               %Response{
                 status: 202,
                 body: "",
                 headers: %{"range" => "0-#{end_offset}"}
               }}

            :put ->
              {:ok, %Response{status: 201, body: "", headers: %{}}}
          end
        end,
        max_retries: 0
      )

    assert {:ok, descriptor} =
             Blob.put(
               client,
               @repository,
               {:stream, Stream.map(chunks, & &1)},
               chunk_size: 3
             )

    assert descriptor.digest == Digest.compute(body)
    assert descriptor.size == byte_size(body)

    assert_receive {:stream_put_request, %Request{method: :post, url: start_url}}
    refute String.contains?(start_url, "mount=")

    for chunk <- ["abc", "def", "gh"] do
      assert_receive {:stream_put_request, %Request{method: :patch, body: {:iodata, ^chunk}}}
    end

    assert_receive {:stream_put_request, %Request{method: :put, body: :none}}
  end

  defp upload_fixture(overrides) do
    repository = %Regc.Oci.Reference{
      scheme: "https",
      registry: "registry.example",
      api_registry: "registry.example",
      repository: "team/app",
      host: %Regc.Host{
        name: "registry.example",
        hostname: "registry.example",
        tls: :enabled
      },
      original: @repository
    }

    struct!(
      Upload,
      Keyword.merge(
        [
          repository: repository,
          endpoint: repository,
          location: "https://registry.example/upload",
          offset: 0
        ],
        overrides
      )
    )
  end
end
