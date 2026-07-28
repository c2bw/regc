defmodule Regc.Manifest do
  @moduledoc """
  Reusable manifest body and metadata operations.

  `get/3` retrieves and verifies manifest bytes. `head/3` retrieves metadata;
  set `require_digest: true` to permit a verified GET fallback when a registry
  omits the digest header. Platform resolution uses exact matching by default;
  pass `platform_match: :compatible_best` for regclient-compatible ranking.
  """

  alias Regc.Client

  @spec get(Client.t(), String.t() | Regc.Oci.Reference.t(), keyword()) ::
          {:ok, Regc.Oci.Manifest.t()} | {:error, Regc.Error.t()}
  def get(%Client{} = client, reference, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(reference)) do
      backend.manifest_get(client, reference, opts)
    end
  end

  @spec head(Client.t(), String.t() | Regc.Oci.Reference.t(), keyword()) ::
          {:ok, Regc.Manifest.Metadata.t()} | {:error, Regc.Error.t()}
  def head(%Client{} = client, reference, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(reference)) do
      backend.manifest_head(client, reference, opts)
    end
  end

  @doc """
  Pushes exact manifest bytes.

  A decoded `Regc.Oci.Manifest` preserves its original bytes and media type.
  Binary or map inputs require `:media_type` unless the map contains a
  `mediaType` field.
  """
  @spec put(
          Client.t(),
          String.t() | Regc.Oci.Reference.t(),
          Regc.Oci.Manifest.t() | binary() | map(),
          keyword()
        ) :: {:ok, Regc.Manifest.Metadata.t()} | {:error, Regc.Error.t()}
  def put(%Client{} = client, reference, manifest, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(reference)) do
      backend.manifest_put(client, reference, manifest, opts)
    end
  end

  @doc """
  Deletes a manifest by digest. Deleting by tag is intentionally handled by
  `Regc.Tag.delete/3`.
  """
  @spec delete(Client.t(), String.t() | Regc.Oci.Reference.t(), keyword()) ::
          :ok | {:error, Regc.Error.t()}
  def delete(%Client{} = client, reference, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(reference)) do
      backend.manifest_delete(client, reference, opts)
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
