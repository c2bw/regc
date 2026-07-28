defmodule Regc.Oci.Transport.Http do
  @moduledoc false

  @behaviour Regc.Oci.Transport

  alias Regc.Oci.Options
  alias Regc.Oci.Transport.{Request, Response}

  alias Regc.Oci.Transport.Http.{
    ConnectionPool,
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
    with {:ok, response_mode} <- response_mode(request) do
      deadline = Deadline.new(options.timeout)
      visited = MapSet.new([request.url])

      do_request(
        request,
        options,
        options.max_redirects,
        visited,
        deadline,
        request.resolved_addresses,
        response_mode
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
         response_mode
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
             response_mode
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
            response_mode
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
         response_mode
       ) do
    pool_key = ConnectionPool.key(uri, request)

    result =
      case ConnectionPool.checkout(options, pool_key, addresses) do
        {:ok, socket, address} ->
          {:ok, socket, address}

        :miss ->
          Connector.open(uri, addresses, options, deadline, request)
      end

    case result do
      {:ok, socket, address} ->
        perform_on_socket(
          socket,
          address,
          request,
          prepared_body,
          uri,
          options,
          pool_key,
          deadline,
          response_mode
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp perform_on_socket(
         socket,
         address,
         request,
         prepared_body,
         uri,
         options,
         pool_key,
         deadline,
         response_mode
       ) do
    release =
      if ConnectionPool.enabled?(options) do
        fn reusable_socket ->
          ConnectionPool.checkin(
            options,
            pool_key,
            reusable_socket,
            address,
            request
          )
        end
      end

    result =
      try do
        with :ok <-
               Connector.send(
                 socket,
                 RequestEncoder.encode(
                   request,
                   uri,
                   prepared_body.headers,
                   connection_mode(options)
                 ),
                 deadline
               ),
             :ok <- RequestBody.send(socket, prepared_body, deadline) do
          ResponseParser.read_response(
            socket,
            request.method,
            response_mode,
            deadline,
            release
          )
        end
      rescue
        cause ->
          Socket.close(socket)
          reraise cause, __STACKTRACE__
      catch
        kind, cause ->
          Socket.close(socket)
          :erlang.raise(kind, cause, __STACKTRACE__)
      end

    case result do
      {:ok, response, :transferred} ->
        {:ok, response, address}

      {:ok, response, :reusable} ->
        release.(socket)
        {:ok, response, address}

      {:ok, response, :close} ->
        Socket.close(socket)
        {:ok, response, address}

      {:error, _reason} = error ->
        Socket.close(socket)
        error
    end
  end

  defp response_mode(%Request{} = request) do
    case Request.response_mode(request) do
      {:buffer, max_bytes} ->
        with :ok <- validate_max_body_bytes(max_bytes),
             do: {:ok, {:buffer, max_bytes}}

      :stream ->
        {:ok, :stream}

      _other ->
        {:error, {:invalid_request, :response_mode}}
    end
  end

  defp validate_max_body_bytes(:infinity), do: :ok

  defp validate_max_body_bytes(value) when is_integer(value) and value >= 0,
    do: :ok

  defp validate_max_body_bytes(_value), do: {:error, {:invalid_option, :max_body_bytes}}

  defp connection_mode(options) do
    if ConnectionPool.enabled?(options), do: :keep_alive, else: :close
  end
end
