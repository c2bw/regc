defmodule Regc.Oci.Registry.RequestBuilder do
  @moduledoc false

  alias Regc.Oci.{Descriptor, MediaType, Reference}
  alias Regc.Oci.Transport.Request

  @spec manifest(Reference.t(), non_neg_integer()) :: Request.t()
  def manifest(%Reference{} = reference, max_bytes) do
    selector = reference |> Reference.selector() |> URI.encode_www_form()

    request(
      reference,
      "manifests/#{selector}",
      max_bytes,
      Enum.join(MediaType.manifest_types(), ", ")
    )
  end

  @spec blob(Reference.t(), Descriptor.t(), non_neg_integer()) :: Request.t()
  def blob(%Reference{} = reference, %Descriptor{} = descriptor, max_bytes) do
    digest = URI.encode_www_form(descriptor.digest)
    request(reference, "blobs/#{digest}", max_bytes, descriptor.media_type)
  end

  defp request(reference, endpoint, max_bytes, accept) do
    %Request{
      method: :get,
      url:
        "#{reference.scheme}://#{registry_host(reference)}/v2/#{repository_path(reference)}/#{endpoint}",
      max_body_bytes: max_bytes,
      headers: [
        {"accept", accept},
        {"accept-encoding", "identity"},
        {"user-agent", Regc.Oci.Transport.user_agent()}
      ]
    }
  end

  defp registry_host(%Reference{registry: registry})
       when registry in ["docker.io", "index.docker.io"],
       do: "registry-1.docker.io"

  defp registry_host(%Reference{registry: registry}), do: registry

  defp repository_path(reference) do
    reference.repository
    |> String.split("/")
    |> Enum.map_join("/", &URI.encode_www_form/1)
  end
end
