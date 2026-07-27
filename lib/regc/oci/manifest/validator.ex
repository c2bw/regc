defmodule Regc.Oci.Manifest.Validator do
  @moduledoc false

  alias Regc.Oci.{Descriptor, Error, MediaType, Reference}
  alias Regc.Oci.Manifest.DescriptorDecoder

  @spec validate(map(), String.t(), Reference.t(), non_neg_integer()) ::
          :ok | {:error, Error.t()}
  def validate(document, media_type, %Reference{} = reference, max_manifest_bytes) do
    with :ok <- validate_schema(document, reference),
         :ok <- validate_oci_fields(document, media_type, reference, max_manifest_bytes),
         :ok <- validate_annotations(document["annotations"], reference) do
      :ok
    end
  end

  defp validate_schema(%{"schemaVersion" => 2}, _reference), do: :ok

  defp validate_schema(_document, reference) do
    error("manifest schemaVersion must be 2", reference)
  end

  defp validate_oci_fields(document, media_type, reference, max_manifest_bytes) do
    if MediaType.oci_manifest_document?(media_type) do
      with :ok <- validate_artifact_type(document["artifactType"], reference),
           :ok <- validate_subject(document["subject"], reference, max_manifest_bytes) do
        :ok
      end
    else
      :ok
    end
  end

  defp validate_artifact_type(nil, _reference), do: :ok

  defp validate_artifact_type(artifact_type, reference) do
    if Descriptor.media_type_valid?(artifact_type) do
      :ok
    else
      error(
        "manifest artifactType must be a valid media type",
        reference,
        details: %{field: :artifact_type, reason: :invalid_artifact_type}
      )
    end
  end

  defp validate_subject(nil, _reference, _max_data_bytes), do: :ok

  defp validate_subject(subject, reference, max_data_bytes) do
    case DescriptorDecoder.one(subject, reference, :subject, max_data_bytes) do
      {:ok, _descriptor} -> :ok
      {:error, _error} = error -> error
    end
  end

  defp validate_annotations(annotations, reference) do
    if Descriptor.annotations_valid?(annotations) do
      :ok
    else
      error(
        "manifest annotations must contain string keys and values",
        reference,
        details: %{field: :annotations}
      )
    end
  end

  defp error(message, reference, opts \\ []) do
    Error.result(
      :manifest_validate,
      :invalid_manifest,
      message,
      Keyword.put(opts, :reference, reference)
    )
  end
end
