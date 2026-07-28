defmodule Regc.Oci.Manifest.DescriptorDecoder do
  @moduledoc false

  alias Regc.Oci.{Descriptor, Error, MediaType, Options, Reference}

  @spec decode(
          :image | :index | :artifact,
          map(),
          String.t(),
          Reference.t(),
          Options.t(),
          non_neg_integer()
        ) :: {:ok, map()} | {:error, Error.t()}
  def decode(:image, document, media_type, reference, options, max_manifest_bytes) do
    with {:ok, config} <-
           one(document["config"], reference, :config, options.max_config_bytes),
         {:ok, layers} <- list(document["layers"], reference, :layers, :infinity),
         {:ok, relationships} <-
           relationships(document, media_type, reference, max_manifest_bytes) do
      {:ok, Map.merge(%{config: config, layers: layers}, relationships)}
    end
  end

  def decode(:index, document, media_type, reference, _options, max_manifest_bytes) do
    with :ok <- validate_index_platforms(document, media_type, reference),
         {:ok, manifests} <-
           list(document["manifests"], reference, :manifests, max_manifest_bytes),
         {:ok, relationships} <-
           relationships(document, media_type, reference, max_manifest_bytes) do
      {:ok, Map.put(relationships, :manifests, manifests)}
    end
  end

  def decode(:artifact, document, _media_type, reference, _options, max_manifest_bytes) do
    with :ok <- validate_artifact_type(document["artifactType"], reference),
         {:ok, blobs} <- list(document["blobs"], reference, :blobs, :infinity),
         {:ok, subject} <-
           optional(document["subject"], reference, :subject, max_manifest_bytes) do
      {:ok,
       %{
         artifact_type: document["artifactType"],
         blobs: blobs,
         subject: subject
       }}
    end
  end

  @spec one(
          term(),
          Reference.t(),
          atom() | {atom(), non_neg_integer()},
          non_neg_integer() | :infinity
        ) ::
          {:ok, Descriptor.t()} | {:error, Error.t()}
  def one(document, %Reference{} = reference, field, max_data_bytes) do
    case Descriptor.from_map(document, max_data_bytes: max_data_bytes) do
      {:ok, descriptor} ->
        {:ok, descriptor}

      {:error, :data_too_large} ->
        inline_data_too_large(field, reference, max_data_bytes)

      {:error, reason} ->
        error(
          :manifest_validate,
          :invalid_manifest,
          "manifest #{format_field(field)} descriptor is invalid",
          reference,
          details: %{field: field, reason: reason}
        )
    end
  end

  defp validate_index_platforms(
         %{"manifests" => manifests},
         media_type,
         reference
       )
       when is_list(manifests) do
    if MediaType.docker_index?(media_type) do
      case Enum.find_index(manifests, fn
             descriptor when is_map(descriptor) -> is_nil(descriptor["platform"])
             _descriptor -> false
           end) do
        nil ->
          :ok

        index ->
          error(
            :manifest_validate,
            :invalid_manifest,
            "manifest manifests[#{index}] descriptor is invalid",
            reference,
            details: %{field: {:manifests, index}, reason: :invalid_platform}
          )
      end
    else
      :ok
    end
  end

  defp validate_index_platforms(_document, _media_type, _reference), do: :ok

  defp validate_artifact_type(artifact_type, reference)
       when is_binary(artifact_type) do
    if Descriptor.media_type_valid?(artifact_type) do
      :ok
    else
      artifact_type_error(reference, :invalid_artifact_type)
    end
  end

  defp validate_artifact_type(_artifact_type, reference),
    do: artifact_type_error(reference, :artifact_type_required)

  defp artifact_type_error(reference, reason) do
    error(
      :manifest_validate,
      :invalid_manifest,
      "artifact manifest artifactType is invalid",
      reference,
      details: %{field: :artifact_type, reason: reason}
    )
  end

  defp optional(nil, _reference, _field, _max_data_bytes), do: {:ok, nil}

  defp optional(document, reference, field, max_data_bytes),
    do: one(document, reference, field, max_data_bytes)

  defp relationships(document, media_type, reference, max_manifest_bytes) do
    if MediaType.oci_manifest_document?(media_type) do
      with {:ok, subject} <-
             optional(document["subject"], reference, :subject, max_manifest_bytes) do
        {:ok,
         %{
           artifact_type: document["artifactType"],
           subject: subject
         }}
      end
    else
      {:ok, %{artifact_type: nil, subject: nil}}
    end
  end

  defp inline_data_too_large(:config, reference, max_bytes) do
    error(
      :config_verify,
      :config_too_large,
      "config exceeds the configured byte limit",
      reference,
      details: %{limit: max_bytes}
    )
  end

  defp inline_data_too_large(field, reference, max_bytes) do
    error(
      :manifest_verify,
      :manifest_too_large,
      "inline manifest data exceeds the configured byte limit",
      reference,
      details: %{field: field, limit: max_bytes}
    )
  end

  defp list(documents, reference, field, max_data_bytes) when is_list(documents) do
    documents
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {document, index}, {:ok, descriptors} ->
      case one(document, reference, {field, index}, max_data_bytes) do
        {:ok, descriptor} -> {:cont, {:ok, [descriptor | descriptors]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, descriptors} -> {:ok, Enum.reverse(descriptors)}
      error -> error
    end
  end

  defp list(_documents, reference, field, _max_data_bytes) do
    error(
      :manifest_validate,
      :invalid_manifest,
      "manifest #{field} must be an array",
      reference,
      details: %{field: field}
    )
  end

  defp format_field({field, index}), do: "#{field}[#{index}]"
  defp format_field(field), do: to_string(field)

  defp error(stage, code, message, reference, opts) do
    Error.result(stage, code, message, Keyword.put(opts, :reference, reference))
  end
end
