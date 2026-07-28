defmodule Regc.Oci.DigestTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.Digest

  test "parses and computes every supported digest algorithm" do
    for {algorithm, encoded_size} <- [sha256: 64, sha384: 96, sha512: 128] do
      digest = Digest.compute("content", algorithm)

      assert {:ok, ^algorithm, encoded} = Digest.parse(digest)
      assert byte_size(encoded) == encoded_size
      assert digest == Digest.format(algorithm, :crypto.hash(algorithm, "content"))
      assert {:ok, ^digest} = Digest.compute_for("content", digest)
    end
  end

  test "strictly rejects malformed and unsupported digests" do
    for digest <- [
          "sha256:abc",
          "sha384:" <> String.duplicate("a", 95),
          "sha512:" <> String.duplicate("A", 128),
          "sha256:" <> String.duplicate("g", 64),
          "sha256",
          ":"
        ] do
      assert {:error, :invalid_digest} = Digest.parse(digest)
    end

    assert {:error, :unsupported_digest_algorithm} =
             Digest.parse("md5:" <> String.duplicate("a", 32))

    assert {:error, :unsupported_digest_algorithm} =
             Digest.parse("SHA256:" <> String.duplicate("a", 64))
  end

  test "compares digests without conflating algorithms" do
    sha256 = Digest.compute("content", :sha256)
    sha512 = Digest.compute("content", :sha512)

    assert Digest.equal?(sha256, sha256)
    refute Digest.equal?(sha256, Digest.compute("different", :sha256))
    refute Digest.equal?(sha256, sha512)
    assert Digest.same_algorithm?(sha256, Digest.compute("different", :sha256))
    refute Digest.same_algorithm?(sha256, sha512)
  end
end
