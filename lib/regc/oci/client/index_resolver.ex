defmodule Regc.Oci.Client.IndexResolver do
  @moduledoc false

  alias Regc.Oci.{Error, Manifest, MediaType, Platform, Reference}
  alias Regc.Oci.Client.IndexResolver.Search
  alias Regc.Oci.Client.Resolution
  alias Regc.Oci.Image.Selection

  @typep resolution_result ::
           {:ok, Selection.t() | nil, Resolution.t()}
           | {:error, Error.t(), Resolution.t()}

  @spec select(Manifest.t(), Reference.t(), Resolution.t()) ::
          {:ok, Selection.t() | nil} | {:error, Error.t()}
  def select(%Manifest{} = manifest, %Reference{} = reference, %Resolution{} = resolution) do
    case resolve(manifest, reference, resolution) do
      {:ok, selection, _resolution} ->
        {:ok, selection}

      {:error, %Error{} = error, _resolution} ->
        {:error, error}
    end
  end

  @spec resolve(Manifest.t(), Reference.t(), Resolution.t()) :: resolution_result()
  defp resolve(
         %Manifest{kind: :image} = manifest,
         reference,
         %Resolution{} = resolution
       ) do
    {:ok, Selection.new(manifest, reference, Resolution.selected_platform(resolution)),
     resolution}
  end

  defp resolve(
         %Manifest{kind: :index},
         _reference,
         %Resolution{platform: nil} = resolution
       ) do
    {:ok, nil, resolution}
  end

  defp resolve(
         %Manifest{kind: :index} = index,
         reference,
         %Resolution{} = resolution
       ) do
    if Resolution.depth_limit_reached?(resolution) do
      {:error,
       error(
         :index_depth_exceeded,
         "image index exceeds the configured depth of #{resolution.max_depth}",
         reference
       ), resolution}
    else
      case Platform.select(supported_descriptors(index.manifests), resolution.platform, reference) do
        {:ok, descriptor} ->
          fetch_and_resolve(descriptor, reference, resolution)

        {:error, %Error{code: :platform_not_found} = not_found} ->
          Search.run(
            index.manifests,
            reference,
            resolution,
            not_found,
            &fetch_and_resolve(&1, reference, &2)
          )

        {:error, %Error{} = error} ->
          {:error, error, resolution}
      end
    end
  end

  defp fetch_and_resolve(descriptor, reference, resolution) do
    with :ok <- reject_cycle(descriptor.digest, resolution, reference),
         {:ok, consumed_resolution} <- consume_manifest_budget(resolution, reference) do
      selected_platform = descriptor.platform
      child_ref = Reference.pin(reference, descriptor.digest)

      case Manifest.fetch_with_options(child_ref, resolution.opts, descriptor) do
        {:ok, child} ->
          child_resolution =
            Resolution.descend(
              consumed_resolution,
              descriptor.digest,
              selected_platform
            )

          resolve(child, child_ref, child_resolution)

        {:error, %Error{} = error} ->
          {:error, error, consumed_resolution}
      end
    else
      {:error, %Error{} = error, %Resolution{} = exhausted_resolution} ->
        {:error, error, exhausted_resolution}

      {:error, %Error{} = error} ->
        {:error, error, resolution}
    end
  end

  defp consume_manifest_budget(%Resolution{} = resolution, reference) do
    case Resolution.consume_manifest(resolution) do
      {:ok, next_resolution} ->
        {:ok, next_resolution}

      :exhausted ->
        {:error,
         error(
           :index_manifest_limit_exceeded,
           "image index resolution exceeds the configured manifest limit of #{Resolution.manifest_limit(resolution)}",
           reference
         ), resolution}
    end
  end

  defp reject_cycle(digest, resolution, reference) do
    if Resolution.seen?(resolution, digest),
      do: {:error, error(:index_cycle, "image index contains a digest cycle", reference)},
      else: :ok
  end

  defp supported_descriptors(descriptors) do
    Enum.filter(descriptors, &MediaType.image_graph_manifest?(&1.media_type))
  end

  defp error(code, message, reference) do
    Error.new(:manifest_resolve, code, message, reference: reference)
  end
end
