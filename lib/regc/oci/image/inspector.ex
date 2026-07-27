defmodule Regc.Oci.Image.Inspector do
  @moduledoc false

  alias Regc.Oci.{Blob, Error, Image, Manifest, Options, Platform}
  alias Regc.Oci.Image.Validation

  @spec inspect(Image.Resolved.t(), Platform.t() | nil, Options.t()) ::
          {:ok, Image.Resolved.t()} | {:error, Error.t()}
  def inspect(%Image.Resolved{} = resolved, requested_platform, %Options{} = options) do
    with :ok <- require_selected_image(resolved),
         {:ok, config_bytes} <-
           Blob.fetch_config_with_options(
             resolved.selected_ref,
             resolved.config_descriptor,
             options
           ),
         {:ok, config} <-
           Image.Config.decode(
             config_bytes,
             resolved.selected_ref,
             resolved.config_descriptor.media_type
           ),
         :ok <- Validation.validate_inspection(config, requested_platform, resolved) do
      inspected_platform =
        config
        |> Platform.from_config()
        |> preserve_descriptor_features(resolved.platform)

      platforms =
        merge_platform(
          resolved.platforms,
          resolved.platform,
          inspected_platform
        )

      {:ok, Image.Resolved.put_inspection(resolved, config, inspected_platform, platforms)}
    end
  end

  defp require_selected_image(%Image.Resolved{manifest: %Manifest{kind: :image}}), do: :ok

  defp require_selected_image(%Image.Resolved{root_ref: reference}) do
    Error.result(
      :manifest_resolve,
      :platform_required,
      "a platform is required to inspect an image index",
      reference: reference
    )
  end

  defp merge_platform(platforms, nil, inspected) do
    if inspected in platforms, do: platforms, else: platforms ++ [inspected]
  end

  defp merge_platform(platforms, selected, inspected) do
    case Enum.find_index(platforms, &(&1 == selected)) do
      nil ->
        if inspected in platforms, do: platforms, else: platforms ++ [inspected]

      index ->
        platforms
        |> List.replace_at(index, inspected)
        |> Enum.uniq()
    end
  end

  defp preserve_descriptor_features(
         %Platform{} = actual,
         %Platform{features: features}
       ),
       do: %{actual | features: features}

  defp preserve_descriptor_features(%Platform{} = actual, nil), do: actual
end
