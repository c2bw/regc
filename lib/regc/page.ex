defmodule Regc.Page do
  @moduledoc """
  One page from a paginated registry operation.
  """

  @enforce_keys [:items, :backend, :operation, :request_url, :context]
  defstruct [
    :items,
    :backend,
    :operation,
    :request_url,
    :next_url,
    :context,
    metadata: %Regc.Registry.Metadata{},
    visited: MapSet.new()
  ]

  @type t :: %__MODULE__{
          items: [term()],
          backend: module(),
          operation: atom(),
          request_url: String.t(),
          next_url: String.t() | nil,
          context: map(),
          metadata: Regc.Registry.Metadata.t(),
          visited: MapSet.t(String.t())
        }

  @doc """
  Fetches the next page, or returns `:done` when there is no next link.
  """
  @spec next(Regc.Client.t(), t()) :: {:ok, t()} | {:error, Regc.Error.t()} | :done
  def next(%Regc.Client{}, %__MODULE__{next_url: nil}), do: :done

  def next(%Regc.Client{} = client, %__MODULE__{backend: backend} = page) do
    backend.page_next(client, page)
  end
end
