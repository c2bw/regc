defmodule Regc.Oci.Manifest.Decoder do
  @moduledoc false

  alias Regc.Oci.{Descriptor, Digest, Error, Options, Reference}
  alias Regc.Oci.Manifest.{DescriptorDecoder, MediaClassifier, Validator}
  alias Regc.Oci.Manifest.Decoder.Result
  alias Regc.Oci.Transport.Response

  @spec decode(
          Response.t(),
          Reference.t(),
          Descriptor.t() | nil,
          Options.t(),
          non_neg_integer()
        ) :: {:ok, Result.t()} | {:error, Error.t()}
  def decode(response, reference, expected, options, max_manifest_bytes) do
    with {:ok, document} <- decode_json(response.body, reference),
         {:ok, media_type, kind} <-
           MediaClassifier.classify(response, document, expected, reference),
         :ok <- Validator.validate(document, media_type, reference, max_manifest_bytes),
         {:ok, fields} <-
           DescriptorDecoder.decode(
             kind,
             document,
             media_type,
             reference,
             options,
             max_manifest_bytes
           ) do
      descriptor = %Descriptor{
        media_type: media_type,
        digest: descriptor_digest(response, reference, expected),
        size: byte_size(response.body)
      }

      {:ok,
       struct!(
         Result,
         Map.merge(fields, %{
           kind: kind,
           descriptor: descriptor,
           raw: response.body,
           document: document,
           reference: reference,
           headers: response.headers
         })
       )}
    end
  end

  defp descriptor_digest(response, reference, expected) do
    [
      reference.digest,
      expected && expected.digest,
      Map.get(response.headers, "docker-content-digest")
    ]
    |> Enum.find_value(fn
      digest when is_binary(digest) ->
        case Digest.compute_for(response.body, digest) do
          {:ok, actual} -> actual
          {:error, _reason} -> nil
        end

      _missing ->
        nil
    end)
    |> case do
      nil -> Digest.compute(response.body)
      digest -> digest
    end
  end

  defp decode_json(body, reference) do
    case JSON.decode(body) do
      {:ok, document} when is_map(document) ->
        {:ok, document}

      {:ok, _other} ->
        error("manifest JSON must be an object", reference)

      {:error, cause} ->
        error("manifest contains invalid JSON", reference, cause: cause)
    end
  end

  defp error(message, reference, opts \\ []) do
    Error.result(
      :manifest_decode,
      :invalid_manifest,
      message,
      Keyword.put(opts, :reference, reference)
    )
  end
end
