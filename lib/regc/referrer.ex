defmodule Regc.Referrer do
  @moduledoc """
  OCI subject referrer discovery.
  """

  alias Regc.Client

  @spec list(Client.t(), String.t() | Regc.Oci.Reference.t(), keyword()) ::
          {:ok, [Regc.Oci.Descriptor.t()] | Regc.Page.t()} | {:error, Regc.Error.t()}
  def list(%Client{} = client, reference, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(reference)) do
      backend.referrer_list(client, reference, opts)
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
