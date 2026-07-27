defmodule Regc.Oci.Registry.BearerAuth.RealmPolicy do
  @moduledoc false

  alias Regc.Oci.Options
  alias Regc.Oci.Registry.Host
  alias Regc.Oci.Transport.{Address, Request, Response}
  alias Regc.Oci.Transport.Http.{Connector, Deadline, Origin}

  @type validation ::
          {:ok, URI.t(), [Address.address()] | nil}
          | {:error, :unsafe_realm}
          | {:error, {:transport, term()}}

  @spec validate(String.t(), Response.t(), Request.t(), Options.t()) :: validation()
  def validate(realm, response, request, options) do
    uri = realm |> URI.parse() |> normalize_origin()
    request_url = response.request_url || request.url

    cond do
      not valid_realm_uri?(uri) ->
        {:error, :unsafe_realm}

      Origin.same?(request_url, URI.to_string(uri)) ->
        with {:ok, uri} <- validate_scheme(uri, options) do
          same_origin_addresses(uri, response, options)
        end

      true ->
        with {:ok, uri} <- validate_scheme(uri, options) do
          external_addresses(uri, response, options)
        end
    end
  rescue
    _cause -> {:error, :unsafe_realm}
  end

  defp normalize_origin(%URI{} = uri) do
    %{
      uri
      | scheme: downcase(uri.scheme),
        host: downcase(uri.host)
    }
  end

  defp downcase(value) when is_binary(value), do: String.downcase(value)
  defp downcase(value), do: value

  defp valid_realm_uri?(%URI{
         scheme: scheme,
         host: host,
         userinfo: nil,
         fragment: nil
       })
       when scheme in ["http", "https"] and is_binary(host) and host != "",
       do: true

  defp valid_realm_uri?(_uri), do: false

  defp validate_scheme(%URI{scheme: "https"} = uri, _options), do: {:ok, uri}

  defp validate_scheme(%URI{scheme: "http", host: host} = uri, options) do
    if options.allow_insecure or Host.local?(host),
      do: {:ok, uri},
      else: {:error, :unsafe_realm}
  end

  defp same_origin_addresses(uri, response, options) do
    if builtin_transport?(options) do
      case response.source_address do
        address when is_tuple(address) -> {:ok, uri, [address]}
        _other -> {:error, :unsafe_realm}
      end
    else
      {:ok, uri, nil}
    end
  end

  defp external_addresses(uri, response, options) do
    if builtin_transport?(options) do
      case response.source_address do
        source_address when is_tuple(source_address) ->
          case Connector.resolve(
                 uri.host,
                 options,
                 nil,
                 Deadline.new(options.timeout)
               ) do
            {:ok, target_addresses} ->
              if Address.public_to_private?([source_address], target_addresses),
                do: {:error, :unsafe_realm},
                else: {:ok, uri, target_addresses}

            {:error, reason} ->
              {:error, {:transport, reason}}
          end

        _other ->
          {:error, :unsafe_realm}
      end
    else
      {:ok, uri, nil}
    end
  end

  defp builtin_transport?(%Options{transport: transport}),
    do: transport in [nil, Regc.Oci.Transport.Http]
end
