defmodule Regc.Oci.Blob.Fetcher do
  @moduledoc false

  alias Regc.Oci.{Descriptor, Error, Options, Reference}
  alias Regc.Oci.Content.Fetcher, as: ContentFetcher
  alias Regc.Oci.Registry.RequestBuilder

  @spec fetch(Reference.t(), Descriptor.t(), non_neg_integer(), Options.t()) ::
          {:ok, binary()} | {:error, Error.t()}
  def fetch(
        %Reference{} = reference,
        %Descriptor{} = descriptor,
        max_bytes,
        %Options{} = options
      ) do
    request = RequestBuilder.blob(reference, descriptor, max_bytes)

    case ContentFetcher.fetch(
           reference,
           descriptor,
           max_bytes,
           options,
           {:config, descriptor.digest},
           request
         ) do
      {:ok, response} -> {:ok, response.body}
      {:error, %Error{} = error} -> {:error, error}
    end
  end
end
