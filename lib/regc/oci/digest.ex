defmodule Regc.Oci.Digest do
  @moduledoc false

  @sha256_size 64

  @spec parse(String.t()) ::
          {:ok, :sha256, String.t()} | {:error, :invalid_digest | :unsupported_digest_algorithm}
  def parse(digest) when is_binary(digest) do
    case String.split(digest, ":", parts: 2) do
      ["sha256", encoded]
      when byte_size(encoded) == @sha256_size ->
        if encoded =~ ~r/\A[0-9a-f]{64}\z/ do
          {:ok, :sha256, encoded}
        else
          {:error, :invalid_digest}
        end

      ["sha256", _encoded] ->
        {:error, :invalid_digest}

      [algorithm, _encoded] when algorithm != "" ->
        {:error, :unsupported_digest_algorithm}

      _other ->
        {:error, :invalid_digest}
    end
  end

  def parse(_digest), do: {:error, :invalid_digest}

  @spec compute(binary()) :: String.t()
  def compute(bytes) when is_binary(bytes) do
    "sha256:" <> (:crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower))
  end

  @spec equal?(String.t(), String.t()) :: boolean()
  def equal?(left, right) when is_binary(left) and is_binary(right) do
    byte_size(left) == byte_size(right) and :crypto.hash_equals(left, right)
  end

  def equal?(_left, _right), do: false
end
