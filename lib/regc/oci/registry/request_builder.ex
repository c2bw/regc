defmodule Regc.Oci.Registry.RequestBuilder do
  @moduledoc false

  alias Regc.Host
  alias Regc.Oci.{Descriptor, MediaType, Reference}
  alias Regc.Oci.Transport.Request

  @spec manifest(Reference.t(), non_neg_integer(), Request.method()) :: Request.t()
  def manifest(%Reference{} = reference, max_bytes, method \\ :get) do
    selector = reference |> Reference.selector() |> URI.encode_www_form()

    request(
      reference,
      "manifests/#{selector}",
      max_bytes,
      Enum.join(MediaType.manifest_types(), ", "),
      method
    )
  end

  @spec blob(Reference.t(), Descriptor.t(), non_neg_integer(), Request.method()) :: Request.t()
  def blob(%Reference{} = reference, %Descriptor{} = descriptor, max_bytes, method \\ :get) do
    digest = URI.encode_www_form(descriptor.digest)
    request(reference, "blobs/#{digest}", max_bytes, descriptor.media_type, method)
  end

  @doc false
  @spec upload(
          Reference.t(),
          non_neg_integer(),
          Request.method(),
          keyword()
        ) :: Request.t()
  def upload(%Reference{} = reference, max_bytes, method \\ :post, query \\ []) do
    request = request(reference, "blobs/uploads/", max_bytes, "application/json", method)

    url =
      if query == [],
        do: request.url,
        else: request.url <> "?" <> URI.encode_query(query)

    %{request | url: url}
  end

  @doc false
  @spec listing(Reference.t(), String.t(), non_neg_integer(), keyword()) :: Request.t()
  def listing(%Reference{} = reference, endpoint, max_bytes, opts \\ []) do
    query = Keyword.get(opts, :query, [])
    accept = Keyword.get(opts, :accept, "application/json")

    url =
      api_origin(reference) <>
        listing_endpoint(reference, endpoint) <>
        if(query == [], do: "", else: "?" <> URI.encode_query(query))

    get_url(url, max_bytes, accept, reference)
  end

  @doc false
  @spec page(String.t(), non_neg_integer(), String.t(), Reference.t() | nil) :: Request.t()
  def page(url, max_bytes, accept \\ "application/json", reference \\ nil) do
    get_url(url, max_bytes, accept, reference)
  end

  defp request(reference, endpoint, max_bytes, accept, method) do
    %Request{
      method: method,
      url: content_url(reference, reference.host, endpoint),
      max_body_bytes: max_bytes,
      response_mode: {:buffer, max_bytes},
      metadata: request_metadata(reference, endpoint, method),
      headers: [
        {"accept", accept},
        {"accept-encoding", "identity"},
        {"user-agent", Regc.Oci.Transport.user_agent()}
      ]
    }
  end

  @doc false
  @spec registry_host(Reference.t()) :: String.t()
  def registry_host(%Reference{api_registry: api_registry}) when is_binary(api_registry),
    do: api_registry

  def registry_host(%Reference{registry: registry})
      when registry in ["docker.io", "index.docker.io"],
      do: "registry-1.docker.io"

  def registry_host(%Reference{registry: registry}), do: registry

  @doc false
  @spec repository_path(Reference.t()) :: String.t()
  def repository_path(reference) do
    reference.repository
    |> String.split("/")
    |> Enum.map_join("/", &URI.encode_www_form/1)
  end

  defp get_url(url, max_bytes, accept, reference) do
    %Request{
      method: :get,
      url: url,
      max_body_bytes: max_bytes,
      response_mode: {:buffer, max_bytes},
      metadata: request_metadata(reference),
      headers: [
        {"accept", accept},
        {"accept-encoding", "identity"},
        {"user-agent", Regc.Oci.Transport.user_agent()}
      ]
    }
  end

  defp api_origin(reference) do
    "#{reference.scheme}://#{registry_host(reference)}"
  end

  defp request_metadata(%Reference{host: %Host{} = host}),
    do: %{regc_host: host, logical_registry: host.name}

  defp request_metadata(_reference), do: %{}

  defp request_metadata(%Reference{host: %Host{} = host} = reference, endpoint, method)
       when method in [:get, :head] do
    request_metadata(reference)
    |> Map.put(
      :mirror_candidates,
      Enum.map(host.resolved_mirrors, fn mirror ->
        %{
          host: mirror,
          logical_registry: mirror.name,
          url:
            reference
            |> content_url(mirror, endpoint)
            |> maybe_add_upstream_namespace(host, mirror)
        }
      end)
    )
  end

  defp request_metadata(reference, _endpoint, _method),
    do: request_metadata(reference)

  defp content_url(reference, nil, endpoint) do
    "#{api_origin(reference)}/v2#{reference.path_prefix || ""}/#{repository_path(reference)}/#{endpoint}"
  end

  defp content_url(reference, %Host{} = host, endpoint) do
    "#{host_scheme(host, reference.scheme)}://#{host.hostname}/v2#{host.path_prefix}/#{repository_path(reference)}/#{endpoint}"
  end

  defp host_scheme(%Host{tls: :disabled}, _fallback), do: "http"
  defp host_scheme(%Host{}, _fallback), do: "https"

  defp maybe_add_upstream_namespace(url, primary, mirror) do
    if String.downcase(primary.hostname) == String.downcase(mirror.hostname) do
      url
    else
      url <> "?" <> URI.encode_query(ns: primary.hostname)
    end
  end

  defp listing_endpoint(%Reference{path_prefix: prefix}, "/v2/_catalog")
       when prefix in [nil, ""],
       do: "/v2/_catalog"

  defp listing_endpoint(%Reference{}, "/v2/_catalog"), do: "/v2/_catalog"

  defp listing_endpoint(%Reference{path_prefix: prefix}, "/v2" <> rest)
       when is_binary(prefix),
       do: "/v2" <> prefix <> rest

  defp listing_endpoint(_reference, endpoint), do: endpoint
end
