defmodule Regc.Artifact do
  @moduledoc """
  OCI artifact push, streamed pull, and copy operations.

  Artifact payloads use the OCI artifact manifest and are exposed as verified
  `Regc.Blob.Reader` resources when pulled. Call `close/1` when a pulled
  artifact is not fully consumed.
  """

  alias Regc.{Blob, Client, Error, Image, Manifest}
  alias Regc.Artifact.Content
  alias Regc.Oci.{Descriptor, Reference}

  @artifact_media_type "application/vnd.oci.artifact.manifest.v1+json"
  @push_options [
    :artifact_type,
    :subject,
    :annotations,
    :blob_options,
    :manifest_options
  ]
  @pull_options [:fetch_blobs]

  @enforce_keys [:manifest, :blobs]
  defstruct [:manifest, blobs: []]

  @type t :: %__MODULE__{
          manifest: Regc.Oci.Manifest.t(),
          blobs: [Content.t()]
        }

  defmodule Content do
    @moduledoc """
    One verified, streamed artifact payload.
    """

    @enforce_keys [:descriptor, :reader]
    defstruct [:descriptor, :reader]

    @type t :: %__MODULE__{
            descriptor: Regc.Oci.Descriptor.t(),
            reader: Regc.Blob.Reader.t()
          }
  end

  @doc """
  Uploads payloads and publishes an OCI artifact manifest.

  `blobs` accepts `{media_type, source}`, `{media_type, source, annotations}`,
  or maps containing `:media_type` and `:source`. A map may also include an
  expected `:descriptor` and descriptor `:annotations`.

  Required options:

    * `:artifact_type` - media type describing the artifact

  Optional values include `:subject` (a descriptor, manifest, or reference),
  manifest `:annotations`, and keyword `:blob_options`/`:manifest_options`.
  """
  @spec push(
          Client.t(),
          String.t() | Reference.t(),
          [term()],
          keyword()
        ) ::
          {:ok, Regc.Manifest.Metadata.t()} | {:error, Error.t()}
  def push(client, reference, blobs, opts \\ [])

  def push(%Client{} = client, reference, blobs, opts)
      when is_list(blobs) and is_list(opts) do
    if Keyword.keyword?(opts) do
      {artifact_opts, operation_opts} = Keyword.split(opts, @push_options)
      artifact_type = Keyword.get(artifact_opts, :artifact_type)
      annotations = Keyword.get(artifact_opts, :annotations, %{})
      blob_options = Keyword.get(artifact_opts, :blob_options, [])
      manifest_options = Keyword.get(artifact_opts, :manifest_options, [])

      with :ok <-
             validate_push_options(
               artifact_type,
               annotations,
               blob_options,
               manifest_options
             ),
           {:ok, blob_specs} <- normalize_blob_specs(blobs),
           {:ok, subject} <-
             normalize_subject(
               client,
               Keyword.get(artifact_opts, :subject),
               operation_opts
             ),
           {:ok, descriptors} <-
             upload_blobs(
               client,
               reference,
               blob_specs,
               operation_opts,
               blob_options
             ),
           document =
             artifact_document(
               artifact_type,
               subject,
               annotations,
               descriptors
             ),
           {:ok, metadata} <-
             Manifest.put(
               client,
               reference,
               document,
               Keyword.merge(operation_opts, manifest_options)
             ) do
        {:ok, metadata}
      end
    else
      invalid_option(:artifact_push, "artifact push options must be a keyword list")
    end
  end

  def push(%Client{}, _reference, _blobs, _opts),
    do:
      invalid_option(
        :artifact_push,
        "artifact blobs must be a list and options must be a keyword list"
      )

  @doc """
  Pulls an OCI artifact manifest and opens a verified reader for each payload.

  Set `fetch_blobs: false` to retrieve only the decoded artifact manifest.
  """
  @spec pull(Client.t(), String.t() | Reference.t(), keyword()) ::
          {:ok, t()} | {:error, Error.t()}
  def pull(client, reference, opts \\ [])

  def pull(%Client{} = client, reference, opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      {pull_opts, operation_opts} = Keyword.split(opts, @pull_options)
      fetch_blobs? = Keyword.get(pull_opts, :fetch_blobs, true)

      with :ok <- validate_fetch_blobs(fetch_blobs?),
           {:ok, manifest} <- Manifest.get(client, reference, operation_opts),
           :ok <- validate_artifact_manifest(manifest),
           {:ok, contents} <-
             open_artifact_blobs(
               client,
               manifest,
               fetch_blobs?,
               operation_opts
             ) do
        {:ok, %__MODULE__{manifest: manifest, blobs: contents}}
      end
    else
      invalid_option(:artifact_pull, "artifact pull options must be a keyword list")
    end
  end

  def pull(%Client{}, _reference, _opts),
    do: invalid_option(:artifact_pull, "artifact pull options must be a keyword list")

  @doc """
  Copies an OCI artifact manifest and its payload blobs between backends.
  """
  @spec copy(
          Client.t(),
          String.t() | Reference.t(),
          String.t() | Reference.t(),
          keyword()
        ) :: :ok | {:error, Error.t()}
  def copy(%Client{} = client, source, target, opts \\ []),
    do: Image.copy(client, source, target, opts)

  @doc """
  Closes every payload reader in a pulled artifact.
  """
  @spec close(t()) :: :ok
  def close(%__MODULE__{blobs: contents}) do
    Enum.each(contents, fn %Content{reader: reader} -> Blob.Reader.close(reader) end)
    :ok
  end

  defp validate_push_options(
         artifact_type,
         annotations,
         blob_options,
         manifest_options
       ) do
    cond do
      not Descriptor.media_type_valid?(artifact_type) ->
        invalid_option(:artifact_push, "artifact_type must be a valid media type")

      not Descriptor.annotations_valid?(annotations) ->
        invalid_option(
          :artifact_push,
          "artifact annotations must contain string keys and values"
        )

      not is_list(blob_options) or not Keyword.keyword?(blob_options) ->
        invalid_option(:artifact_push, "blob_options must be a keyword list")

      not is_list(manifest_options) or not Keyword.keyword?(manifest_options) ->
        invalid_option(:artifact_push, "manifest_options must be a keyword list")

      true ->
        :ok
    end
  end

  defp normalize_blob_specs(blobs) do
    blobs
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {blob, index}, {:ok, specs} ->
      case normalize_blob_spec(blob) do
        {:ok, spec} ->
          {:cont, {:ok, specs ++ [spec]}}

        {:error, reason} ->
          {:halt,
           Error.result(
             :artifact_push,
             :invalid_blob,
             "artifact blob specification is invalid",
             cause: reason,
             details: %{index: index}
           )}
      end
    end)
  end

  defp normalize_blob_spec({media_type, source}),
    do: normalize_blob_spec(%{media_type: media_type, source: source})

  defp normalize_blob_spec({media_type, source, annotations}),
    do:
      normalize_blob_spec(%{
        media_type: media_type,
        source: source,
        annotations: annotations
      })

  defp normalize_blob_spec(%{media_type: media_type, source: source} = spec) do
    annotations = Map.get(spec, :annotations, %{})
    descriptor = Map.get(spec, :descriptor)

    cond do
      not Descriptor.media_type_valid?(media_type) ->
        {:error, :invalid_media_type}

      not Descriptor.annotations_valid?(annotations) ->
        {:error, :invalid_annotations}

      not is_nil(descriptor) and not is_struct(descriptor, Descriptor) and
          not is_map(descriptor) ->
        {:error, :invalid_descriptor}

      true ->
        {:ok,
         %{
           annotations: annotations,
           descriptor: descriptor,
           media_type: media_type,
           source: source
         }}
    end
  end

  defp normalize_blob_spec(_blob), do: {:error, :invalid_blob}

  defp upload_blobs(client, reference, specs, operation_opts, blob_options) do
    Enum.reduce_while(specs, {:ok, []}, fn spec, {:ok, descriptors} ->
      options =
        operation_opts
        |> Keyword.merge(blob_options)
        |> Keyword.put(:media_type, spec.media_type)
        |> put_optional_option(:descriptor, spec.descriptor)

      case Blob.put(client, reference, spec.source, options) do
        {:ok, descriptor} ->
          descriptor = %{descriptor | annotations: spec.annotations}
          {:cont, {:ok, descriptors ++ [descriptor]}}

        {:error, %Error{}} = failure ->
          {:halt, failure}
      end
    end)
  end

  defp normalize_subject(_client, nil, _operation_opts), do: {:ok, nil}

  defp normalize_subject(_client, %Descriptor{} = descriptor, _operation_opts),
    do: {:ok, descriptor}

  defp normalize_subject(_client, %Regc.Oci.Manifest{descriptor: descriptor}, _operation_opts),
    do: {:ok, descriptor}

  defp normalize_subject(_client, subject, _operation_opts) when is_map(subject) do
    case Descriptor.from_map(subject, max_data_bytes: :infinity) do
      {:ok, descriptor} -> {:ok, descriptor}
      {:error, reason} -> invalid_subject(reason)
    end
  end

  defp normalize_subject(client, subject, operation_opts)
       when is_binary(subject) or is_struct(subject, Reference) do
    case Manifest.head(client, subject, [require_digest: true] ++ operation_opts) do
      {:ok, metadata} ->
        {:ok,
         %Descriptor{
           media_type: metadata.media_type,
           digest: metadata.digest,
           size: metadata.size
         }}

      {:error, %Error{}} = failure ->
        failure
    end
  end

  defp normalize_subject(_client, _subject, _operation_opts),
    do: invalid_subject(:invalid_subject)

  defp invalid_subject(reason) do
    Error.result(
      :artifact_push,
      :invalid_subject,
      "artifact subject is invalid",
      cause: reason
    )
  end

  defp artifact_document(artifact_type, subject, annotations, descriptors) do
    %{
      "schemaVersion" => 2,
      "mediaType" => @artifact_media_type,
      "artifactType" => artifact_type,
      "blobs" => Enum.map(descriptors, &descriptor_document/1)
    }
    |> put_optional_document("subject", subject && descriptor_document(subject))
    |> put_optional_document(
      "annotations",
      if(annotations == %{}, do: nil, else: annotations)
    )
  end

  defp descriptor_document(descriptor) do
    %{
      "mediaType" => descriptor.media_type,
      "digest" => descriptor.digest,
      "size" => descriptor.size
    }
    |> put_optional_document("urls", descriptor.urls)
    |> put_optional_document("data", descriptor.data)
    |> put_optional_document(
      "platform",
      descriptor.platform && Regc.Oci.Platform.Normalizer.document(descriptor.platform)
    )
    |> put_optional_document("artifactType", descriptor.artifact_type)
    |> put_optional_document(
      "annotations",
      if(descriptor.annotations == %{}, do: nil, else: descriptor.annotations)
    )
  end

  defp validate_fetch_blobs(value) when is_boolean(value), do: :ok

  defp validate_fetch_blobs(_value),
    do: invalid_option(:artifact_pull, "fetch_blobs must be a boolean")

  defp validate_artifact_manifest(%Regc.Oci.Manifest{kind: :artifact}), do: :ok

  defp validate_artifact_manifest(manifest) do
    Error.result(
      :artifact_pull,
      :not_an_artifact,
      "manifest is not an OCI artifact manifest",
      digest: manifest.descriptor.digest
    )
  end

  defp open_artifact_blobs(_client, _manifest, false, _operation_opts), do: {:ok, []}

  defp open_artifact_blobs(client, manifest, true, operation_opts) do
    Enum.reduce_while(manifest.blobs, {:ok, []}, fn descriptor, {:ok, contents} ->
      case Blob.get(client, manifest.reference, descriptor, operation_opts) do
        {:ok, reader} ->
          content = %Content{descriptor: descriptor, reader: reader}
          {:cont, {:ok, contents ++ [content]}}

        {:error, %Error{}} = failure ->
          close_contents(contents)
          {:halt, failure}
      end
    end)
  end

  defp close_contents(contents) do
    Enum.each(contents, fn %Content{reader: reader} -> Blob.Reader.close(reader) end)
  end

  defp put_optional_option(options, _key, nil), do: options
  defp put_optional_option(options, key, value), do: Keyword.put(options, key, value)

  defp put_optional_document(document, _key, nil), do: document
  defp put_optional_document(document, key, value), do: Map.put(document, key, value)

  defp invalid_option(operation, message),
    do: Error.result(operation, :invalid_option, message)
end
