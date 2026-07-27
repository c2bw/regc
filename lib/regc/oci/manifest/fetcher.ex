defmodule Regc.Oci.Manifest.Fetcher do
  @moduledoc false

  alias Regc.Oci.{Descriptor, Error, Options, Reference}
  alias Regc.Oci.Content.Fetcher, as: ContentFetcher
  alias Regc.Oci.Registry.RequestBuilder
  alias Regc.Oci.Transport.Response

  @spec fetch(Reference.t(), Options.t(), Descriptor.t() | nil) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def fetch(%Reference{} = reference, %Options{} = options, expected) do
    request = RequestBuilder.manifest(reference, options.max_manifest_bytes)

    ContentFetcher.fetch(
      reference,
      expected,
      options.max_manifest_bytes,
      options,
      :manifest,
      request
    )
  end
end
