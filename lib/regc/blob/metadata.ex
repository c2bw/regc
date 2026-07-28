defmodule Regc.Blob.Metadata do
  @moduledoc """
  Registry metadata for a content blob.
  """

  @enforce_keys [:repository, :digest]
  defstruct [
    :repository,
    :digest,
    :size,
    :media_type,
    :status,
    headers: %{},
    metadata: %Regc.Registry.Metadata{}
  ]

  @type t :: %__MODULE__{
          repository: Regc.Oci.Reference.t(),
          digest: String.t(),
          size: non_neg_integer() | nil,
          media_type: String.t() | nil,
          status: non_neg_integer() | nil,
          headers: map(),
          metadata: Regc.Registry.Metadata.t()
        }
end
