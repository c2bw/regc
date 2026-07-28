defmodule Regc.Blob.Upload do
  @moduledoc """
  Immutable state for a Distribution API blob upload.

  Upload locations are validated when received from a registry. Each operation
  returns an updated value because a registry may rotate the location or
  report a new byte offset.
  """

  alias Regc.Client

  @enforce_keys [:repository, :endpoint, :location]
  defstruct [
    :repository,
    :endpoint,
    :location,
    :resolved_addresses,
    :uuid,
    :min_chunk_size,
    offset: 0,
    status: :active,
    metadata: %Regc.Registry.Metadata{}
  ]

  @type t :: %__MODULE__{
          repository: Regc.Oci.Reference.t(),
          endpoint: Regc.Oci.Reference.t(),
          location: String.t(),
          resolved_addresses: [Regc.Oci.Transport.Address.address()] | nil,
          uuid: String.t() | nil,
          min_chunk_size: non_neg_integer() | nil,
          offset: non_neg_integer(),
          status: :active | :complete | :cancelled,
          metadata: Regc.Registry.Metadata.t()
        }

  @spec start(Client.t(), String.t() | Regc.Oci.Reference.t(), keyword()) ::
          {:ok, t()} | {:error, Regc.Error.t()}
  def start(%Client{} = client, repository, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(repository)) do
      backend.blob_upload_start(client, repository, opts)
    end
  end

  @spec status(Client.t(), t(), keyword()) ::
          {:ok, t()} | {:error, Regc.Error.t()}
  def status(%Client{} = client, %__MODULE__{} = upload, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(upload.repository)) do
      backend.blob_upload_status(client, upload, opts)
    end
  end

  @spec chunk(Client.t(), t(), iodata(), keyword()) ::
          {:ok, t()} | {:error, Regc.Error.t()}
  def chunk(%Client{} = client, %__MODULE__{} = upload, chunk, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(upload.repository)) do
      backend.blob_upload_chunk(client, upload, chunk, opts)
    end
  end

  @spec finalize(Client.t(), t(), String.t(), keyword()) ::
          {:ok, Regc.Oci.Descriptor.t()} | {:error, Regc.Error.t()}
  def finalize(%Client{} = client, %__MODULE__{} = upload, digest, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(upload.repository)) do
      backend.blob_upload_finalize(client, upload, digest, opts)
    end
  end

  @spec cancel(Client.t(), t(), keyword()) :: :ok | {:error, Regc.Error.t()}
  def cancel(%Client{} = client, %__MODULE__{} = upload, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(upload.repository)) do
      backend.blob_upload_cancel(client, upload, opts)
    end
  end

  defp scheme(%Regc.Oci.Reference{scheme: scheme}), do: scheme

  defp scheme(reference) when is_binary(reference) do
    case URI.parse(reference) do
      %URI{scheme: scheme} when is_binary(scheme) and scheme != "" -> scheme
      _uri -> "reg"
    end
  end
end
