defmodule Regc.Oci.Image.Selection do
  @moduledoc false

  alias Regc.Oci.{Manifest, Platform, Reference}

  @enforce_keys [:manifest, :reference]
  defstruct [:manifest, :reference, :platform]

  @type t :: %__MODULE__{
          manifest: Manifest.t(),
          reference: Reference.t(),
          platform: Platform.t() | nil
        }

  @spec new(Manifest.t(), Reference.t(), Platform.t() | nil) :: t()
  def new(%Manifest{} = manifest, %Reference{} = reference, platform) do
    %__MODULE__{manifest: manifest, reference: reference, platform: platform}
  end

  @spec same?(t(), t()) :: boolean()
  def same?(
        %__MODULE__{
          reference: %Reference{digest: digest},
          platform: platform
        },
        %__MODULE__{
          reference: %Reference{digest: digest},
          platform: platform
        }
      ),
      do: true

  def same?(%__MODULE__{}, %__MODULE__{}), do: false
end
