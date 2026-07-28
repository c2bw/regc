defmodule Regc.Manifest.Metadata do
  @moduledoc """
  Manifest metadata returned without requiring body-byte retrieval.

  A value obtained only from `HEAD` describes registry metadata; it does not
  prove body integrity.
  """

  @enforce_keys [:reference]
  defstruct [
    :reference,
    :digest,
    :size,
    :media_type,
    :status,
    verified_body?: false,
    headers: %{},
    metadata: %Regc.Registry.Metadata{}
  ]

  @type t :: %__MODULE__{
          reference: Regc.Oci.Reference.t(),
          digest: String.t() | nil,
          size: non_neg_integer() | nil,
          media_type: String.t() | nil,
          status: non_neg_integer() | nil,
          verified_body?: boolean(),
          headers: map(),
          metadata: Regc.Registry.Metadata.t()
        }
end
