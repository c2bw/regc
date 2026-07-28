defmodule Regc.Mutate.Image do
  @moduledoc """
  Immutable in-memory state for a manifest mutation.

  Create values with `Regc.Mutate.new/3`, transform them through the
  `Regc.Mutate.Manifest`, `Regc.Mutate.Config`, and `Regc.Mutate.Layer`
  modules, and call `Regc.Mutate.finalize/2` to obtain publishable bytes and
  descriptors.
  """

  alias Regc.Oci.Descriptor

  @enforce_keys [
    :kind,
    :manifest,
    :manifest_raw,
    :manifest_descriptor,
    :original_manifest,
    :original_manifest_raw
  ]
  defstruct [
    :kind,
    :manifest,
    :config,
    :manifest_raw,
    :config_raw,
    :manifest_descriptor,
    :config_descriptor,
    :original_manifest,
    :original_config,
    :original_manifest_raw,
    :original_config_raw,
    manifest_changed?: false,
    config_changed?: false,
    changes: []
  ]

  @type change :: %{
          required(:operation) => atom(),
          optional(:details) => map()
        }

  @type t :: %__MODULE__{
          kind: :image | :index | :artifact,
          manifest: map(),
          config: map() | nil,
          manifest_raw: binary(),
          config_raw: binary() | nil,
          manifest_descriptor: Descriptor.t(),
          config_descriptor: Descriptor.t() | nil,
          original_manifest: map(),
          original_config: map() | nil,
          original_manifest_raw: binary(),
          original_config_raw: binary() | nil,
          manifest_changed?: boolean(),
          config_changed?: boolean(),
          changes: [change()]
        }
end
