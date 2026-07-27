defmodule Regc.Oci.Image.Resolved do
  @moduledoc """
  Verified manifest metadata pinned to immutable content digests.
  """

  alias Regc.Oci.{Descriptor, Manifest, Platform, Reference}
  alias Regc.Oci.Image.{Config, Selection}

  @enforce_keys [
    :source_ref,
    :root_ref,
    :selected_ref,
    :root_manifest,
    :manifest,
    :config_descriptor,
    :layer_descriptors
  ]
  defstruct [
    :source_ref,
    :root_ref,
    :selected_ref,
    :platform,
    :root_manifest,
    :manifest,
    :config_descriptor,
    :config,
    platforms: [],
    layer_descriptors: []
  ]

  @type t :: %__MODULE__{
          source_ref: Reference.t(),
          root_ref: Reference.t(),
          selected_ref: Reference.t() | nil,
          platform: Platform.t() | nil,
          platforms: [Platform.t()],
          root_manifest: Manifest.t(),
          manifest: Manifest.t() | nil,
          config_descriptor: Descriptor.t() | nil,
          config: Config.t() | nil,
          layer_descriptors: [Descriptor.t()]
        }

  @doc false
  @spec new(Reference.t(), Reference.t(), Manifest.t(), Selection.t() | nil, [Platform.t()]) ::
          t()
  def new(source_ref, root_ref, root_manifest, selection, platforms \\ [])

  def new(
        %Reference{} = source_ref,
        %Reference{} = root_ref,
        %Manifest{} = root_manifest,
        nil,
        platforms
      ) do
    %__MODULE__{
      source_ref: source_ref,
      root_ref: root_ref,
      selected_ref: nil,
      platform: nil,
      platforms: platforms,
      root_manifest: root_manifest,
      manifest: nil,
      config_descriptor: nil,
      layer_descriptors: []
    }
  end

  def new(
        %Reference{} = source_ref,
        %Reference{} = root_ref,
        %Manifest{} = root_manifest,
        %Selection{} = selection,
        platforms
      ) do
    %__MODULE__{
      source_ref: source_ref,
      root_ref: root_ref,
      selected_ref: selection.reference,
      platform: selection.platform,
      platforms: platforms,
      root_manifest: root_manifest,
      manifest: selection.manifest,
      config_descriptor: selection.manifest.config,
      layer_descriptors: selection.manifest.layers
    }
  end

  @doc false
  @spec put_inspection(t(), Config.t(), Platform.t(), [Platform.t()]) :: t()
  def put_inspection(
        %__MODULE__{} = resolved,
        %Config{} = config,
        %Platform{} = platform,
        platforms
      ) do
    %{resolved | config: config, platform: platform, platforms: platforms}
  end
end
