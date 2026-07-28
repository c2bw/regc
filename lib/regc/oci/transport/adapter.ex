defmodule Regc.Oci.Transport.Adapter do
  @moduledoc false

  alias Regc.Oci.Options
  alias Regc.Oci.Transport.{Failure, Reader, Request, Response}

  @spec request(Request.t(), Options.t()) ::
          {:ok, Response.t()} | {:error, Failure.t()}
  def request(%Request{} = request, %Options{} = opts) do
    case dispatch(request, opts) do
      {:ok, response} ->
        normalize_result(response)

      {:error, reason} ->
        {:error, Failure.from_transport(reason)}

      other ->
        {:error, Failure.invalid_result(other)}
    end
  rescue
    cause -> {:error, Failure.callback_exception(cause)}
  catch
    kind, cause -> {:error, Failure.callback_control(kind, cause)}
  end

  defp dispatch(request, opts) do
    transport = opts.transport || Regc.Oci.Transport.Http

    case transport do
      transport when is_function(transport, 1) ->
        transport.(request)

      transport when is_atom(transport) ->
        dispatch_module(transport, request, opts)

      _transport ->
        {:error, {:invalid_option, :transport}}
    end
  end

  defp dispatch_module(transport, request, opts) do
    if Code.ensure_loaded?(transport) and function_exported?(transport, :request, 2) do
      transport.request(request, opts)
    else
      {:error, {:invalid_option, :transport}}
    end
  end

  defp normalize_result(%{status: status} = response)
       when is_integer(status) and status in 100..599 and status != 200 do
    headers =
      case normalize_headers(Map.get(response, :headers, %{})) do
        {:ok, normalized} -> normalized
        :error -> %{}
      end

    {:ok,
     %Response{
       status: status,
       headers: headers,
       body: "",
       request_url: Map.get(response, :request_url),
       source_address: Map.get(response, :source_address),
       close: Map.get(response, :close),
       metadata: Map.get(response, :metadata, %{})
     }}
  end

  defp normalize_result(response) do
    case normalize_response(response) do
      {:ok, normalized} -> {:ok, normalized}
      :error -> {:error, Failure.invalid_response(response)}
    end
  end

  @spec normalize_response(term()) :: {:ok, Response.t()} | :error
  def normalize_response(%Response{status: status, body: body, headers: headers} = response)
      when is_integer(status) and status >= 0 and
             (is_binary(body) or is_struct(body, Reader)) do
    case normalize_headers(headers) do
      {:ok, normalized} -> {:ok, %{response | headers: normalized}}
      :error -> :error
    end
  end

  def normalize_response(%{status: status, body: body} = response)
      when is_integer(status) and status >= 0 and
             (is_binary(body) or is_struct(body, Reader)) do
    case normalize_headers(Map.get(response, :headers, %{})) do
      {:ok, headers} ->
        {:ok,
         %Response{
           status: status,
           body: body,
           headers: headers,
           request_url: Map.get(response, :request_url),
           source_address: Map.get(response, :source_address),
           close: Map.get(response, :close),
           metadata: Map.get(response, :metadata, %{})
         }}

      :error ->
        :error
    end
  end

  def normalize_response(_response), do: :error

  defp normalize_headers(headers) when is_map(headers) do
    normalize_header_entries(Map.to_list(headers))
  end

  defp normalize_headers(headers) when is_list(headers), do: normalize_header_entries(headers)
  defp normalize_headers(_headers), do: :error

  defp normalize_header_entries(headers) do
    Enum.reduce_while(headers, {:ok, %{}}, fn {name, value}, {:ok, normalized} ->
      name = name |> to_string() |> String.downcase()
      value = to_string(value)

      cond do
        not Map.has_key?(normalized, name) ->
          {:cont, {:ok, Map.put(normalized, name, value)}}

        name == "www-authenticate" ->
          {:cont, {:ok, Map.update!(normalized, name, &(&1 <> ", " <> value))}}

        true ->
          {:halt, :error}
      end
    end)
  rescue
    _cause -> :error
  end
end
