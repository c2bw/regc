defmodule Regc.Mutate.Result do
  @moduledoc """
  Final immutable output from `Regc.Mutate.finalize/2`.

  Mutation never writes to a registry or OCI layout. Applications may upload
  `config_raw` using `Regc.Blob.put/4`, copy any `added_layers`, and then
  publish `manifest_raw` with `Regc.Manifest.put/4`.
  """

  alias Regc.Oci.Descriptor

  @enforce_keys [
    :kind,
    :manifest,
    :manifest_raw,
    :manifest_descriptor,
    :changed?
  ]
  defstruct [
    :kind,
    :manifest,
    :config,
    :manifest_raw,
    :config_raw,
    :manifest_descriptor,
    :config_descriptor,
    :changed?,
    changes: [],
    added_layers: [],
    removed_layers: []
  ]

  @type t :: %__MODULE__{
          kind: :image | :index | :artifact,
          manifest: map(),
          config: map() | nil,
          manifest_raw: binary(),
          config_raw: binary() | nil,
          manifest_descriptor: Descriptor.t(),
          config_descriptor: Descriptor.t() | nil,
          changed?: boolean(),
          changes: [Regc.Mutate.Image.change()],
          added_layers: [Descriptor.t()],
          removed_layers: [Descriptor.t()]
        }
end
