defmodule Regc.Oci.ReferenceTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.{Error, Reference}

  import Regc.TestFixtures, only: [sha256: 1]

  test "parses a registry port and gives a digest precedence over a tag" do
    digest = sha256("1")

    assert {:ok, reference} =
             Reference.parse("localhost:5000/team/app:release@#{digest}")

    assert reference.registry == "localhost:5000"
    assert reference.repository == "team/app"
    assert reference.tag == "release"
    assert Reference.selector(reference) == digest
  end

  test "expands Docker Hub shorthand references" do
    assert {:ok,
            %Reference{
              registry: "docker.io",
              repository: "library/redis",
              tag: "latest",
              original: "redis:latest"
            }} = Reference.parse("redis:latest")

    assert {:ok,
            %Reference{
              registry: "docker.io",
              repository: "bitnami/redis",
              tag: "7"
            }} = Reference.parse("bitnami/redis:7")
  end

  test "adds the official-image namespace to explicit Docker Hub references" do
    for input <- [
          "docker.io/redis:latest",
          "index.docker.io/redis:latest",
          "https://docker.io/redis:latest"
        ] do
      assert {:ok,
              %Reference{
                repository: "library/redis",
                tag: "latest"
              }} = Reference.parse(input)
    end

    assert {:ok, %Reference{repository: "bitnami/redis"}} =
             Reference.parse("docker.io/bitnami/redis:7")
  end

  test "keeps explicit registry references unchanged" do
    for {input, registry, repository} <- [
          {"ghcr.io/acme/app:v1", "ghcr.io", "acme/app"},
          {"localhost/acme/app:v1", "localhost", "acme/app"},
          {"registry:5000/acme/app:v1", "registry:5000", "acme/app"},
          {"https://registry/acme/app:v1", "registry", "acme/app"}
        ] do
      assert {:ok, %Reference{registry: ^registry, repository: ^repository}} =
               Reference.parse(input)
    end
  end

  test "accepts supported non-canonical digest algorithms" do
    digest = "sha512:" <> String.duplicate("a", 128)

    assert {:ok, %Reference{digest: ^digest}} =
             Reference.parse("registry.example.com/team/app@#{digest}")
  end

  test "rejects uppercase repositories, malformed digests, and unsupported algorithms" do
    assert {:error, %Error{code: :invalid_reference}} =
             Reference.parse("registry.example.com/Team/app:v1")

    assert {:error, %Error{code: :invalid_reference}} =
             Reference.parse("registry.example.com/team/app@sha256:abc")

    assert {:error, %Error{code: :unsupported_digest_algorithm}} =
             Reference.parse("registry.example.com/team/app@md5:" <> String.duplicate("a", 32))
  end

  test "rejects malformed registry hostnames and out-of-range ports" do
    for reference <- [
          "registry..example.com/team/app:latest",
          "-registry.example.com/team/app:latest",
          "registry.example.com:0/team/app:latest",
          "registry.example.com:99999/team/app:latest",
          "999.1.1.1/team/app:latest"
        ] do
      assert {:error, %Error{stage: :reference, code: :invalid_reference}} =
               Reference.parse(reference)
    end
  end

  test "recognizes localhost case-insensitively for plain HTTP" do
    assert {:ok,
            %Reference{
              scheme: "http",
              registry: "localhost:5000",
              repository: "team/app",
              tag: "latest"
            }} =
             Reference.parse("http://LOCALHOST:5000/team/app:latest")
  end
end
