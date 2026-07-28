defmodule Regc.Oci.Transport.Http.RequestBody do
  @moduledoc false

  alias Regc.Oci.Transport.Request
  alias Regc.Oci.Transport.Http.Connector

  @type prepared :: %{
          body: :none | {:iodata, iodata()} | {:stream, Enumerable.t()},
          framing: :none | {:length, non_neg_integer()} | :chunked,
          headers: [{String.t(), String.t()}]
        }

  @spec prepare(Request.t()) :: {:ok, prepared()} | {:error, term()}
  def prepare(%Request{body: :none, content_length: content_length, method: method}) do
    case content_length do
      :unknown ->
        headers =
          if method in [:post, :put, :patch],
            do: [{"content-length", "0"}],
            else: []

        {:ok, %{body: :none, framing: :none, headers: headers}}

      0 ->
        {:ok, %{body: :none, framing: :none, headers: [{"content-length", "0"}]}}

      value when is_integer(value) and value > 0 ->
        {:error, {:invalid_body_length, %{actual: 0, expected: value}}}

      _other ->
        {:error, {:invalid_request, :content_length}}
    end
  end

  def prepare(%Request{body: {:iodata, data}, content_length: content_length}) do
    with {:ok, size} <- iodata_length(data),
         :ok <- validate_declared_length(content_length, size) do
      {:ok,
       %{
         body: {:iodata, data},
         framing: {:length, size},
         headers: [{"content-length", Integer.to_string(size)}]
       }}
    end
  end

  def prepare(%Request{body: {:stream, enumerable}, content_length: content_length}) do
    prepare_stream(enumerable, content_length)
  end

  def prepare(%Request{body: {:factory, factory}, content_length: content_length})
      when is_function(factory, 0) do
    case invoke_factory(factory) do
      {:ok, enumerable} -> prepare_stream(enumerable, content_length)
      {:error, _reason} = error -> error
    end
  end

  def prepare(%Request{body: {:factory, _factory}}),
    do: {:error, {:invalid_request, :body}}

  def prepare(%Request{}), do: {:error, {:invalid_request, :body}}

  @spec send(Connector.socket(), prepared(), integer() | :infinity) ::
          :ok | {:error, term()}
  def send(_socket, %{body: :none}, _deadline), do: :ok

  def send(socket, %{body: {:iodata, data}}, deadline) do
    Connector.send(socket, data, deadline)
  end

  def send(socket, %{body: {:stream, enumerable}, framing: framing}, deadline) do
    stream(enumerable, socket, framing, deadline)
  end

  defp prepare_stream(enumerable, :unknown) do
    with :ok <- validate_enumerable(enumerable) do
      {:ok,
       %{
         body: {:stream, enumerable},
         framing: :chunked,
         headers: [{"transfer-encoding", "chunked"}]
       }}
    end
  end

  defp prepare_stream(enumerable, content_length)
       when is_integer(content_length) and content_length >= 0 do
    with :ok <- validate_enumerable(enumerable) do
      {:ok,
       %{
         body: {:stream, enumerable},
         framing: {:length, content_length},
         headers: [{"content-length", Integer.to_string(content_length)}]
       }}
    end
  end

  defp prepare_stream(_enumerable, _content_length),
    do: {:error, {:invalid_request, :content_length}}

  defp invoke_factory(factory) do
    {:ok, factory.()}
  rescue
    cause -> {:error, {:request_body_factory, cause}}
  catch
    kind, cause -> {:error, {:request_body_factory, {kind, cause}}}
  end

  defp stream(enumerable, socket, framing, deadline) do
    result =
      Enumerable.reduce(
        enumerable,
        {:cont, {:ok, 0}},
        fn chunk, {:ok, sent} ->
          case send_chunk(socket, chunk, framing, sent, deadline) do
            {:ok, next_sent} -> {:cont, {:ok, next_sent}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end
      )

    case result do
      {:done, {:ok, sent}} ->
        finish_stream(socket, framing, sent, deadline)

      {:halted, {:error, reason}} ->
        {:error, reason}

      {:suspended, _acc, continuation} ->
        _ = continuation.({:halt, {:error, :request_body_suspended}})
        {:error, :request_body_suspended}
    end
  rescue
    cause -> {:error, {:request_body_stream, cause}}
  catch
    kind, cause -> {:error, {:request_body_stream, {kind, cause}}}
  end

  defp send_chunk(socket, chunk, {:length, expected}, sent, deadline) do
    with {:ok, size} <- iodata_length(chunk),
         :ok <- ensure_within_length(sent, size, expected),
         :ok <- maybe_send(socket, chunk, size, deadline) do
      {:ok, sent + size}
    end
  end

  defp send_chunk(socket, chunk, :chunked, sent, deadline) do
    with {:ok, size} <- iodata_length(chunk),
         :ok <- send_chunk_frame(socket, chunk, size, deadline) do
      {:ok, sent + size}
    end
  end

  defp maybe_send(_socket, _chunk, 0, _deadline), do: :ok
  defp maybe_send(socket, chunk, _size, deadline), do: Connector.send(socket, chunk, deadline)

  defp send_chunk_frame(_socket, _chunk, 0, _deadline), do: :ok

  defp send_chunk_frame(socket, chunk, size, deadline) do
    Connector.send(
      socket,
      [Integer.to_string(size, 16), "\r\n", chunk, "\r\n"],
      deadline
    )
  end

  defp finish_stream(_socket, {:length, expected}, expected, _deadline), do: :ok

  defp finish_stream(_socket, {:length, expected}, actual, _deadline) do
    {:error, {:invalid_body_length, %{actual: actual, expected: expected}}}
  end

  defp finish_stream(socket, :chunked, _sent, deadline) do
    Connector.send(socket, "0\r\n\r\n", deadline)
  end

  defp ensure_within_length(sent, size, expected) when sent + size <= expected, do: :ok

  defp ensure_within_length(sent, size, expected) do
    {:error, {:invalid_body_length, %{actual: sent + size, expected: expected}}}
  end

  defp validate_declared_length(:unknown, _actual), do: :ok
  defp validate_declared_length(actual, actual), do: :ok

  defp validate_declared_length(expected, actual)
       when is_integer(expected) and expected >= 0 do
    {:error, {:invalid_body_length, %{actual: actual, expected: expected}}}
  end

  defp validate_declared_length(_expected, _actual),
    do: {:error, {:invalid_request, :content_length}}

  defp validate_enumerable(enumerable) do
    if Enumerable.impl_for(enumerable),
      do: :ok,
      else: {:error, {:invalid_request, :body}}
  end

  defp iodata_length(data) do
    {:ok, IO.iodata_length(data)}
  rescue
    cause -> {:error, {:invalid_request_body, cause}}
  end
end
