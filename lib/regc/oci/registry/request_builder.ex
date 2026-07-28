defmodule Regc.Oci.Registry.RequestBuilder do
  @moduledoc false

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
  @spec listing(Reference.t(), String.t(), non_neg_integer(), keyword()) :: Request.t()
  def listing(%Reference{} = reference, endpoint, max_bytes, opts \\ []) do
    query = Keyword.get(opts, :query, [])
    accept = Keyword.get(opts, :accept, "application/json")

    url =
      "#{reference.scheme}://#{registry_host(reference)}#{endpoint}" <>
        if(query == [], do: "", else: "?" <> URI.encode_query(query))

    get_url(url, max_bytes, accept)
  end

  @doc false
  @spec page(String.t(), non_neg_integer(), String.t()) :: Request.t()
  def page(url, max_bytes, accept \\ "application/json") do
    get_url(url, max_bytes, accept)
  end

  defp request(reference, endpoint, max_bytes, accept, method) do
    %Request{
      method: method,
      url:
        "#{reference.scheme}://#{registry_host(reference)}/v2/#{repository_path(reference)}/#{endpoint}",
      max_body_bytes: max_bytes,
      response_mode: {:buffer, max_bytes},
      headers: [
        {"accept", accept},
        {"accept-encoding", "identity"},
        {"user-agent", Regc.Oci.Transport.user_agent()}
      ]
    }
  end

  @doc false
  @spec registry_host(Reference.t()) :: String.t()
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

  defp get_url(url, max_bytes, accept) do
    %Request{
      method: :get,
      url: url,
      max_body_bytes: max_bytes,
      response_mode: {:buffer, max_bytes},
      headers: [
        {"accept", accept},
        {"accept-encoding", "identity"},
        {"user-agent", Regc.Oci.Transport.user_agent()}
      ]
    }
  end
end
