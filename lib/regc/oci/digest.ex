defmodule Regc.Oci.Digest do
  @moduledoc false

  @algorithms %{
    "sha256" => {:sha256, 64},
    "sha384" => {:sha384, 96},
    "sha512" => {:sha512, 128}
  }
  @algorithm_atoms Enum.map(@algorithms, fn {_name, {algorithm, _size}} -> algorithm end)

  @type algorithm :: :sha256 | :sha384 | :sha512
  @type parse_error :: :invalid_digest | :unsupported_digest_algorithm

  @spec parse(String.t()) :: {:ok, algorithm(), String.t()} | {:error, parse_error()}
  def parse(digest) when is_binary(digest) do
    case String.split(digest, ":", parts: 2) do
      [name, encoded] when name != "" ->
        parse_encoded(name, encoded)

      _other ->
        {:error, :invalid_digest}
    end
  end

  def parse(_digest), do: {:error, :invalid_digest}

  @spec compute(binary(), algorithm()) :: String.t()
  def compute(bytes, algorithm \\ :sha256)

  def compute(bytes, algorithm)
      when is_binary(bytes) and algorithm in @algorithm_atoms do
    format(algorithm, :crypto.hash(algorithm, bytes))
  end

  def compute(_bytes, algorithm) do
    raise ArgumentError, "unsupported digest algorithm: #{inspect(algorithm)}"
  end

  @doc false
  @spec format(algorithm(), binary()) :: String.t()
  def format(algorithm, hash)
      when algorithm in @algorithm_atoms and is_binary(hash) do
    Atom.to_string(algorithm) <> ":" <> Base.encode16(hash, case: :lower)
  end

  @doc false
  @spec compute_for(binary(), String.t()) ::
          {:ok, String.t()} | {:error, parse_error()}
  def compute_for(bytes, digest) when is_binary(bytes) do
    with {:ok, algorithm, _encoded} <- parse(digest) do
      {:ok, compute(bytes, algorithm)}
    end
  end

  @doc false
  @spec same_algorithm?(String.t(), String.t()) :: boolean()
  def same_algorithm?(left, right) do
    with {:ok, left_algorithm, _encoded} <- parse(left),
         {:ok, right_algorithm, _encoded} <- parse(right) do
      left_algorithm == right_algorithm
    else
      _error -> false
    end
  end

  @spec equal?(String.t(), String.t()) :: boolean()
  def equal?(left, right) when is_binary(left) and is_binary(right) do
    byte_size(left) == byte_size(right) and :crypto.hash_equals(left, right)
  end

  def equal?(_left, _right), do: false

  defp parse_encoded(name, encoded) do
    case Map.fetch(@algorithms, name) do
      {:ok, {algorithm, size}} ->
        if byte_size(encoded) == size and encoded =~ ~r/\A[0-9a-f]+\z/,
          do: {:ok, algorithm, encoded},
          else: {:error, :invalid_digest}

      :error ->
        {:error, :unsupported_digest_algorithm}
    end
  end
end
