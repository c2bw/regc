defmodule Regc.Oci.Client do
  @moduledoc false

  alias Regc.Oci.{
    Error,
    Image,
    Manifest,
    Platform,
    Reference
  }

  alias Regc.Oci.Client.{Context, IndexResolver, Resolution}
  alias Regc.Oci.Image.{Inspector, Validation}

  @spec resolve(String.t(), keyword()) ::
          {:ok, Image.Resolved.t()} | {:error, Error.t()}
  def resolve(reference, opts \\ []), do: check(reference, opts)

  @spec check(String.t(), keyword()) ::
          {:ok, Image.Resolved.t()} | {:error, Error.t()}
  def check(reference, opts \\ []) do
    with {:ok, context} <- Context.new(reference, opts) do
      resolve_context(context)
    end
  end

  defp resolve_context(%Context{
         source_ref: source_ref,
         platform: platform,
         options: options
       }) do
    with {:ok, root_manifest} <- Manifest.fetch_with_options(source_ref, options),
         root_ref = Reference.pin(source_ref, root_manifest.descriptor.digest),
         resolution =
           Resolution.new(options, platform, root_manifest.descriptor.digest),
         {:ok, selection} <-
           IndexResolver.select(root_manifest, root_ref, resolution),
         resolved =
           Image.Resolved.new(
             source_ref,
             root_ref,
             root_manifest,
             selection,
             advertised_platforms(root_manifest)
           ),
         :ok <-
           Validation.validate_selection(
             platform,
             resolved.platform,
             resolved.manifest,
             resolved.selected_ref
           ) do
      {:ok, resolved}
    end
  end

  @spec inspect_image(String.t(), keyword()) ::
          {:ok, Image.Resolved.t()} | {:error, Error.t()}
  def inspect_image(reference, opts \\ []) do
    with {:ok, context} <- Context.new(reference, opts),
         {:ok, resolved} <- resolve_context(context) do
      Inspector.inspect(resolved, context.platform, context.options)
    end
  end

  @spec image_created(String.t(), keyword()) ::
          {:ok, String.t() | nil} | {:error, Error.t()}
  def image_created(reference, opts \\ []) do
    with {:ok, image} <- inspect_image(reference, opts) do
      {:ok, image.config.created}
    end
  end

  defp advertised_platforms(%Manifest{kind: :index, manifests: manifests}) do
    manifests
    |> Enum.filter(&Regc.Oci.MediaType.supported_manifest?(&1.media_type))
    |> Platform.advertised()
  end

  defp advertised_platforms(%Manifest{kind: :image}), do: []
end
