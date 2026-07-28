defmodule Regc.Oci.Transport.Http.ResponseParser do
  @moduledoc false

  alias Regc.Oci.Transport.{Reader, Request, Response}
  alias Regc.Oci.Transport.Http.{BodyReader, Deadline, HeadReader, Socket}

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
          deadline()
        ) :: {:ok, Response.t(), :close | :transferred} | {:error, term()}
  def read_response(socket, method, response_mode, deadline) do
    read_response(
      socket,
      method,
      response_mode,
      deadline,
      @max_informational_responses
    )
  end

  defp read_response(socket, method, response_mode, deadline, informational_left) do
    with {:ok, status, headers} <- HeadReader.read(socket, deadline) do
      cond do
        status == 101 ->
          {:error, :unsupported_protocol_switch}

        status in 100..199 and informational_left == 0 ->
          {:error, :too_many_informational_responses}

        status in 100..199 ->
          read_response(
            socket,
            method,
            response_mode,
            deadline,
            informational_left - 1
          )

        response_body?(method, status) ->
          read_body(socket, status, headers, response_mode, deadline)

        true ->
          {:ok, %Response{status: status, headers: headers, body: ""}, :close}
      end
    end
  end

  defp read_body(socket, status, headers, {:buffer, max_bytes}, deadline) do
    with {:ok, body} <- BodyReader.read(socket, headers, max_bytes, deadline) do
      {:ok, %Response{status: status, headers: headers, body: body}, :close}
    end
  end

  defp read_body(socket, status, headers, :stream, deadline) do
    with {:ok, reader, disposition} <- Reader.open(socket, headers, deadline) do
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
end
