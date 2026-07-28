defmodule Regc.Blob do
  @moduledoc """
  Generic registry blob operations.

  Blob bodies are returned as incrementally verified `Regc.Blob.Reader`
  resources and are never forced into one binary by this API.
  """

  alias Regc.Client

  @spec get(
          Client.t(),
          String.t() | Regc.Oci.Reference.t(),
          Regc.Oci.Descriptor.t() | map(),
          keyword()
        ) :: {:ok, Regc.Blob.Reader.t()} | {:error, Regc.Error.t()}
  def get(%Client{} = client, repository, descriptor, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(repository)) do
      backend.blob_get(client, repository, descriptor, opts)
    end
  end

  @spec head(
          Client.t(),
          String.t() | Regc.Oci.Reference.t(),
          Regc.Oci.Descriptor.t() | map(),
          keyword()
        ) :: {:ok, Regc.Blob.Metadata.t()} | {:error, Regc.Error.t()}
  def head(%Client{} = client, repository, descriptor, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(repository)) do
      backend.blob_head(client, repository, descriptor, opts)
    end
  end

  defp scheme(%Regc.Oci.Reference{scheme: scheme}), do: scheme

  defp scheme(repository) when is_binary(repository) do
    case URI.parse(repository) do
      %URI{scheme: scheme} when is_binary(scheme) and scheme != "" -> scheme
      _uri -> "reg"
    end
  end
end
