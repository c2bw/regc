defmodule Regc.Oci.Content do
  @moduledoc false

  alias Regc.Oci.Digest

  @type verification_error ::
          :invalid_data
          | :invalid_data_limit
          | {:data_too_large, map()}
          | {:size_mismatch, map()}
          | {:digest_mismatch, map()}

  @spec decode_inline(binary(), map(), non_neg_integer() | :infinity) ::
          {:ok, binary()} | {:error, verification_error()}
  def decode_inline(data, descriptor, max_bytes) when is_binary(data) and is_map(descriptor) do
    with {:ok, bytes} <- decode_inline_source(data, descriptor, max_bytes),
         :ok <- verify(bytes, descriptor) do
      {:ok, bytes}
    end
  end

  @doc false
  @spec decode_inline_source(binary(), map(), non_neg_integer() | :infinity) ::
          {:ok, binary()}
          | {:error, :invalid_data | :invalid_data_limit | {:data_too_large, map()}}
  def decode_inline_source(data, descriptor, max_bytes)
      when is_binary(data) and is_map(descriptor) do
    with :ok <- validate_inline_limit(data, descriptor, max_bytes),
         {:ok, bytes} <- decode_base64(data),
         :ok <- validate_actual_limit(bytes, max_bytes) do
      {:ok, bytes}
    end
  end

  @spec verify(binary(), map()) :: :ok | {:error, verification_error()}
  def verify(bytes, descriptor) when is_binary(bytes) and is_map(descriptor) do
    actual_size = byte_size(bytes)
    actual_digest = compute_descriptor_digest(bytes, descriptor.digest)

    cond do
      actual_size != descriptor.size ->
        {:error, {:size_mismatch, %{expected: descriptor.size, actual: actual_size}}}

      not Digest.equal?(actual_digest, descriptor.digest) ->
        {:error, {:digest_mismatch, %{expected: descriptor.digest, actual: actual_digest}}}

      true ->
        :ok
    end
  end

  defp compute_descriptor_digest(bytes, digest) do
    case Digest.compute_for(bytes, digest) do
      {:ok, actual} -> actual
      {:error, _reason} -> Digest.compute(bytes)
    end
  end

  defp validate_inline_limit(_data, _descriptor, :infinity), do: :ok

  defp validate_inline_limit(data, descriptor, max_bytes)
       when is_integer(max_bytes) and max_bytes >= 0 do
    max_encoded_bytes = div(max_bytes + 2, 3) * 4

    cond do
      descriptor.size > max_bytes ->
        {:error, {:data_too_large, %{declared: descriptor.size, limit: max_bytes}}}

      byte_size(data) > max_encoded_bytes ->
        {:error, {:data_too_large, %{encoded: byte_size(data), limit: max_bytes}}}

      true ->
        :ok
    end
  end

  defp validate_inline_limit(_data, _descriptor, _max_bytes),
    do: {:error, :invalid_data_limit}

  defp validate_actual_limit(_bytes, :infinity), do: :ok

  defp validate_actual_limit(bytes, max_bytes) when byte_size(bytes) <= max_bytes, do: :ok

  defp validate_actual_limit(bytes, max_bytes),
    do: {:error, {:data_too_large, %{actual: byte_size(bytes), limit: max_bytes}}}

  defp decode_base64(data) do
    case Base.decode64(data) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, :invalid_data}
    end
  end
end
