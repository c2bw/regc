defmodule Regc.RegistryListingTest do
  use ExUnit.Case, async: true

  alias Regc.{Client, Page, Referrer, Repository, Tag}
  alias Regc.Oci.Digest
  alias Regc.Oci.Transport.{Request, Response}
  alias Regc.Registry.Pagination
  alias Regc.TestFixtures

  @repository "registry.example/team/app"
  @oci_index "application/vnd.oci.image.index.v1+json"
  @oci_manifest "application/vnd.oci.image.manifest.v1+json"

  test "collects every tag page and follows a relative next link" do
    test_process = self()

    transport = fn request ->
      send(test_process, {:request, request})

      case URI.parse(request.url).query do
        "n=2" ->
          json_response(
            %{"name" => "team/app", "tags" => ["v1", "v2"]},
            %{
              "link" =>
                ~s(</v2/team/app/tags/list?n=2&last=v2>; type="application/json"; rel="next")
            }
          )

        "n=2&last=v2" ->
          json_response(%{"name" => "team/app", "tags" => ["v3"]})
      end
    end

    assert {:ok, ["v1", "v2", "v3"]} =
             Tag.list(client(transport), @repository, all: true, page_size: 2)

    assert_receive {:request,
                    %Request{
                      method: :get,
                      url: "https://registry.example/v2/team/app/tags/list?n=2"
                    }}

    assert_receive {:request,
                    %Request{
                      method: :get,
                      url: "https://registry.example/v2/team/app/tags/list?n=2&last=v2"
                    }}
  end

  test "returns a lazy page when page_size is supplied" do
    transport = fn request ->
      if URI.parse(request.url).query == "n=1" do
        json_response(
          %{"name" => "team/app", "tags" => ["v1"]},
          %{"link" => ~s(</v2/team/app/tags/list?n=1&last=v1>; rel=next)}
        )
      else
        json_response(%{"name" => "team/app", "tags" => ["v2"]})
      end
    end

    client = client(transport)

    assert {:ok, %Page{items: ["v1"]} = first} =
             Tag.list(client, @repository, page_size: 1)

    assert {:ok, %Page{items: ["v2"]} = second} = Page.next(client, first)
    assert :done = Page.next(client, second)
  end

  test "collects a paginated repository catalog" do
    transport = fn request ->
      case URI.parse(request.url).query do
        "n=1" ->
          json_response(
            %{"repositories" => ["team/one"]},
            %{"link" => ~s(</v2/_catalog?n=1&last=team%2Fone>; rel="next")}
          )

        "n=1&last=team%2Fone" ->
          json_response(%{"repositories" => ["team/two"]})
      end
    end

    assert {:ok, ["team/one", "team/two"]} =
             Repository.list(
               client(transport),
               "registry.example",
               all: true,
               page_size: 1
             )
  end

  test "rejects cross-origin pagination links before making another request" do
    attempts = :counters.new(1, [])

    transport = fn _request ->
      :counters.add(attempts, 1, 1)

      json_response(
        %{"name" => "team/app", "tags" => ["v1"]},
        %{"link" => ~s(<https://evil.example/v2/tags>; rel="next")}
      )
    end

    assert {:error, %Regc.Error{code: :pagination_origin_changed}} =
             Tag.list(client(transport), @repository)

    assert :counters.get(attempts, 1) == 1
  end

  test "rejects pagination loops and enforces the page bound" do
    loop_transport = fn request ->
      json_response(
        %{"name" => "team/app", "tags" => ["v1"]},
        %{"link" => "<#{request.url}>; rel=\"next\""}
      )
    end

    assert {:error, %Regc.Error{code: :pagination_loop}} =
             Tag.list(client(loop_transport), @repository)

    bounded_transport = fn _request ->
      json_response(
        %{"name" => "team/app", "tags" => ["v1"]},
        %{"link" => ~s(</v2/team/app/tags/list?last=v1>; rel="next")}
      )
    end

    assert {:error, %Regc.Error{code: :pagination_limit}} =
             Tag.list(client(bounded_transport), @repository, max_pages: 1)
  end

  test "parses combined Link values and rejects ambiguous next links" do
    current = "https://registry.example/v2/team/app/tags/list?n=1"
    {:ok, canonical} = Pagination.canonical_url(current)
    visited = MapSet.new([canonical])

    assert {:ok, "https://registry.example/v2/team/app/tags/list?n=1&last=v1"} =
             Pagination.next_url(
               %{
                 "link" =>
                   ~s(</v2/team/app/tags/list?n=1&last=v1>; title="one,two"; rel="next", </help>; rel="help")
               },
               current,
               visited
             )

    assert {:error, %Regc.Error{code: :invalid_pagination_link}} =
             Pagination.next_url(
               %{
                 "link" => ~s(</first>; rel="next", </second>; rel="NEXT")
               },
               current,
               visited
             )

    assert {:error, %Regc.Error{code: :pagination_loop}} =
             Pagination.next_url(
               %{
                 "link" => ~s(<https://REGISTRY.example:443/v2/team/app/tags/list?n=1>; rel=next)
               },
               current,
               visited
             )
  end

  test "validates malformed and non-next Link header variants" do
    current = "https://registry.example/v2/team/app/tags/list"
    {:ok, canonical} = Pagination.canonical_url(current)
    visited = MapSet.new([canonical])

    assert {:ok, "https://registry.example/next"} =
             Pagination.next_url(
               %{
                 "link" => [
                   ~s(</help>; rel=help),
                   ~s(</next>; title="escaped\\\"quote"; rel=next)
                 ]
               },
               current,
               visited
             )

    assert {:ok, nil} =
             Pagination.next_url(%{"link" => "</help>; rel"}, current, visited)

    for link <- [
          123,
          ["</next>; rel=next", 123],
          "",
          "<unterminated",
          "not-a-link",
          "</next>; rel=\"\"",
          "<mailto:unsafe>; rel=next"
        ] do
      assert {:error, %Regc.Error{code: :invalid_pagination_link}} =
               Pagination.next_url(%{"link" => link}, current, visited)
    end

    assert {:ok, "https://registry.example/"} =
             Pagination.canonical_url("https://registry.example")

    assert {:error, %Regc.Error{code: :invalid_pagination_link}} =
             Pagination.canonical_url("mailto:unsafe")
  end

  test "uses the catalog bearer scope" do
    test_process = self()

    transport = fn request ->
      cond do
        String.contains?(request.url, "/token?") ->
          send(test_process, {:token_query, URI.decode_query(URI.parse(request.url).query)})
          json_response(%{"token" => "catalog-token"})

        List.keyfind(request.headers, "authorization", 0) ==
            {"authorization", "Bearer catalog-token"} ->
          json_response(%{"repositories" => ["team/app"]})

        true ->
          {:ok,
           %Response{
             status: 401,
             body: "",
             headers: %{
               "www-authenticate" =>
                 ~s(Bearer realm="https://registry.example/token",service="registry.example")
             }
           }}
      end
    end

    assert {:ok, ["team/app"]} =
             Repository.list(client(transport), "registry.example")

    assert_receive {:token_query,
                    %{
                      "scope" => "registry:catalog:*",
                      "service" => "registry.example"
                    }}
  end

  test "parses referrers, sends artifactType, and filters client-side" do
    subject_digest = Digest.compute("subject")
    sbom = descriptor("sbom", "application/vnd.example.sbom")
    signature = descriptor("signature", "application/vnd.example.signature")
    test_process = self()

    transport = fn request ->
      send(test_process, {:query, URI.decode_query(URI.parse(request.url).query || "")})
      referrers_response([sbom, signature])
    end

    assert {:ok, [descriptor]} =
             Referrer.list(
               client(transport),
               "#{@repository}@#{subject_digest}",
               artifact_type: "application/vnd.example.sbom"
             )

    assert descriptor.digest == sbom["digest"]

    assert_receive {:query, %{"artifactType" => "application/vnd.example.sbom"}}
  end

  test "resolves a tagged subject with HEAD before listing referrers" do
    subject_body = TestFixtures.image_manifest()
    subject_digest = Digest.compute(subject_body)
    test_process = self()

    transport = fn request ->
      send(test_process, {:wire, request.method, request.url})

      case request.method do
        :head ->
          {:ok,
           %Response{
             status: 200,
             body: "",
             headers: %{
               "content-type" => @oci_manifest,
               "content-length" => Integer.to_string(byte_size(subject_body)),
               "docker-content-digest" => subject_digest
             }
           }}

        :get ->
          referrers_response([])
      end
    end

    assert {:ok, []} =
             Referrer.list(client(transport), "#{@repository}:latest")

    assert_receive {:wire, :head, "https://registry.example/v2/team/app/manifests/latest"}

    encoded_digest = URI.encode_www_form(subject_digest)

    assert_receive {:wire, :get,
                    "https://registry.example/v2/team/app/referrers/" <>
                      ^encoded_digest}
  end

  test "falls back to the digest tag and treats a missing fallback as empty" do
    subject_digest = Digest.compute("subject")
    referrer = descriptor("signature", "application/vnd.example.signature")
    fallback_body = index([referrer])
    fallback_tag = String.replace(subject_digest, ":", "-")
    test_process = self()

    transport = fn request ->
      send(test_process, {:wire, request.url})

      cond do
        String.contains?(request.url, "/referrers/") ->
          {:ok, %Response{status: 404, body: "", headers: %{}}}

        String.ends_with?(request.url, "/manifests/#{fallback_tag}") ->
          {:ok,
           %Response{
             status: 200,
             body: fallback_body,
             headers: %{
               "content-type" => @oci_index,
               "docker-content-digest" => Digest.compute(fallback_body)
             }
           }}
      end
    end

    assert {:ok, [descriptor]} =
             Referrer.list(client(transport), "#{@repository}@#{subject_digest}")

    assert descriptor.digest == referrer["digest"]
    assert_receive {:wire, url}
    assert String.contains?(url, "/referrers/")
    assert_receive {:wire, "https://registry.example/v2/team/app/manifests/" <> ^fallback_tag}

    missing_transport = fn request ->
      status = if String.contains?(request.url, "/referrers/"), do: 404, else: 404
      {:ok, %Response{status: status, body: "", headers: %{}}}
    end

    assert {:ok, []} =
             Referrer.list(
               client(missing_transport),
               "#{@repository}@#{subject_digest}"
             )
  end

  test "can disable referrers fallback and validates listing options" do
    transport = fn _request ->
      {:ok, %Response{status: 404, body: "", headers: %{}}}
    end

    subject_digest = Digest.compute("subject")

    assert {:error,
            %Regc.Error{
              code: :referrers_unsupported,
              operation: :referrer_list,
              status: 404
            }} =
             Referrer.list(
               client(transport),
               "#{@repository}@#{subject_digest}",
               fallback: false
             )

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Tag.list(client(transport), @repository, page_size: 0)

    assert {:error, %Regc.Error{code: :invalid_reference}} =
             Repository.list(client(transport), "https://registry.example:bad")
  end

  test "returns structured errors for malformed listing documents" do
    malformed_json = fn _request ->
      {:ok,
       %Response{
         status: 200,
         body: "{",
         headers: %{"content-type" => "application/json"}
       }}
    end

    assert {:error, %Regc.Error{code: :invalid_response}} =
             Tag.list(client(malformed_json), @repository)

    invalid_tags = fn _request ->
      json_response(%{"name" => "team/app", "tags" => ["valid", 123]})
    end

    assert {:error, %Regc.Error{code: :invalid_response}} =
             Tag.list(client(invalid_tags), @repository)

    invalid_catalog = fn _request -> json_response(%{"repositories" => nil}) end

    assert {:error, %Regc.Error{code: :invalid_response}} =
             Repository.list(client(invalid_catalog), "registry.example")

    subject_digest = Digest.compute("subject")

    wrong_referrers_type = fn _request ->
      json_response(%{
        "schemaVersion" => 2,
        "mediaType" => @oci_index,
        "manifests" => []
      })
    end

    assert {:error, %Regc.Error{code: :invalid_response}} =
             Referrer.list(
               client(wrong_referrers_type),
               "#{@repository}@#{subject_digest}"
             )

    invalid_descriptor = %{
      "mediaType" => @oci_manifest,
      "digest" => "invalid",
      "size" => 1
    }

    assert {:error, %Regc.Error{code: :invalid_response}} =
             Referrer.list(
               client(fn _request -> referrers_response([invalid_descriptor]) end),
               "#{@repository}@#{subject_digest}"
             )
  end

  test "validates all listing-specific option types" do
    transport = fn _request -> flunk("invalid options must fail before transport") end
    client = client(transport)

    for opts <- [
          [all: :yes],
          [last: ""],
          [max_pages: 0],
          [max_page_bytes: -1]
        ] do
      assert {:error, %Regc.Error{code: :invalid_option}} =
               Tag.list(client, @repository, opts)
    end

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Referrer.list(
               client,
               "#{@repository}@#{Digest.compute("subject")}",
               artifact_type: "invalid"
             )
  end

  defp client(transport) do
    Client.new(transport: transport, max_retries: 0)
  end

  defp json_response(document, headers \\ %{}) do
    body = JSON.encode!(document)

    {:ok,
     %Response{
       status: 200,
       body: body,
       headers: Map.put_new(headers, "content-type", "application/json")
     }}
  end

  defp referrers_response(descriptors) do
    body = index(descriptors)

    {:ok,
     %Response{
       status: 200,
       body: body,
       headers: %{"content-type" => @oci_index}
     }}
  end

  defp index(descriptors) do
    JSON.encode!(%{
      "schemaVersion" => 2,
      "mediaType" => @oci_index,
      "manifests" => descriptors
    })
  end

  defp descriptor(seed, artifact_type) do
    %{
      "mediaType" => @oci_manifest,
      "digest" => Digest.compute(seed),
      "size" => byte_size(seed),
      "artifactType" => artifact_type
    }
  end
end
