defmodule Regc.Oci.Transport.Http.Redirect.TargetPolicy do
  @moduledoc false

  alias Regc.Host, as: HostConfig
  alias Regc.Oci.Options
  alias Regc.Oci.Registry.Host
  alias Regc.Oci.Transport.Address
  alias Regc.Oci.Transport.Http.RequestEncoder

  @type address_resolver :: (String.t() ->
                               {:ok, [Address.address()]} | {:error, term()})

  @spec resolve(
          String.t(),
          String.t(),
          Options.t(),
          Address.address(),
          address_resolver()
        ) :: {:ok, String.t(), [Address.address()]} | {:error, term()}
  def resolve(source_url, location, options, source_address, resolve_addresses) do
    with {:ok, target_url, target_uri} <- target(source_url, location),
         {:ok, target_addresses} <-
           validate_target(
             source_url,
             target_uri,
             options,
             source_address,
             resolve_addresses
           ) do
      {:ok, target_url, target_addresses}
    end
  end

  defp target(source_url, location) do
    target =
      source_url
      |> URI.parse()
      |> URI.merge(location)
      |> Map.put(:fragment, nil)

    if RequestEncoder.valid_uri?(target) do
      {:ok, URI.to_string(target), target}
    else
      {:error, {:invalid_redirect, location}}
    end
  rescue
    _cause -> {:error, {:invalid_redirect, location}}
  end

  defp validate_target(
         source_url,
         %URI{scheme: "https", host: target_host},
         _options,
         source_address,
         resolve_addresses
       ) do
    source = URI.parse(source_url)

    if source.scheme in ["http", "https"] do
      validate_scope(source_address, target_host, resolve_addresses)
    else
      {:error, :invalid_redirect}
    end
  end

  defp validate_target(
         source_url,
         %URI{scheme: "http", host: host},
         %Options{} = options,
         source_address,
         resolve_addresses
       ) do
    source_host = URI.parse(source_url).host

    with {:ok, addresses} <- validate_scope(source_address, host, resolve_addresses) do
      if options.allow_insecure or
           configured_plain_http?(options.host_configs, host) or
           (Host.local?(source_host) and Host.local?(host)) do
        {:ok, addresses}
      else
        {:error, {:insecure_redirect, URI.to_string(%URI{scheme: "http", host: host})}}
      end
    end
  end

  defp configured_plain_http?(host_configs, host) do
    case HostConfig.endpoint_config(host_configs, %URI{scheme: "http", host: host}) do
      %HostConfig{tls: :disabled} -> true
      _host -> HostConfig.tls_disabled?(host_configs, host)
    end
  end

  defp validate_scope(source_address, target_host, resolve_addresses) do
    with {:ok, target_addresses} <- resolve_addresses.(target_host) do
      if Address.public_to_private?([source_address], target_addresses) do
        {:error, {:private_redirect, target_host}}
      else
        {:ok, target_addresses}
      end
    end
  end
end
