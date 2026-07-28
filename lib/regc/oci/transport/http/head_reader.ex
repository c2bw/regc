defmodule Regc.Oci.Transport.Http.HeadReader do
  @moduledoc false

  alias Regc.Oci.Transport.Http.{Deadline, Socket, Stream, Syntax}

  @spec read(Socket.t(), Deadline.t()) ::
          {:ok, non_neg_integer(), map()} | {:error, term()}
  def read(socket, deadline) do
    with {:ok, _version, status, headers} <- read_with_version(socket, deadline) do
      {:ok, status, headers}
    end
  end

  @spec read_with_version(Socket.t(), Deadline.t()) ::
          {:ok, :http_1_0 | :http_1_1, non_neg_integer(), map()}
          | {:error, term()}
  def read_with_version(socket, deadline) do
    with {:ok, version, status, header_size} <- read_status(socket, deadline),
         {:ok, headers, _header_size} <-
           read_headers(socket, %{}, header_size, deadline) do
      {:ok, version, status, headers}
    end
  end

  @spec read_headers(Socket.t(), map(), non_neg_integer(), Deadline.t()) ::
          {:ok, map(), non_neg_integer()} | {:error, term()}
  def read_headers(socket, headers, size, deadline) do
    with {:ok, line} <- Stream.recv(socket, 0, deadline),
         new_size = size + byte_size(line),
         :ok <- check_header_size(new_size) do
      if line in ["\r\n", "\n"] do
        {:ok, headers, new_size}
      else
        with {:ok, name, value} <- Syntax.parse_header(line) do
          headers =
            Map.update(headers, name, value, fn existing -> existing <> ", " <> value end)

          read_headers(socket, headers, new_size, deadline)
        end
      end
    end
  end

  defp read_status(socket, deadline) do
    with {:ok, line} <- Stream.recv(socket, 0, deadline),
         :ok <- check_header_size(byte_size(line)),
         {:ok, version, status} <- Syntax.parse_status_line(line) do
      {:ok, version, status, byte_size(line)}
    end
  end

  defp check_header_size(size) do
    if size <= Socket.max_header_bytes(),
      do: :ok,
      else: {:error, :response_headers_too_large}
  end
end
