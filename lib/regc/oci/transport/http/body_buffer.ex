defmodule Regc.Oci.Transport.Http.BodyBuffer do
  @moduledoc false

  @flush_bytes 16 * 1024

  @enforce_keys [:max_bytes]
  defstruct [:max_bytes, segments: [], pending: [], pending_size: 0, size: 0]

  @type t :: %__MODULE__{
          max_bytes: non_neg_integer() | :infinity,
          segments: [binary()],
          pending: [binary()],
          pending_size: non_neg_integer(),
          size: non_neg_integer()
        }

  @spec new(non_neg_integer() | :infinity) :: t()
  def new(max_bytes), do: %__MODULE__{max_bytes: max_bytes}

  @spec ensure_capacity(t(), non_neg_integer()) ::
          :ok | {:error, {:body_too_large, map()}}
  def ensure_capacity(%__MODULE__{} = buffer, additional_bytes) do
    actual = buffer.size + additional_bytes

    if buffer.max_bytes == :infinity or actual <= buffer.max_bytes do
      :ok
    else
      {:error, {:body_too_large, %{actual: actual, limit: buffer.max_bytes}}}
    end
  end

  @spec append(t(), binary()) :: {:ok, t()} | {:error, {:body_too_large, map()}}
  def append(%__MODULE__{} = buffer, chunk) when is_binary(chunk) do
    with :ok <- ensure_capacity(buffer, byte_size(chunk)) do
      pending = [chunk | buffer.pending]
      pending_size = buffer.pending_size + byte_size(chunk)
      size = buffer.size + byte_size(chunk)

      if pending_size >= @flush_bytes do
        segment = pending |> Enum.reverse() |> IO.iodata_to_binary()

        {:ok,
         %{
           buffer
           | segments: [segment | buffer.segments],
             pending: [],
             pending_size: 0,
             size: size
         }}
      else
        {:ok, %{buffer | pending: pending, pending_size: pending_size, size: size}}
      end
    end
  end

  @spec finish(t()) :: binary()
  def finish(%__MODULE__{} = buffer) do
    [Enum.reverse(buffer.segments), Enum.reverse(buffer.pending)]
    |> IO.iodata_to_binary()
  end
end
