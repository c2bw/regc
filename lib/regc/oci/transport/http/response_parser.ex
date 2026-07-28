defmodule Regc.Oci.Transport.Http.ResponseParser do
  @moduledoc false

  alias Regc.Oci.Transport.{Reader, Request, Response}
  alias Regc.Oci.Transport.Http.{BodyReader, Deadline, HeadReader, Socket, Syntax}

  @max_informational_responses 16

  @type socket :: Socket.t()
  @type deadline :: Deadline.t()

  @spec read(socket(), non_neg_integer() | :infinity, deadline()) ::
          {:ok, Response.t()} | {:error, term()}
  def read(socket, max_bytes, deadline) do
    read(socket, :get, max_bytes, deadline)
  end

  @spec read(socket(), Request.method(), non_neg_integer() | :infinity, deadline()) ::
          {:ok, Response.t()} | {:error, term()}
  def read(socket, method, max_bytes, deadline) do
    case read_response(socket, method, {:buffer, max_bytes}, deadline) do
      {:ok, response, _disposition} -> {:ok, response}
      {:error, _reason} = error -> error
    end
  end

  @spec read_response(
          socket(),
          Request.method(),
          Request.response_mode(),
          deadline(),
          (socket() -> :ok) | nil
        ) ::
          {:ok, Response.t(), :close | :transferred | :reusable}
          | {:error, term()}
  def read_response(socket, method, response_mode, deadline, release \\ nil) do
    do_read_response(
      socket,
      method,
      response_mode,
      deadline,
      release,
      @max_informational_responses
    )
  end

  defp do_read_response(
         socket,
         method,
         response_mode,
         deadline,
         release,
         informational_left
       ) do
    with {:ok, version, status, headers} <-
           HeadReader.read_with_version(socket, deadline) do
      cond do
        status == 101 ->
          {:error, :unsupported_protocol_switch}

        status in 100..199 and informational_left == 0 ->
          {:error, :too_many_informational_responses}

        status in 100..199 ->
          do_read_response(
            socket,
            method,
            response_mode,
            deadline,
            release,
            informational_left - 1
          )

        response_body?(method, status) ->
          read_body(
            socket,
            status,
            headers,
            response_mode,
            deadline,
            reusable_release(version, headers, release)
          )

        true ->
          disposition =
            if reusable_bodyless_response?(method, status, headers) and
                 persistent_connection?(version, headers) and
                 is_function(release, 1),
               do: :reusable,
               else: :close

          {:ok, %Response{status: status, headers: headers, body: ""}, disposition}
      end
    end
  end

  defp read_body(
         socket,
         status,
         headers,
         {:buffer, max_bytes},
         deadline,
         release
       ) do
    with {:ok, body} <- BodyReader.read(socket, headers, max_bytes, deadline) do
      disposition = if is_function(release, 1), do: :reusable, else: :close
      {:ok, %Response{status: status, headers: headers, body: body}, disposition}
    end
  end

  defp read_body(socket, status, headers, :stream, deadline, release) do
    with {:ok, reader, disposition} <-
           Reader.open(socket, headers, deadline, release) do
      {:ok,
       %Response{
         status: status,
         headers: headers,
         body: reader,
         close: fn -> Reader.close(reader) end
       }, disposition}
    end
  end

  defp response_body?(:head, _status), do: false
  defp response_body?(_method, status), do: status in 200..299 and status not in [204, 205]

  defp reusable_bodyless_response?(:head, _status, _headers), do: true
  defp reusable_bodyless_response?(_method, 304, _headers), do: true

  defp reusable_bodyless_response?(_method, status, headers) when status in [204, 205] do
    is_nil(Map.get(headers, "transfer-encoding")) and
      Syntax.parse_content_length(headers) in [:none, {:ok, 0}]
  end

  defp reusable_bodyless_response?(_method, _status, _headers), do: false

  defp reusable_release(version, headers, release) when is_function(release, 1) do
    if persistent_connection?(version, headers) and self_delimited?(headers),
      do: release,
      else: nil
  end

  defp reusable_release(_version, _headers, _release), do: nil

  defp self_delimited?(headers) do
    Syntax.chunked?(Map.get(headers, "transfer-encoding")) or
      match?({:ok, _size}, Syntax.parse_content_length(headers))
  end

  defp persistent_connection?(version, headers) do
    tokens =
      headers
      |> Map.get("connection", "")
      |> String.split(",")
      |> Enum.map(&(&1 |> String.trim() |> String.downcase()))

    cond do
      "close" in tokens -> false
      version == :http_1_1 -> true
      version == :http_1_0 -> "keep-alive" in tokens
    end
  end
end
