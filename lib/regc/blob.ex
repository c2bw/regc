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

  @doc """
  Uploads a blob with monolithic or resumable chunked transfer.

  Binary and `{:iodata, data}` sources are replayable. One-shot enumerables
  should be wrapped as `{:stream, enumerable}`; replayable producers use
  `{:factory, fun}`. Pass a known descriptor with `:descriptor`, or let Regc
  compute a SHA-256 descriptor during upload.
  """
  @spec put(
          Client.t(),
          String.t() | Regc.Oci.Reference.t(),
          binary()
          | {:iodata, iodata()}
          | {:stream, Enumerable.t()}
          | {:factory, (-> Enumerable.t())},
          keyword()
        ) :: {:ok, Regc.Oci.Descriptor.t()} | {:error, Regc.Error.t()}
  def put(%Client{} = client, repository, source, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(repository)) do
      backend.blob_put(client, repository, source, opts)
    end
  end

  @doc """
  Attempts a server-side cross-repository mount.
  """
  @spec mount(
          Client.t(),
          String.t() | Regc.Oci.Reference.t(),
          String.t() | Regc.Oci.Reference.t(),
          Regc.Oci.Descriptor.t() | map(),
          keyword()
        ) :: :ok | {:error, Regc.Error.t()}
  def mount(
        %Client{} = client,
        target_repository,
        source_repository,
        descriptor,
        opts \\ []
      ) do
    with {:ok, backend} <- Client.backend(client, scheme(target_repository)) do
      backend.blob_mount(
        client,
        target_repository,
        source_repository,
        descriptor,
        opts
      )
    end
  end

  @doc """
  Deletes a blob by digest.
  """
  @spec delete(
          Client.t(),
          String.t() | Regc.Oci.Reference.t(),
          Regc.Oci.Descriptor.t() | map(),
          keyword()
        ) :: :ok | {:error, Regc.Error.t()}
  def delete(%Client{} = client, repository, descriptor, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(repository)) do
      backend.blob_delete(client, repository, descriptor, opts)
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
