defmodule Regc.Oci.Transport.Http.BodyReader do
  @moduledoc false

  alias Regc.Oci.Transport.Http.{BodyBuffer, Deadline, HeadReader, Socket, Stream, Syntax}

  @read_chunk_bytes 16 * 1024

  @spec read(Socket.t(), map(), non_neg_integer() | :infinity, Deadline.t()) ::
          {:ok, binary()} | {:error, term()}
  def read(socket, headers, max_bytes, deadline) do
    transfer_encoding = Map.get(headers, "transfer-encoding")
    content_length = Syntax.parse_content_length(headers)

    cond do
      not is_nil(transfer_encoding) and content_length != :none ->
        {:error, :invalid_body_framing}

      content_length == :invalid ->
        {:error, :invalid_body_framing}

      Syntax.chunked?(transfer_encoding) ->
        read_chunked_body(socket, max_bytes, deadline)

      is_nil(transfer_encoding) and match?({:ok, _size}, content_length) ->
        {:ok, size} = content_length

        with :ok <- check_size(size, max_bytes, %{declared: size}),
             :ok <- Socket.setopts(socket, packet: :raw),
             {:ok, body} <- read_exact(socket, size, deadline) do
          {:ok, body}
        end

      is_nil(transfer_encoding) and content_length == :none ->
        with :ok <- Socket.setopts(socket, packet: :raw) do
          read_until_closed(socket, max_bytes, deadline)
        end

      true ->
        {:error, :unsupported_transfer_encoding}
    end
  end

  defp read_chunked_body(socket, max_bytes, deadline) do
    read_chunks(socket, BodyBuffer.new(max_bytes), deadline)
  end

  defp read_chunks(socket, buffer, deadline) do
    with :ok <- Socket.setopts(socket, packet: :line),
         {:ok, line} <- Stream.recv(socket, 0, deadline),
         {:ok, chunk_size} <- Syntax.parse_chunk_size(line) do
      if chunk_size == 0 do
        with {:ok, _trailers, _size} <- HeadReader.read_headers(socket, %{}, 0, deadline) do
          {:ok, BodyBuffer.finish(buffer)}
        end
      else
        with :ok <- BodyBuffer.ensure_capacity(buffer, chunk_size),
             :ok <- Socket.setopts(socket, packet: :raw),
             {:ok, chunk} <- read_exact(socket, chunk_size, deadline),
             {:ok, "\r\n"} <- read_exact(socket, 2, deadline),
             {:ok, buffer} <- BodyBuffer.append(buffer, chunk) do
          read_chunks(socket, buffer, deadline)
        else
          {:ok, _invalid_terminator} -> {:error, :invalid_chunk_terminator}
          error -> error
        end
      end
    end
  end

  defp read_exact(_socket, 0, _deadline), do: {:ok, ""}

  defp read_exact(socket, size, deadline) do
    read_exact(socket, size, [], deadline)
  end

  defp read_exact(_socket, 0, chunks, _deadline) do
    {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}
  end

  defp read_exact(socket, remaining, chunks, deadline) do
    requested = min(remaining, @read_chunk_bytes)

    case Stream.recv(socket, requested, deadline) do
      {:ok, chunk} when byte_size(chunk) <= remaining ->
        read_exact(socket, remaining - byte_size(chunk), [chunk | chunks], deadline)

      {:ok, _chunk} ->
        {:error, :invalid_body_length}

      {:error, :closed} ->
        {:error, :closed}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_until_closed(socket, max_bytes, deadline) do
    read_until_closed_loop(socket, BodyBuffer.new(max_bytes), deadline)
  end

  defp read_until_closed_loop(socket, buffer, deadline) do
    case Stream.recv(socket, 0, deadline) do
      {:ok, chunk} ->
        with {:ok, buffer} <- BodyBuffer.append(buffer, chunk) do
          read_until_closed_loop(socket, buffer, deadline)
        end

      {:error, :closed} ->
        {:ok, BodyBuffer.finish(buffer)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp check_size(_size, :infinity, _details), do: :ok
  defp check_size(size, max_bytes, _details) when size <= max_bytes, do: :ok

  defp check_size(_size, max_bytes, details),
    do: {:error, {:body_too_large, Map.put(details, :limit, max_bytes)}}
end
