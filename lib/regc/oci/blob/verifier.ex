defmodule Regc.Oci.Blob.Verifier do
  @moduledoc false

  alias Regc.Oci.{Content, Descriptor}

  @spec validate_declared_size(Descriptor.t(), term()) ::
          :ok | {:error, :invalid_limit | {:declared_too_large, map()}}
  def validate_declared_size(%Descriptor{} = descriptor, max_bytes)
      when is_integer(max_bytes) and max_bytes >= 0 do
    if descriptor.size <= max_bytes do
      :ok
    else
      {:error, {:declared_too_large, %{declared: descriptor.size, limit: max_bytes}}}
    end
  end

  def validate_declared_size(%Descriptor{}, _max_bytes), do: {:error, :invalid_limit}

  @spec verify(binary(), Descriptor.t()) ::
          :ok | {:error, Content.verification_error()}
  def verify(bytes, %Descriptor{} = descriptor) when is_binary(bytes) do
    Content.verify(bytes, descriptor)
  end
end
