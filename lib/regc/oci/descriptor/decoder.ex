defmodule Regc.Oci.Descriptor.Decoder do
  @moduledoc false

  alias Regc.Oci.{Content, Digest, Platform}
  alias Regc.Oci.Schema.Value

  @media_type ~r/\A[A-Za-z0-9][A-Za-z0-9!#$&^_.+-]{0,126}\/[A-Za-z0-9][A-Za-z0-9!#$&^_.+-]{0,126}\z/

  @type fields :: %{
          required(:media_type) => String.t(),
          required(:digest) => String.t(),
          required(:size) => non_neg_integer(),
          required(:urls) => [String.t()] | nil,
          required(:data) => String.t() | nil,
          required(:platform) => map() | nil,
          required(:artifact_type) => String.t() | nil,
          required(:annotations) => map()
        }

  @spec decode(map(), keyword()) :: {:ok, fields()} | {:error, atom()}
  def decode(document, opts) when is_map(document) and is_list(opts) do
    media_type = document["mediaType"]
    digest = document["digest"]
    size = document["size"]
    urls = document["urls"]
    data = document["data"]
    artifact_type = document["artifactType"]
    annotations = document["annotations"]
    parsed_platform = Platform.from_descriptor(document["platform"])

    with :ok <- validate_media_type(media_type),
         :ok <- validate_size(size),
         :ok <- validate_urls(urls),
         {:ok, platform} <- parsed_platform,
         :ok <- validate_artifact_type(artifact_type),
         :ok <- validate_annotations(annotations),
         :ok <- validate_digest(digest),
         :ok <-
           validate_data(
             data,
             digest,
             size,
             Keyword.get(opts, :max_data_bytes, :infinity)
           ) do
      {:ok,
       %{
         media_type: media_type,
         digest: digest,
         size: size,
         urls: urls,
         data: data,
         platform: platform,
         artifact_type: artifact_type,
         annotations: annotations || %{}
       }}
    end
  end

  @spec annotations_valid?(term()) :: boolean()
  def annotations_valid?(annotations), do: Value.valid?(annotations, :optional_string_map)

  @spec media_type_valid?(term()) :: boolean()
  def media_type_valid?(value) when is_binary(value), do: Regex.match?(@media_type, value)
  def media_type_valid?(_value), do: false

  defp validate_media_type(media_type) do
    if media_type_valid?(media_type), do: :ok, else: {:error, :invalid_media_type}
  end

  defp validate_size(size) when is_integer(size) and size >= 0, do: :ok
  defp validate_size(_size), do: {:error, :invalid_size}

  defp validate_urls(nil), do: :ok

  defp validate_urls(values) when is_list(values) do
    if Enum.all?(values, &valid_url?/1), do: :ok, else: {:error, :invalid_urls}
  end

  defp validate_urls(_values), do: {:error, :invalid_urls}

  defp valid_url?(value) when is_binary(value) do
    case URI.new(value) do
      {:ok, %URI{scheme: scheme}} when is_binary(scheme) and scheme != "" -> true
      _other -> false
    end
  end

  defp valid_url?(_value), do: false

  defp validate_artifact_type(nil), do: :ok

  defp validate_artifact_type(value) do
    if media_type_valid?(value), do: :ok, else: {:error, :invalid_artifact_type}
  end

  defp validate_annotations(value) do
    if annotations_valid?(value), do: :ok, else: {:error, :invalid_annotations}
  end

  defp validate_digest(digest) do
    case Digest.parse(digest) do
      {:ok, _algorithm, _encoded} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_data(nil, _digest, _size, _max_data_bytes), do: :ok

  defp validate_data(data, digest, size, max_data_bytes) when is_binary(data) do
    case Content.decode_inline(data, %{digest: digest, size: size}, max_data_bytes) do
      {:ok, _bytes} -> :ok
      {:error, :invalid_data} -> {:error, :invalid_data}
      {:error, :invalid_data_limit} -> {:error, :invalid_data_limit}
      {:error, {:data_too_large, _details}} -> {:error, :data_too_large}
      {:error, {:size_mismatch, _details}} -> {:error, :data_size_mismatch}
      {:error, {:digest_mismatch, _details}} -> {:error, :data_digest_mismatch}
    end
  end

  defp validate_data(_data, _digest, _size, _max_data_bytes), do: {:error, :invalid_data}
end
