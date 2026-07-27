defmodule Regc.Oci.Manifest.Decoder.Result do
  @moduledoc false

  alias Regc.Oci.{Descriptor, Reference}

  @enforce_keys [:kind, :descriptor, :raw, :document, :reference]
  defstruct [
    :kind,
    :descriptor,
    :raw,
    :document,
    :reference,
    :config,
    layers: [],
    manifests: [],
    headers: %{}
  ]

  @type t :: %__MODULE__{
          kind: :index | :image,
          descriptor: Descriptor.t(),
          raw: binary(),
          document: map(),
          reference: Reference.t(),
          config: Descriptor.t() | nil,
          layers: [Descriptor.t()],
          manifests: [Descriptor.t()],
          headers: map()
        }
end
