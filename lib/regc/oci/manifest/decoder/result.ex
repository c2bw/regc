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
    :subject,
    :artifact_type,
    layers: [],
    blobs: [],
    manifests: [],
    headers: %{}
  ]

  @type t :: %__MODULE__{
          kind: :index | :image | :artifact,
          descriptor: Descriptor.t(),
          raw: binary(),
          document: map(),
          reference: Reference.t(),
          config: Descriptor.t() | nil,
          subject: Descriptor.t() | nil,
          artifact_type: String.t() | nil,
          layers: [Descriptor.t()],
          blobs: [Descriptor.t()],
          manifests: [Descriptor.t()],
          headers: map()
        }
end
