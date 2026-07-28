defmodule Regc.ClientContractTest do
  use ExUnit.Case, async: true

  alias Regc.Client
  alias Regc.Oci.{Error, Options}

  test "builds reusable client configuration with default backends" do
    client =
      Client.new(
        timeout: 2_000,
        max_retries: 4,
        hosts: %{"registry.example" => %{disable_head: true}},
        credentials: {:basic, "user", "password"}
      )

    assert %Options{timeout: 2_000, max_retries: 4} = client.options
    assert client.hosts["registry.example"] == %{disable_head: true}
    assert client.credentials == {:basic, "user", "password"}
    assert Client.backend(client, "https") == {:ok, Regc.Backend.Registry}
    assert Client.backend(client, "ocidir") == {:ok, Regc.Backend.OCILayout}
    assert Client.close(client) == :ok
  end

  test "merges operation options without mutating the client" do
    client = Client.new(timeout: 2_000, max_retries: 1)

    assert {:ok, %Options{timeout: 50, max_retries: 1}} =
             Client.options(client, timeout: 50)

    assert client.options.timeout == 2_000
  end

  test "rejects invalid client and backend configuration" do
    assert {:error, %Regc.Error{code: :invalid_option}} =
             Client.build(timeout: :forever)

    assert {:error,
            %Regc.Error{
              code: :invalid_option,
              message: "backends must map scheme strings to modules"
            }} = Client.build(backends: %{"reg" => "not-a-module"})

    assert_raise ArgumentError, fn -> Client.new(timeout: :forever) end
  end

  test "returns a structured unsupported-backend error" do
    client = Client.new()

    assert {:error,
            %Regc.Error{
              stage: :backend,
              code: :backend_unsupported,
              metadata: %{scheme: "unknown"}
            }} = Client.backend(client, "unknown")
  end

  test "existing convenience APIs accept an explicit client" do
    client = Client.new(transport: fn _request -> {:error, :offline} end, max_retries: 0)

    assert {:error,
            %Error{
              stage: :manifest_fetch,
              code: :transport_error,
              cause: :offline
            }} = Regc.check_image(client, "registry.example/team/app:latest")
  end

  test "generalized errors retain legacy OCI error context" do
    legacy =
      Error.new(:manifest_fetch, :manifest_not_found, "not found",
        reference: "registry.example/team/app:latest",
        status: 404,
        details: %{source: :registry}
      )

    assert %Regc.Error{
             stage: :manifest_fetch,
             code: :manifest_not_found,
             status: 404,
             details: %{source: :registry}
           } = Regc.Error.from_oci(legacy)
  end
end
