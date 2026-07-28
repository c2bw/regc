defmodule Regc.AuthTest do
  use ExUnit.Case, async: true

  alias Regc.{Client, Credential, Manifest}
  alias Regc.Oci.Reference
  alias Regc.Oci.Registry.{Fetch, RequestBuilder}
  alias Regc.Oci.Transport.{Request, Response}
  alias Regc.Registry.TokenCache
  alias Regc.TestFixtures

  @reference "registry.example/team/app:latest"
  @media_type "application/vnd.oci.image.manifest.v1+json"

  test "answers a Basic challenge with configured username and password" do
    body = TestFixtures.image_manifest()
    test_process = self()

    transport = fn request ->
      send(test_process, {:request, request})

      if List.keyfind(request.headers, "authorization", 0) ==
           {"authorization", "Basic " <> Base.encode64("user:password")} do
        manifest_response(body)
      else
        {:ok,
         %Response{
           status: 401,
           body: "",
           headers: %{"www-authenticate" => ~s(Basic realm="private")}
         }}
      end
    end

    client =
      Client.new(
        credentials: {:basic, "user", "password"},
        transport: transport,
        max_retries: 0
      )

    assert {:ok, manifest} = Manifest.get(client, @reference)
    assert manifest.raw == body

    assert_receive {:request, %Request{headers: initial_headers}}
    refute List.keymember?(initial_headers, "authorization", 0)

    assert_receive {:request, %Request{headers: authorized_headers}}

    assert {"authorization", "Basic " <> Base.encode64("user:password")} in authorized_headers
  end

  test "uses username and password when requesting a Bearer token" do
    body = TestFixtures.image_manifest()
    test_process = self()

    transport = fn request ->
      send(test_process, {:request, request})

      cond do
        String.contains?(request.url, "/token?") ->
          send(test_process, {:token_request, request})
          assert {"authorization", "Basic " <> Base.encode64("user:password")} in request.headers
          {:ok, %Response{status: 200, body: ~s({"token":"private-token"}), headers: %{}}}

        {"authorization", "Bearer private-token"} in request.headers ->
          manifest_response(body)

        true ->
          bearer_challenge()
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

    assert {:ok, _manifest} = Manifest.get(client, @reference)

    assert_receive {:token_request, %Request{url: token_url}}
    assert URI.decode_query(URI.parse(token_url).query)["account"] == "user"
  end

  test "uses an identity token in an OAuth refresh-token POST" do
    body = TestFixtures.image_manifest()
    test_process = self()

    transport = fn request ->
      send(test_process, {:request, request})

      cond do
        request.method == :post and String.ends_with?(request.url, "/token") ->
          send(test_process, {:refresh_request, request})
          {:iodata, encoded_form} = request.body
          form = encoded_form |> IO.iodata_to_binary() |> URI.decode_query()
          assert form["grant_type"] == "refresh_token"
          assert form["refresh_token"] == "identity-token"
          assert form["scope"] == "repository:team/app:pull"

          {:ok,
           %Response{
             status: 200,
             body: ~s({"access_token":"refreshed-token","expires_in":300}),
             headers: %{}
           }}

        {"authorization", "Bearer refreshed-token"} in request.headers ->
          manifest_response(body)

        true ->
          bearer_challenge()
      end
    end

    client =
      Client.new(
        credentials: {:identity_token, "identity-token"},
        transport: transport,
        max_retries: 0
      )

    assert {:ok, _manifest} = Manifest.get(client, @reference)
    assert_receive {:refresh_request, %Request{method: :post}}
  end

  test "reuses a cached token for the same identity, service, and scope" do
    body = TestFixtures.image_manifest()
    token_requests = :counters.new(1, [])

    transport = fn request ->
      cond do
        String.contains?(request.url, "/token?") ->
          :counters.add(token_requests, 1, 1)

          {:ok,
           %Response{
             status: 200,
             body: ~s({"token":"cached-token","expires_in":300}),
             headers: %{}
           }}

        {"authorization", "Bearer cached-token"} in request.headers ->
          manifest_response(body)

        true ->
          bearer_challenge()
      end
    end

    client = Client.new(transport: transport, max_retries: 0)

    assert {:ok, _manifest} = Manifest.get(client, @reference)
    assert {:ok, _manifest} = Manifest.get(client, @reference)
    assert :counters.get(token_requests, 1) == 1
  end

  test "refreshes a rejected preauthorized bearer token without resending it" do
    body = TestFixtures.image_manifest()
    token_requests = :counters.new(1, [])
    stale_requests = :counters.new(1, [])
    registry_requests = :counters.new(1, [])

    transport = fn request ->
      if String.contains?(request.url, "/token?") do
        :counters.add(token_requests, 1, 1)

        token =
          if :counters.get(token_requests, 1) == 1,
            do: "stale-token",
            else: "fresh-token"

        {:ok,
         %Response{
           status: 200,
           body: JSON.encode!(%{"token" => token, "expires_in" => 300}),
           headers: %{}
         }}
      else
        :counters.add(registry_requests, 1, 1)

        cond do
          {"authorization", "Bearer stale-token"} in request.headers ->
            :counters.add(stale_requests, 1, 1)

            if :counters.get(stale_requests, 1) == 1,
              do: manifest_response(body),
              else: bearer_challenge()

          {"authorization", "Bearer fresh-token"} in request.headers ->
            manifest_response(body)

          true ->
            bearer_challenge()
        end
      end
    end

    client = Client.new(transport: transport, max_retries: 0)

    assert {:ok, _manifest} = Manifest.get(client, @reference)
    assert {:ok, _manifest} = Manifest.get(client, @reference)

    assert :counters.get(token_requests, 1) == 2
    assert :counters.get(stale_requests, 1) == 2
    assert :counters.get(registry_requests, 1) == 4
  end

  test "drops rejected preauthorized Basic credentials without a duplicate retry" do
    body = TestFixtures.image_manifest()
    authorized_requests = :counters.new(1, [])
    all_requests = :counters.new(1, [])
    basic = "Basic " <> Base.encode64("user:password")

    transport = fn request ->
      :counters.add(all_requests, 1, 1)

      if {"authorization", basic} in request.headers do
        :counters.add(authorized_requests, 1, 1)

        if :counters.get(authorized_requests, 1) == 2 do
          {:ok,
           %Response{
             status: 401,
             body: "",
             headers: %{"www-authenticate" => ~s(Basic realm="private")}
           }}
        else
          manifest_response(body)
        end
      else
        {:ok,
         %Response{
           status: 401,
           body: "",
           headers: %{"www-authenticate" => ~s(Basic realm="private")}
         }}
      end
    end

    client =
      Client.new(
        credentials: {:basic, "user", "password"},
        transport: transport,
        max_retries: 0
      )

    assert {:ok, _manifest} = Manifest.get(client, @reference)

    assert {:error, %Regc.Error{code: :unauthorized}} =
             Manifest.get(client, @reference)

    assert {:ok, _manifest} = Manifest.get(client, @reference)

    assert :counters.get(authorized_requests, 1) == 3
    assert :counters.get(all_requests, 1) == 5
  end

  test "requests pull and push scope without sharing the pull-only cache entry" do
    test_process = self()

    transport = fn request ->
      cond do
        String.contains?(request.url, "/token?") ->
          query = URI.decode_query(URI.parse(request.url).query)
          send(test_process, {:scope, query["scope"]})
          token = if String.ends_with?(query["scope"], "pull,push"), do: "write", else: "read"
          {:ok, %Response{status: 200, body: JSON.encode!(%{"token" => token}), headers: %{}}}

        List.keymember?(request.headers, "authorization", 0) ->
          {:ok, %Response{status: 200, body: "ok", headers: %{}}}

        true ->
          bearer_challenge()
      end
    end

    client = Client.new(transport: transport, max_retries: 0)
    {:ok, reference} = Reference.parse(@reference, Client.option_keyword(client))
    request = RequestBuilder.manifest(reference, 128)

    {:ok, read_options} = Client.options(client)

    assert {:ok, %Response{status: 200}} =
             Fetch.request(request, read_options, reference, :manifest)

    {:ok, write_options} = Client.options(client, auth_actions: [:push, :pull])

    assert {:ok, %Response{status: 200}} =
             Fetch.request(request, write_options, reference, :manifest)

    assert_receive {:scope, "repository:team/app:pull"}
    assert_receive {:scope, "repository:team/app:pull,push"}
  end

  test "sends a configured registry token preemptively" do
    body = TestFixtures.image_manifest()

    transport = fn request ->
      assert {"authorization", "Bearer direct-token"} in request.headers
      manifest_response(body)
    end

    client =
      Client.new(
        credentials: {:bearer, "direct-token"},
        transport: transport,
        max_retries: 0
      )

    assert {:ok, _manifest} = Manifest.get(client, @reference)
  end

  test "token cache keys isolate realm, service, account, identity, and scopes" do
    first = Credential.new(username: "user", password: "one")
    second = Credential.new(username: "user", password: "two")

    base = TokenCache.key("https://auth.example/token", "service", first, ["repo:a:pull"])

    refute base ==
             TokenCache.key("https://other.example/token", "service", first, ["repo:a:pull"])

    refute base ==
             TokenCache.key("https://auth.example/token", "other", first, ["repo:a:pull"])

    refute base ==
             TokenCache.key("https://auth.example/token", "service", second, ["repo:a:pull"])

    refute base ==
             TokenCache.key("https://auth.example/token", "service", first, ["repo:a:pull,push"])

    assert base ==
             TokenCache.key(
               "https://AUTH.example:443/token",
               "service",
               first,
               ["repo:a:pull"]
             )
  end

  test "rejects invalid credential providers during client construction" do
    assert {:error, %Regc.Error{code: :invalid_option}} =
             Client.build(credentials: {:basic, "only-user", nil})

    assert_raise ArgumentError, fn ->
      Client.new(credentials: %{"registry.example" => :invalid})
    end
  end

  defp bearer_challenge do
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

  defp manifest_response(body) do
    {:ok,
     %Response{
       status: 200,
       body: body,
       headers: %{"content-type" => @media_type}
     }}
  end
end
