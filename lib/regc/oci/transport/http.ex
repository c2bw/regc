defmodule Regc.Oci.Transport.Http do
  @moduledoc false

  @behaviour Regc.Oci.Transport

  alias Regc.Oci.Options
  alias Regc.Oci.Transport.{Request, Response}

  alias Regc.Oci.Transport.Http.{
    Connector,
    Deadline,
    Redirect,
    RequestBody,
    RequestEncoder,
    ResponseParser,
    Socket
  }

  @methods [:head, :get, :post, :put, :patch, :delete]

  @spec request(Request.t(), keyword() | Options.t()) ::
          {:ok, Response.t()} | {:error, term()}
  def request(%Request{} = request, opts) when is_list(opts) do
    with {:ok, options} <- Options.parse(opts) do
      request(request, options)
    end
  end

  @impl Regc.Oci.Transport
  def request(%Request{method: method} = request, %Options{} = options)
      when method in @methods do
    with {:ok, max_body_bytes} <- buffered_response_limit(request) do
      deadline = Deadline.new(options.timeout)
      visited = MapSet.new([request.url])

      do_request(
        request,
        options,
        options.max_redirects,
        visited,
        deadline,
        request.resolved_addresses,
        max_body_bytes
      )
    end
  end

  def request(%Request{}, %Options{}), do: {:error, {:invalid_request, :method}}
  def request(%Request{}, _opts), do: {:error, {:invalid_option, :options}}

  defp do_request(
         request,
         options,
         redirects_left,
         visited,
         deadline,
         resolved_addresses,
         max_body_bytes
       ) do
    with {:ok, uri} <- RequestEncoder.parse_url(request.url),
         {:ok, prepared_body} <- RequestBody.prepare(request),
         {:ok, addresses} <-
           Connector.resolve(uri.host, options, resolved_addresses, deadline),
         {:ok, response, source_address} <-
           perform_request(
             request,
             prepared_body,
             uri,
             addresses,
             options,
             deadline,
             max_body_bytes
           ) do
      resolve_addresses = fn host ->
        Connector.resolve(host, options, nil, deadline)
      end

      case Redirect.evaluate(
             response,
             request,
             options,
             redirects_left,
             visited,
             source_address,
             resolve_addresses
           ) do
        {:redirect, redirected_request, target_addresses, next_visited} ->
          do_request(
            redirected_request,
            options,
            redirects_left - 1,
            next_visited,
            deadline,
            target_addresses,
            max_body_bytes
          )

        {:ok, %Response{} = response} ->
          {:ok,
           %{
             response
             | request_url: request.url,
               source_address: source_address
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp perform_request(
         request,
         prepared_body,
         uri,
         addresses,
         options,
         deadline,
         max_body_bytes
       ) do
    case Connector.open(uri, addresses, options, deadline) do
      {:ok, socket, address} ->
        try do
          with :ok <-
                 Connector.send(
                   socket,
                   RequestEncoder.encode(request, uri, prepared_body.headers),
                   deadline
                 ),
               :ok <- RequestBody.send(socket, prepared_body, deadline),
               {:ok, response} <-
                 ResponseParser.read(socket, request.method, max_body_bytes, deadline) do
            {:ok, response, address}
          end
        after
          Socket.close(socket)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp buffered_response_limit(%Request{} = request) do
    case Request.response_mode(request) do
      {:buffer, max_bytes} ->
        with :ok <- validate_max_body_bytes(max_bytes), do: {:ok, max_bytes}

      :stream ->
        {:error, {:unsupported_response_mode, :stream}}

      _other ->
        {:error, {:invalid_request, :response_mode}}
    end
  end

  defp validate_max_body_bytes(:infinity), do: :ok

  defp validate_max_body_bytes(value) when is_integer(value) and value >= 0,
    do: :ok

  defp validate_max_body_bytes(_value), do: {:error, {:invalid_option, :max_body_bytes}}
end
