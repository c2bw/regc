defmodule Regc.Oci.Manifest.MediaClassifier do
  @moduledoc false

  alias Regc.Oci.{Descriptor, Error, MediaType, Reference}
  alias Regc.Oci.Transport.Response

  @spec classify(Response.t(), map(), Descriptor.t() | nil, Reference.t()) ::
          {:ok, String.t(), :image | :index | :artifact} | {:error, Error.t()}
  def classify(%Response{} = response, document, expected, %Reference{} = reference) do
    content_type =
      response.headers
      |> Map.get("content-type")
      |> strip_content_type()

    json_type = document["mediaType"]
    expected_type = expected && expected.media_type
    types = Enum.reject([content_type, json_type, expected_type], &is_nil/1)

    cond do
      types == [] ->
        error(
          :unsupported_media_type,
          "manifest does not declare a media type",
          reference
        )

      Enum.any?(types, &(not MediaType.supported_manifest?(&1))) ->
        error(
          :unsupported_media_type,
          "manifest media type is not supported",
          reference,
          details: %{media_types: types}
        )

      length(Enum.uniq(types)) > 1 ->
        error(
          :invalid_manifest,
          "manifest media type declarations disagree",
          reference,
          details: %{media_types: types}
        )

      true ->
        {:ok, kind} = MediaType.manifest_kind(hd(types))
        {:ok, hd(types), kind}
    end
  end

  defp strip_content_type(nil), do: nil

  defp strip_content_type(content_type) do
    content_type
    |> String.split(";", parts: 2)
    |> hd()
    |> String.trim()
    |> String.downcase()
  end

  defp error(code, message, reference, opts \\ []) do
    Error.result(
      :manifest_decode,
      code,
      message,
      Keyword.put(opts, :reference, reference)
    )
  end
end
