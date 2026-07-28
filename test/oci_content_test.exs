defmodule Regc.Oci.ContentTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.{Blob, Content, Descriptor, Digest, Error, Options, Reference}
  alias Regc.Oci.Content.Fetcher
  alias Regc.Oci.Transport.Http.Deadline
  alias Regc.Oci.Transport.{Request, Response}
  alias Regc.TestTransport

  test "decodes and verifies bounded inline content" do
    bytes = "verified content"
    descriptor = descriptor(bytes)

    assert {:ok, ^bytes} =
             Content.decode_inline(Base.encode64(bytes), descriptor, byte_size(bytes))

    assert :ok = Content.verify(bytes, descriptor)
  end

  test "verifies every supported digest algorithm" do
    bytes = "algorithm-specific content"

    for algorithm <- [:sha256, :sha384, :sha512] do
      descriptor = %{descriptor(bytes) | digest: Digest.compute(bytes, algorithm)}

      assert :ok = Content.verify(bytes, descriptor)

      assert {:error, {:digest_mismatch, %{expected: expected, actual: actual}}} =
               Content.verify("same-size but different!", %{
                 descriptor
                 | size: byte_size("same-size but different!")
               })

      assert expected == descriptor.digest
      assert actual == Digest.compute("same-size but different!", algorithm)
    end
  end

  test "classifies inline encoding, limit, size, and digest failures" do
    bytes = "content"
    descriptor = descriptor(bytes)

    assert {:error, :invalid_data} = Content.decode_inline("!", descriptor, :infinity)

    assert {:error, :invalid_data_limit} =
             Content.decode_inline(Base.encode64(bytes), descriptor, :invalid)

    assert {:error, {:data_too_large, %{declared: 7, limit: 6}}} =
             Content.decode_inline(Base.encode64(bytes), descriptor, 6)

    assert {:error, {:size_mismatch, %{expected: 8, actual: 7}}} =
             Content.verify(bytes, %{descriptor | size: 8})

    assert {:error, {:digest_mismatch, %{actual: actual}}} =
             Content.verify(bytes, %{descriptor | digest: "sha256:" <> String.duplicate("0", 64)})

    assert actual == descriptor.digest
  end

  test "blob fetching reuses inline content verification" do
    bytes = "config"
    descriptor = struct!(Descriptor, Map.put(descriptor(bytes), :data, Base.encode64(bytes)))
    reference = reference()

    assert {:ok, options} = Options.parse(max_config_bytes: 32)
    assert {:ok, ^bytes} = Blob.fetch_config(reference, descriptor, options)

    assert {:ok, options} = Options.parse(max_config_bytes: 1)

    assert {:error, %Error{stage: :config_verify, code: :config_too_large}} =
             Blob.fetch_config(reference, descriptor, options)
  end

  test "blob fetching verifies downloaded size and digest" do
    bytes = "registry config"
    descriptor = struct!(Descriptor, descriptor(bytes))
    reference = reference()

    transport =
      TestTransport.returning({:ok, %Response{status: 200, headers: %{}, body: bytes}})

    assert {:ok, options} = Options.parse(max_config_bytes: 64, transport: transport)
    assert {:ok, ^bytes} = Blob.fetch_config(reference, descriptor, options)

    wrong_digest = %{descriptor | digest: "sha256:" <> String.duplicate("0", 64)}

    assert {:error, %Error{stage: :config_verify, code: :digest_mismatch}} =
             Blob.fetch_config(reference, wrong_digest, options)

    wrong_size = %{descriptor | size: byte_size(bytes) + 1}

    assert {:error, %Error{stage: :config_verify, code: :size_mismatch}} =
             Blob.fetch_config(reference, wrong_size, options)
  end

  test "content fetching maps inline source failures through the subject policy" do
    bytes = "config"
    reference = reference()
    request = %Request{method: :get, url: "https://registry.example.com/unused"}
    assert {:ok, options} = Options.parse([])

    cases = [
      {%Descriptor{
         media_type: "application/octet-stream",
         digest: Digest.compute(bytes),
         size: byte_size(bytes),
         data: "!"
       }, 32, :config_verify, :invalid_config},
      {%Descriptor{
         media_type: "application/octet-stream",
         digest: Digest.compute(bytes),
         size: byte_size(bytes),
         data: Base.encode64(bytes)
       }, 1, :config_verify, :config_too_large},
      {%Descriptor{
         media_type: "application/octet-stream",
         digest: Digest.compute(bytes),
         size: byte_size(bytes),
         data: Base.encode64(bytes)
       }, :invalid, :config_fetch, :invalid_option}
    ]

    for {descriptor, limit, stage, code} <- cases do
      assert {:error, %Error{stage: ^stage, code: ^code}} =
               Fetcher.fetch(
                 reference,
                 descriptor,
                 limit,
                 options,
                 {:config, descriptor.digest},
                 request
               )
    end
  end

  test "deadline calculations handle finite and infinite budgets" do
    assert Deadline.new(:infinity) == :infinity
    assert Deadline.remaining(:infinity) == :infinity
    assert Deadline.cap(:infinity, 10) == 10
    assert Deadline.cap(10, :infinity) == 10
    assert Deadline.cap(10, 5) == 5

    deadline = Deadline.new(100)
    assert Deadline.remaining(deadline) in 0..100
  end

  test "error constructors preserve structured context" do
    error = Error.new(:content, :invalid, "invalid content", details: %{field: :data})

    assert %Error{stage: :content, code: :invalid, details: %{field: :data}} = error
    assert {:error, %Error{message: "failed"}} = Error.result(:content, :failed, "failed")
  end

  defp descriptor(bytes) do
    %{
      media_type: "application/octet-stream",
      digest: Digest.compute(bytes),
      size: byte_size(bytes)
    }
  end

  defp reference do
    %Reference{
      scheme: "https",
      registry: "registry.example.com",
      repository: "team/app",
      tag: "latest",
      original: "registry.example.com/team/app:latest"
    }
  end
end
