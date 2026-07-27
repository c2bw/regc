defmodule Regc.Oci.Image.Validation do
  @moduledoc false

  alias Regc.Oci.{Error, Image, Manifest, Platform, Reference}
  alias Regc.Oci.Image.{ConfigConsistency, MediaValidation}

  @spec validate_selection(
          Platform.t() | nil,
          Platform.t() | nil,
          Manifest.t() | nil,
          Reference.t() | nil
        ) :: :ok | {:error, Error.t()}
  def validate_selection(requested, selected_platform, selected_manifest, selected_ref) do
    with :ok <-
           validate_direct_platform_features(
             requested,
             selected_platform,
             selected_manifest,
             selected_ref
           ),
         :ok <- MediaValidation.validate(selected_manifest, selected_ref) do
      :ok
    end
  end

  @spec validate_inspection(map(), Platform.t() | nil, Image.Resolved.t()) ::
          :ok | {:error, Error.t()}
  defdelegate validate_inspection(config, requested_platform, resolved),
    to: ConfigConsistency,
    as: :validate

  defp validate_direct_platform_features(
         %Platform{} = requested,
         nil,
         %Manifest{kind: :image},
         %Reference{} = reference
       ) do
    Platform.validate_direct_features(requested, reference)
  end

  defp validate_direct_platform_features(
         _requested,
         _selected_platform,
         _selected_manifest,
         _selected_ref
       ),
       do: :ok
end
