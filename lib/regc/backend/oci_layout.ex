defmodule Regc.Backend.OCILayout do
  @moduledoc """
  Local OCI image-layout backend.

  Content is stored under `blobs/<algorithm>/<encoded>` and root references
  are tracked in `index.json` using the standard
  `org.opencontainers.image.ref.name` annotation.
  """

  @behaviour Regc.Backend

  alias Regc.{Client, Error, Page}
  alias Regc.Blob.Metadata, as: BlobMetadata
  alias Regc.Blob.Reader
  alias Regc.Manifest.Metadata, as: ManifestMetadata
  alias Regc.OCILayout.{Reference, Store}
  alias Regc.Oci.{Content, Descriptor, Digest, Manifest, MediaType, Platform}
  alias Regc.Oci.Manifest.{Decoder, Verifier}
  alias Regc.Oci.Reference, as: OciReference
  alias Regc.Oci.Transport.Response
  alias Regc.Registry.Metadata, as: RegistryMetadata
  alias Regc.Registry.Ping

  @ref_name "org.opencontainers.image.ref.name"
  @blob_media_type "application/octet-stream"
  @manifest_head_options [:require_digest, :fallback, :platform_match]
  @manifest_put_options [:media_type]
  @blob_get_options [:fallback, :max_inline_bytes]
  @blob_put_options [:descriptor, :media_type, :mode, :chunk_size, :progress, :mount]
  @listing_options [:all, :page_size, :last, :max_pages, :max_page_bytes]
  @referrer_options [:artifact_type, :fallback] ++ @listing_options

  @impl Regc.Backend
  def ping(%Client{} = client, host, opts) do
    with {:ok, _options} <- Client.options(client, opts),
         {:ok, reference} <- Reference.parse(host),
         :ok <- Store.open(Reference.path(reference)) do
      {:ok,
       %Ping{
         host: Reference.path(reference),
         status: 200,
         api_version: "1.0.0",
         auth: [],
         metadata: RegistryMetadata.from_headers(%{})
       }}
    end
  end

  @impl Regc.Backend
  def manifest_get(%Client{} = client, reference, opts) when is_list(opts) do
    {operation_opts, common_opts} = Keyword.split(opts, [:expected])
    expected = Keyword.get(operation_opts, :expected)

    with {:ok, options} <- Client.options(client, common_opts),
         {:ok, reference} <- normalize_reference(reference),
         root = Reference.path(reference),
         :ok <- Store.open(root),
         {:ok, descriptor} <- resolve_manifest_descriptor(root, reference, expected),
         {:ok, body, _path} <-
           Store.read_blob(root, descriptor.digest, options.max_manifest_bytes),
         {:ok, manifest} <-
           decode_manifest(body, descriptor, reference, expected, options) do
      {:ok, manifest}
    end
  end

  @impl Regc.Backend
  def manifest_head(%Client{} = client, reference, opts) when is_list(opts) do
    {head_opts, common_opts} = Keyword.split(opts, @manifest_head_options)

    with :ok <- validate_local_head_options(head_opts),
         {:ok, options} <- Client.options(client, common_opts),
         {:ok, reference} <- normalize_reference(reference),
         root = Reference.path(reference),
         :ok <- Store.open(root),
         {:ok, descriptor} <- resolve_manifest_descriptor(root, reference, nil),
         {:ok, platform} <- parse_local_platform(options.platform),
         {:ok, descriptor, resolved_reference} <-
           resolve_local_head(
             root,
             reference,
             descriptor,
             options,
             platform,
             Keyword.get(head_opts, :platform_match, :exact)
           ) do
      {:ok,
       %ManifestMetadata{
         reference: resolved_reference,
         digest: descriptor.digest,
         size: descriptor.size,
         media_type: descriptor.media_type,
         status: 200,
         verified_body?: false,
         headers: manifest_headers(descriptor),
         metadata: RegistryMetadata.from_headers(%{})
       }}
    end
  end

  @impl Regc.Backend
  def manifest_put(%Client{} = client, reference, manifest, opts) when is_list(opts) do
    {put_opts, common_opts} = Keyword.split(opts, @manifest_put_options)

    with {:ok, options} <- Client.options(client, common_opts),
         {:ok, reference} <- normalize_reference(reference),
         root = Reference.path(reference),
         :ok <- Store.ensure(root),
         {:ok, body, media_type, expected} <- manifest_payload(manifest, put_opts),
         :ok <- within_manifest_limit(body, options.max_manifest_bytes, reference),
         {:ok, descriptor} <-
           local_manifest_descriptor(body, media_type, expected, reference),
         {:ok, decoded_manifest} <-
           decode_manifest(body, descriptor, reference, expected, options),
         :ok <- write_verified_bytes(root, descriptor, body),
         :ok <- record_manifest_reference(root, reference, descriptor, decoded_manifest) do
      {:ok,
       %ManifestMetadata{
         reference: reference,
         digest: descriptor.digest,
         size: descriptor.size,
         media_type: descriptor.media_type,
         status: 201,
         verified_body?: true,
         headers: manifest_headers(descriptor),
         metadata: RegistryMetadata.from_headers(%{})
       }}
    end
  end

  @impl Regc.Backend
  def manifest_delete(%Client{} = client, reference, opts) when is_list(opts) do
    with {:ok, _options} <- Client.options(client, opts),
         {:ok, reference} <- normalize_reference(reference),
         digest when is_binary(digest) <- reference.digest,
         root = Reference.path(reference),
         :ok <- Store.open(root),
         {:ok, _removed} <-
           Store.update_index(root, fn index ->
             manifests =
               Enum.reject(index["manifests"], fn entry ->
                 entry["digest"] == digest
               end)

             {:ok, %{index | "manifests" => manifests}, :ok}
           end),
         :ok <- Store.delete_blob(root, digest) do
      :ok
    else
      nil ->
        Error.result(
          :manifest_delete,
          :digest_required,
          "manifest deletion requires a digest reference",
          reference: reference
        )

      {:error, %Error{}} = failure ->
        failure
    end
  end

  @impl Regc.Backend
  def blob_get(%Client{} = client, repository, descriptor, opts) when is_list(opts) do
    {blob_opts, common_opts} = Keyword.split(opts, @blob_get_options)
    max_inline_bytes = Keyword.get(blob_opts, :max_inline_bytes, :infinity)

    with {:ok, _options} <- Client.options(client, common_opts),
         {:ok, repository} <- normalize_reference(repository),
         {:ok, descriptor} <- normalize_descriptor(descriptor, max_inline_bytes) do
      if is_binary(descriptor.data) do
        inline_blob(repository, descriptor, max_inline_bytes)
      else
        file_blob(repository, descriptor)
      end
    end
  end

  @impl Regc.Backend
  def blob_head(%Client{} = client, repository, descriptor, opts) when is_list(opts) do
    {_blob_opts, common_opts} = Keyword.split(opts, @blob_get_options)

    with {:ok, _options} <- Client.options(client, common_opts),
         {:ok, repository} <- normalize_reference(repository),
         {:ok, descriptor} <- normalize_descriptor(descriptor, :infinity) do
      if is_binary(descriptor.data) do
        {:ok, blob_metadata(repository, descriptor, descriptor.size)}
      else
        root = Reference.path(repository)

        with :ok <- open_layout_for_blob_head(root, descriptor),
             {:ok, stat, _path} <- Store.stat_blob(root, descriptor.digest),
             :ok <- validate_blob_size(stat.size, descriptor, repository) do
          {:ok, blob_metadata(repository, descriptor, stat.size)}
        end
      end
    end
  end

  defp open_layout_for_blob_head(root, descriptor) do
    if File.exists?(root) do
      Store.open(root)
    else
      Error.result(
        :blob_head,
        :blob_not_found,
        "OCI layout blob was not found",
        reference: root,
        digest: descriptor.digest
      )
    end
  end

  @impl Regc.Backend
  def blob_put(%Client{} = client, repository, source, opts) when is_list(opts) do
    {put_opts, common_opts} = Keyword.split(opts, @blob_put_options)

    with {:ok, _options} <- Client.options(client, common_opts),
         {:ok, repository} <- normalize_reference(repository),
         root = Reference.path(repository),
         :ok <- Store.ensure(root),
         {:ok, config} <- blob_put_config(put_opts),
         {:ok, source} <- normalize_blob_source(source, config, repository),
         :ok <- notify_blob_progress(config.progress, :started, source.descriptor, 0),
         {:ok, descriptor} <- write_blob_source(root, repository, source, config),
         :ok <-
           notify_blob_progress(
             config.progress,
             :finished,
             descriptor,
             descriptor.size
           ) do
      {:ok, descriptor}
    end
  end

  @impl Regc.Backend
  def blob_mount(%Client{} = client, target, source, descriptor, opts) do
    with {:ok, _options} <- Client.options(client, opts),
         {:ok, target} <- normalize_reference(target),
         {:ok, source} <- normalize_reference(source),
         {:ok, descriptor} <- normalize_descriptor(descriptor, :infinity) do
      if Reference.path(target) == Reference.path(source) do
        case Store.stat_blob(Reference.path(target), descriptor.digest) do
          {:ok, stat, _path} ->
            with :ok <- validate_blob_size(stat.size, descriptor, target), do: :ok

          {:error, %Error{}} = failure ->
            failure
        end
      else
        Error.result(
          :blob_mount,
          :mount_unsupported,
          "OCI layout mounts are supported only within one layout",
          reference: target,
          digest: descriptor.digest
        )
      end
    end
  end

  @impl Regc.Backend
  def blob_delete(%Client{} = client, repository, descriptor, opts) do
    with {:ok, _options} <- Client.options(client, opts),
         {:ok, repository} <- normalize_reference(repository),
         {:ok, descriptor} <- normalize_descriptor(descriptor, :infinity),
         :ok <- Store.delete_blob(Reference.path(repository), descriptor.digest) do
      :ok
    end
  end

  @impl Regc.Backend
  def blob_upload_start(%Client{}, repository, _opts),
    do: unsupported(:blob_upload_start, repository)

  @impl Regc.Backend
  def blob_upload_status(%Client{}, upload, _opts),
    do: unsupported(:blob_upload_status, upload)

  @impl Regc.Backend
  def blob_upload_chunk(%Client{}, upload, _chunk, _opts),
    do: unsupported(:blob_upload_chunk, upload)

  @impl Regc.Backend
  def blob_upload_finalize(%Client{}, upload, _digest, _opts),
    do: unsupported(:blob_upload_finalize, upload)

  @impl Regc.Backend
  def blob_upload_cancel(%Client{}, upload, _opts),
    do: unsupported(:blob_upload_cancel, upload)

  @impl Regc.Backend
  def tag_list(%Client{} = client, repository, opts) when is_list(opts) do
    {listing_opts, common_opts} = Keyword.split(opts, @listing_options)

    with {:ok, _options} <- Client.options(client, common_opts),
         {:ok, repository} <- normalize_reference(repository),
         root = Reference.path(repository),
         :ok <- Store.open(root),
         {:ok, index} <- Store.read_index(root),
         {:ok, config} <- listing_config(listing_opts) do
      tags =
        index["manifests"]
        |> Enum.map(&entry_tag/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> Enum.sort()
        |> after_tag(config.last)

      finish_local_listing(tags, repository, :tag_list, config)
    end
  end

  @impl Regc.Backend
  def tag_delete(%Client{} = client, reference, opts) when is_list(opts) do
    {_delete_opts, common_opts} = Keyword.split(opts, [:fallback])

    with {:ok, _options} <- Client.options(client, common_opts),
         {:ok, reference} <- normalize_reference(reference),
         tag when is_binary(tag) <- reference.tag,
         root = Reference.path(reference),
         :ok <- Store.open(root),
         {:ok, _removed} <-
           Store.update_index(root, fn index ->
             manifests =
               Enum.reject(index["manifests"], fn entry ->
                 entry_tag(entry) == tag
               end)

             {:ok, %{index | "manifests" => manifests}, :ok}
           end) do
      :ok
    else
      nil ->
        Error.result(
          :tag_delete,
          :tag_required,
          "tag deletion requires a tagged reference",
          reference: reference
        )

      {:error, %Error{}} = failure ->
        failure
    end
  end

  @impl Regc.Backend
  def repository_list(%Client{}, opts),
    do: unsupported(:repository_list, Keyword.get(opts, :host))

  @impl Regc.Backend
  def referrer_list(%Client{} = client, reference, opts) when is_list(opts) do
    {referrer_opts, common_opts} = Keyword.split(opts, @referrer_options)
    artifact_type = Keyword.get(referrer_opts, :artifact_type)

    with {:ok, _options} <- Client.options(client, common_opts),
         :ok <- validate_artifact_filter(artifact_type),
         {:ok, reference} <- normalize_reference(reference),
         root = Reference.path(reference),
         :ok <- Store.open(root),
         {:ok, subject} <- resolve_manifest_descriptor(root, reference, nil),
         {:ok, index} <- Store.read_index(root),
         {:ok, descriptors} <-
           local_referrers(root, index["manifests"], subject.digest, artifact_type),
         {:ok, config} <- listing_config(referrer_opts) do
      finish_local_listing(
        descriptors,
        reference,
        :referrer_list,
        config
      )
    end
  end

  @impl Regc.Backend
  def page_next(
        %Client{},
        %Page{
          backend: __MODULE__,
          context: %{remaining: remaining, page_size: page_size}
        } = page
      )
      when is_list(remaining) and is_integer(page_size) and page_size > 0 do
    {items, rest} = Enum.split(remaining, page_size)

    {:ok,
     %{
       page
       | items: items,
         next_url: local_next_url(page.request_url, rest),
         context: Map.put(page.context, :remaining, rest)
     }}
  end

  def page_next(%Client{}, %Page{backend: __MODULE__, next_url: nil}), do: :done

  def page_next(%Client{}, %Page{} = page) do
    Error.result(
      :pagination,
      :invalid_next_link,
      "OCI layout pages do not have remote next links",
      reference: page.request_url
    )
  end

  defp parse_local_platform(nil), do: {:ok, nil}

  defp parse_local_platform(platform) do
    case Platform.parse(platform) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, %Regc.Oci.Error{} = error} -> {:error, Error.from_oci(error)}
    end
  end

  defp resolve_local_head(
         _root,
         reference,
         descriptor,
         _options,
         nil,
         _platform_match
       ),
       do: {:ok, descriptor, reference}

  defp resolve_local_head(
         root,
         reference,
         descriptor,
         options,
         platform,
         platform_match
       ) do
    case do_resolve_local_head(
           root,
           reference,
           descriptor,
           options,
           platform,
           platform_match,
           0,
           MapSet.new(),
           options.max_index_manifests
         ) do
      {:ok, resolved, resolved_reference, _budget} ->
        {:ok, resolved, resolved_reference}

      {:error, %Error{} = error, _budget} ->
        {:error, error}
    end
  end

  defp do_resolve_local_head(
         root,
         reference,
         descriptor,
         options,
         platform,
         platform_match,
         depth,
         seen,
         budget
       ) do
    cond do
      not MediaType.index?(descriptor.media_type) ->
        {:ok, descriptor, reference, budget}

      MapSet.member?(seen, descriptor.digest) ->
        local_head_error(
          :index_cycle,
          "image index contains a digest cycle",
          reference,
          budget
        )

      depth >= options.max_index_depth ->
        local_head_error(
          :index_depth_exceeded,
          "image index exceeds the configured depth of #{options.max_index_depth}",
          reference,
          budget
        )

      budget == 0 ->
        local_manifest_budget_error(reference, options, budget)

      true ->
        with {:ok, body, _path} <-
               Store.read_blob(root, descriptor.digest, options.max_manifest_bytes),
             {:ok, index} <-
               decode_manifest(body, descriptor, reference, descriptor, options) do
          descriptors =
            Enum.filter(
              index.manifests,
              &MediaType.image_graph_manifest?(&1.media_type)
            )

          seen = MapSet.put(seen, descriptor.digest)

          case Platform.select(
                 descriptors,
                 platform,
                 reference,
                 platform_match
               ) do
            {:ok, selected} ->
              resolve_local_child(
                root,
                reference,
                selected,
                options,
                platform,
                platform_match,
                depth,
                seen,
                budget
              )

            {:error, %Regc.Oci.Error{code: :platform_not_found} = not_found} ->
              search_local_nested_indexes(
                root,
                reference,
                descriptors,
                options,
                platform,
                platform_match,
                depth,
                seen,
                budget,
                Error.from_oci(not_found)
              )

            {:error, %Regc.Oci.Error{} = error} ->
              {:error, Error.from_oci(error), budget}
          end
        else
          {:error, %Error{} = error} -> {:error, error, budget}
        end
    end
  end

  defp resolve_local_child(
         _root,
         reference,
         _descriptor,
         options,
         _platform,
         _platform_match,
         _depth,
         _seen,
         0
       ),
       do: local_manifest_budget_error(reference, options, 0)

  defp resolve_local_child(
         root,
         reference,
         descriptor,
         options,
         platform,
         platform_match,
         depth,
         seen,
         budget
       ) do
    child_reference = OciReference.pin(reference, descriptor.digest)

    case resolve_manifest_descriptor(root, child_reference, descriptor) do
      {:ok, child_descriptor} ->
        do_resolve_local_head(
          root,
          child_reference,
          child_descriptor,
          options,
          platform,
          platform_match,
          depth + 1,
          seen,
          budget - 1
        )

      {:error, %Error{} = error} ->
        {:error, error, budget - 1}
    end
  end

  defp search_local_nested_indexes(
         root,
         reference,
         descriptors,
         options,
         platform,
         platform_match,
         depth,
         seen,
         budget,
         not_found
       ) do
    candidates =
      Enum.filter(descriptors, fn descriptor ->
        MediaType.index?(descriptor.media_type) or is_nil(descriptor.platform)
      end)

    Enum.reduce_while(candidates, {:none, budget}, fn descriptor, {selection, left} ->
      case resolve_local_child(
             root,
             reference,
             descriptor,
             options,
             platform,
             platform_match,
             depth,
             seen,
             left
           ) do
        {:ok, resolved, resolved_reference, remaining} when selection == :none ->
          {:cont, {{:ok, resolved, resolved_reference}, remaining}}

        {:ok, _resolved, _resolved_reference, remaining} ->
          {:halt,
           {:error,
            Error.new(
              :manifest_resolve,
              :ambiguous_platform,
              "multiple manifests match the requested platform",
              reference: reference
            ), remaining}}

        {:error, %Error{code: :platform_not_found}, remaining} ->
          {:cont, {selection, remaining}}

        {:error, %Error{} = error, remaining} ->
          {:halt, {:error, error, remaining}}
      end
    end)
    |> case do
      {{:ok, resolved, resolved_reference}, remaining} ->
        {:ok, resolved, resolved_reference, remaining}

      {:none, remaining} ->
        {:error, not_found, remaining}

      {:error, %Error{} = error, remaining} ->
        {:error, error, remaining}
    end
  end

  defp local_manifest_budget_error(reference, options, budget) do
    local_head_error(
      :index_manifest_limit_exceeded,
      "image index resolution exceeds the configured manifest limit of #{options.max_index_manifests}",
      reference,
      budget
    )
  end

  defp local_head_error(code, message, reference, budget) do
    {:error,
     Error.new(
       :manifest_resolve,
       code,
       message,
       reference: reference
     ), budget}
  end

  defp normalize_reference(%OciReference{scheme: "ocidir"} = reference),
    do: Reference.parse(reference)

  defp normalize_reference(reference), do: Reference.parse(reference)

  defp resolve_manifest_descriptor(root, %OciReference{digest: digest}, expected)
       when is_binary(digest) do
    with {:ok, stat, _path} <- Store.stat_blob(root, digest),
         :ok <- validate_manifest_descriptor_size(stat.size, expected, digest),
         {:ok, media_type} <- manifest_media_type(root, digest, expected) do
      {:ok,
       %Descriptor{
         media_type: media_type,
         digest: digest,
         size: stat.size
       }}
    end
  end

  defp resolve_manifest_descriptor(root, %OciReference{tag: tag} = reference, _expected)
       when is_binary(tag) do
    with {:ok, index} <- Store.read_index(root),
         entry when is_map(entry) <-
           Enum.find(index["manifests"], &(entry_tag(&1) == tag)),
         {:ok, descriptor} <- descriptor_from_map(entry, reference),
         {:ok, stat, _path} <- Store.stat_blob(root, descriptor.digest),
         :ok <-
           validate_manifest_descriptor_size(
             stat.size,
             descriptor,
             descriptor.digest
           ) do
      {:ok, descriptor}
    else
      nil ->
        Error.result(
          :manifest_get,
          :manifest_not_found,
          "OCI layout tag was not found",
          reference: reference
        )

      {:error, %Error{}} = failure ->
        failure
    end
  end

  defp validate_manifest_descriptor_size(_actual, nil, _digest), do: :ok

  defp validate_manifest_descriptor_size(size, %Descriptor{size: size}, _digest),
    do: :ok

  defp validate_manifest_descriptor_size(actual, descriptor, digest) do
    Error.result(
      :manifest_head,
      :size_mismatch,
      "OCI layout manifest size does not match its descriptor",
      digest: digest,
      details: %{actual: actual, expected: descriptor.size}
    )
  end

  defp manifest_media_type(_root, _digest, %Descriptor{media_type: media_type}),
    do: {:ok, media_type}

  defp manifest_media_type(root, digest, _expected) do
    with {:ok, index} <- Store.read_index(root),
         nil <- Enum.find(index["manifests"], &(&1["digest"] == digest)),
         {:ok, body, _path} <- Store.read_blob(root, digest, 16 * 1024 * 1024),
         {:ok, document} <- JSON.decode(body),
         media_type when is_binary(media_type) <- document["mediaType"] do
      {:ok, media_type}
    else
      entry when is_map(entry) ->
        case entry["mediaType"] do
          media_type when is_binary(media_type) -> {:ok, media_type}
          _missing -> invalid_manifest_media_type(digest)
        end

      _invalid ->
        invalid_manifest_media_type(digest)
    end
  end

  defp invalid_manifest_media_type(digest) do
    Error.result(
      :manifest_get,
      :unsupported_media_type,
      "OCI layout manifest media type is unavailable",
      digest: digest
    )
  end

  defp decode_manifest(body, descriptor, reference, expected, options) do
    response = %Response{
      status: 200,
      body: body,
      headers: manifest_headers(descriptor)
    }

    with :ok <- Verifier.verify(response, reference, expected),
         {:ok, result} <-
           Decoder.decode(
             response,
             reference,
             expected,
             options,
             options.max_manifest_bytes
           ) do
      {:ok,
       struct!(
         Manifest,
         result
         |> Map.from_struct()
         |> Map.put(:metadata, %{})
       )}
    else
      {:error, %Regc.Oci.Error{} = error} ->
        {:error, Error.from_oci(error, operation: :manifest_get)}
    end
  end

  defp manifest_payload(%Manifest{raw: body, descriptor: descriptor}, opts)
       when is_binary(body) do
    configured = Keyword.get(opts, :media_type)

    if is_nil(configured) or configured == descriptor.media_type,
      do: {:ok, body, descriptor.media_type, descriptor},
      else:
        Error.result(
          :manifest_put,
          :invalid_option,
          "media_type does not match the manifest descriptor"
        )
  end

  defp manifest_payload(body, opts) when is_binary(body) do
    case Keyword.get(opts, :media_type) do
      media_type when is_binary(media_type) ->
        {:ok, body, media_type, nil}

      _missing ->
        Error.result(
          :manifest_put,
          :invalid_option,
          "media_type is required for raw manifest bytes"
        )
    end
  end

  defp manifest_payload(document, opts) when is_map(document) do
    media_type =
      Keyword.get(opts, :media_type) ||
        document["mediaType"] ||
        document[:mediaType] ||
        document[:media_type]

    if is_binary(media_type) do
      try do
        {:ok, JSON.encode!(document), media_type, nil}
      rescue
        cause ->
          Error.result(
            :manifest_put,
            :invalid_manifest,
            "manifest map could not be encoded",
            cause: cause
          )
      end
    else
      Error.result(
        :manifest_put,
        :invalid_option,
        "media_type is required for a manifest map"
      )
    end
  end

  defp manifest_payload(_manifest, _opts) do
    Error.result(
      :manifest_put,
      :invalid_manifest,
      "manifest must be decoded manifest data, raw bytes, or a map"
    )
  end

  defp local_manifest_descriptor(body, media_type, expected, reference) do
    requested = reference.digest
    expected_digest = expected && expected.digest
    algorithm_source = requested || expected_digest

    digest =
      if is_binary(algorithm_source) do
        case Digest.compute_for(body, algorithm_source) do
          {:ok, value} -> value
          {:error, _reason} -> nil
        end
      else
        Digest.compute(body)
      end

    descriptor = %Descriptor{
      media_type: media_type,
      digest: digest,
      size: byte_size(body)
    }

    with true <- is_binary(digest),
         :ok <- validate_manifest_expected(descriptor, expected, reference),
         :ok <- validate_requested_digest(descriptor.digest, requested, reference) do
      {:ok, descriptor}
    else
      false ->
        Error.result(
          :manifest_put,
          :invalid_digest,
          "manifest digest algorithm is invalid",
          reference: reference,
          digest: algorithm_source
        )

      {:error, %Error{}} = failure ->
        failure
    end
  end

  defp validate_manifest_expected(_descriptor, nil, _reference), do: :ok

  defp validate_manifest_expected(descriptor, expected, reference) do
    cond do
      descriptor.size != expected.size ->
        Error.result(
          :manifest_put,
          :size_mismatch,
          "manifest size does not match its descriptor",
          reference: reference,
          details: %{actual: descriptor.size, expected: expected.size}
        )

      not Digest.equal?(descriptor.digest, expected.digest) ->
        Error.result(
          :manifest_put,
          :digest_mismatch,
          "manifest digest does not match its descriptor",
          reference: reference,
          details: %{actual: descriptor.digest, expected: expected.digest}
        )

      descriptor.media_type != expected.media_type ->
        Error.result(
          :manifest_put,
          :unsupported_media_type,
          "manifest media type does not match its descriptor",
          reference: reference
        )

      true ->
        :ok
    end
  end

  defp validate_requested_digest(_actual, nil, _reference), do: :ok

  defp validate_requested_digest(actual, expected, _reference) do
    if Digest.equal?(actual, expected) do
      :ok
    else
      Error.result(
        :manifest_put,
        :digest_mismatch,
        "manifest digest does not match the requested reference",
        digest: expected,
        details: %{actual: actual, expected: expected}
      )
    end
  end

  defp within_manifest_limit(body, limit, _reference) when byte_size(body) <= limit, do: :ok

  defp within_manifest_limit(body, limit, reference) do
    Error.result(
      :manifest_put,
      :response_too_large,
      "manifest exceeds max_manifest_bytes",
      reference: reference,
      details: %{actual: byte_size(body), limit: limit}
    )
  end

  defp write_verified_bytes(root, descriptor, body) do
    temp = Store.temp_path(root, "manifest")

    result =
      with :ok <- File.write(temp, body, [:binary, :sync]),
           :ok <- commit_verified_blob(root, descriptor, temp) do
        :ok
      else
        {:error, %Error{}} = failure ->
          failure

        {:error, reason} ->
          Error.result(
            :ocidir_write,
            :file_error,
            "OCI layout content could not be written",
            reference: root,
            digest: descriptor.digest,
            cause: reason
          )
      end

    _ = File.rm(temp)
    result
  end

  defp record_manifest_reference(
         _root,
         %OciReference{tag: nil},
         _descriptor,
         %{subject: nil}
       ),
       do: :ok

  defp record_manifest_reference(
         root,
         %OciReference{tag: nil},
         descriptor,
         manifest
       ) do
    case Store.update_index(root, fn index ->
           manifests =
             Enum.reject(index["manifests"], fn entry ->
               entry["digest"] == descriptor.digest and is_nil(entry_tag(entry))
             end)

           entry = manifest_index_entry(descriptor, manifest, nil)

           {:ok, %{index | "manifests" => manifests ++ [entry]}, :ok}
         end) do
      {:ok, :ok} -> :ok
      {:error, %Error{}} = failure -> failure
    end
  end

  defp record_manifest_reference(
         root,
         %OciReference{tag: tag},
         descriptor,
         manifest
       ) do
    case Store.update_index(root, fn index ->
           manifests =
             Enum.reject(index["manifests"], fn entry ->
               entry_tag(entry) == tag
             end)

           entry = manifest_index_entry(descriptor, manifest, tag)

           {:ok, %{index | "manifests" => manifests ++ [entry]}, :ok}
         end) do
      {:ok, :ok} -> :ok
      {:error, %Error{}} = failure -> failure
    end
  end

  defp manifest_index_entry(descriptor, manifest, tag) do
    annotations =
      manifest.document
      |> Map.get("annotations", %{})
      |> then(&(&1 || %{}))
      |> then(fn annotations ->
        if is_binary(tag), do: Map.put(annotations, @ref_name, tag), else: annotations
      end)

    descriptor
    |> Map.put(:artifact_type, manifest.artifact_type)
    |> Map.put(:annotations, annotations)
    |> descriptor_document(true)
  end

  defp inline_blob(repository, descriptor, max_inline_bytes) do
    case Content.decode_inline_source(descriptor.data, descriptor, max_inline_bytes) do
      {:ok, bytes} ->
        Reader.open(bytes, descriptor, blob_metadata(repository, descriptor, byte_size(bytes)))

      {:error, reason} ->
        Error.result(
          :blob_get,
          :invalid_descriptor,
          "inline blob data is invalid",
          reference: repository,
          digest: descriptor.digest,
          cause: reason
        )
    end
  end

  defp file_blob(repository, descriptor) do
    root = Reference.path(repository)

    with :ok <- Store.open(root),
         {:ok, stat, path} <- Store.stat_blob(root, descriptor.digest),
         :ok <- validate_blob_size(stat.size, descriptor, repository),
         {:ok, reader} <-
           Reader.open(
             {:file, path},
             descriptor,
             blob_metadata(repository, descriptor, stat.size)
           ) do
      {:ok, reader}
    end
  end

  defp blob_metadata(repository, descriptor, size) do
    %BlobMetadata{
      repository: repository,
      digest: descriptor.digest,
      size: size,
      media_type: descriptor.media_type,
      status: 200,
      headers: %{
        "content-length" => Integer.to_string(size),
        "content-type" => descriptor.media_type,
        "docker-content-digest" => descriptor.digest
      },
      metadata: RegistryMetadata.from_headers(%{})
    }
  end

  defp blob_put_config(opts) do
    descriptor = Keyword.get(opts, :descriptor)
    media_type = Keyword.get(opts, :media_type)
    progress = Keyword.get(opts, :progress)
    mode = Keyword.get(opts, :mode, :auto)
    chunk_size = Keyword.get(opts, :chunk_size, 4 * 1024 * 1024)
    mount = Keyword.get(opts, :mount, true)

    with :ok <- validate_local_blob_mode(mode),
         :ok <- validate_local_chunk_size(chunk_size),
         :ok <- validate_local_mount(mount),
         {:ok, descriptor} <- optional_descriptor(descriptor),
         {:ok, media_type} <- blob_media_type(media_type, descriptor),
         :ok <- validate_progress(progress) do
      {:ok, %{descriptor: descriptor, media_type: media_type, progress: progress}}
    end
  end

  defp validate_local_blob_mode(mode) when mode in [:auto, :monolithic, :chunked],
    do: :ok

  defp validate_local_blob_mode(_mode), do: invalid_blob_option(:mode)

  defp validate_local_chunk_size(size) when is_integer(size) and size > 0, do: :ok
  defp validate_local_chunk_size(_size), do: invalid_blob_option(:chunk_size)

  defp validate_local_mount(value) when is_boolean(value), do: :ok
  defp validate_local_mount(_value), do: invalid_blob_option(:mount)

  defp optional_descriptor(nil), do: {:ok, nil}
  defp optional_descriptor(descriptor), do: normalize_descriptor(descriptor, :infinity)

  defp blob_media_type(nil, %Descriptor{media_type: media_type}), do: {:ok, media_type}
  defp blob_media_type(nil, nil), do: {:ok, @blob_media_type}

  defp blob_media_type(media_type, %Descriptor{media_type: media_type}),
    do: {:ok, media_type}

  defp blob_media_type(media_type, nil) when is_binary(media_type) do
    if Descriptor.media_type_valid?(media_type),
      do: {:ok, media_type},
      else: invalid_blob_option(:media_type)
  end

  defp blob_media_type(_media_type, _descriptor), do: invalid_blob_option(:media_type)

  defp validate_progress(nil), do: :ok
  defp validate_progress(progress) when is_function(progress, 1), do: :ok
  defp validate_progress(_progress), do: invalid_blob_option(:progress)

  defp invalid_blob_option(option) do
    Error.result(
      :blob_put,
      :invalid_option,
      "blob upload option is invalid",
      cause: {:invalid_option, option}
    )
  end

  defp normalize_blob_source(source, config, repository) when is_binary(source) do
    descriptor =
      config.descriptor ||
        %Descriptor{
          media_type: config.media_type,
          digest: Digest.compute(source),
          size: byte_size(source)
        }

    with :ok <- verify_binary_source(source, descriptor, repository) do
      {:ok, %{enumerable: [source], descriptor: descriptor, media_type: descriptor.media_type}}
    end
  end

  defp normalize_blob_source({:iodata, data}, config, repository) do
    try do
      normalize_blob_source(IO.iodata_to_binary(data), config, repository)
    rescue
      cause -> invalid_blob_source(repository, cause)
    end
  end

  defp normalize_blob_source({:stream, enumerable}, config, repository) do
    if Enumerable.impl_for(enumerable),
      do:
        {:ok,
         %{
           enumerable: enumerable,
           descriptor: config.descriptor,
           media_type: config.media_type
         }},
      else: invalid_blob_source(repository, :not_enumerable)
  end

  defp normalize_blob_source({:factory, factory}, config, repository)
       when is_function(factory, 0) do
    try do
      enumerable = factory.()

      if Enumerable.impl_for(enumerable),
        do:
          {:ok,
           %{
             enumerable: enumerable,
             descriptor: config.descriptor,
             media_type: config.media_type
           }},
        else: invalid_blob_source(repository, :factory_not_enumerable)
    rescue
      cause -> invalid_blob_source(repository, {:factory, cause})
    catch
      kind, cause -> invalid_blob_source(repository, {:factory, {kind, cause}})
    end
  end

  defp normalize_blob_source(_source, _config, repository),
    do: invalid_blob_source(repository, :invalid_source)

  defp invalid_blob_source(repository, cause) do
    Error.result(
      :blob_put,
      :invalid_body,
      "blob source must be binary, iodata, a stream, or a factory",
      reference: repository,
      cause: cause
    )
  end

  defp verify_binary_source(body, descriptor, repository) do
    cond do
      descriptor.size != byte_size(body) ->
        Error.result(
          :blob_put,
          :size_mismatch,
          "blob source size does not match its descriptor",
          reference: repository,
          digest: descriptor.digest,
          details: %{actual: byte_size(body), expected: descriptor.size}
        )

      not digest_matches?(body, descriptor.digest) ->
        Error.result(
          :blob_put,
          :digest_mismatch,
          "blob source digest does not match its descriptor",
          reference: repository,
          digest: descriptor.digest
        )

      true ->
        :ok
    end
  end

  defp write_blob_source(root, repository, source, config) do
    case source.descriptor do
      %Descriptor{} = descriptor ->
        case verify_stored_blob(root, descriptor) do
          :ok ->
            with :ok <-
                   notify_blob_progress(
                     config.progress,
                     :skipped,
                     descriptor,
                     descriptor.size
                   ) do
              {:ok, descriptor}
            end

          {:error, %Error{code: :blob_not_found}} ->
            stream_blob_source(root, repository, source, config)

          {:error, %Error{}} = failure ->
            failure
        end

      nil ->
        stream_blob_source(root, repository, source, config)
    end
  end

  defp stream_blob_source(root, repository, source, config) do
    temp = Store.temp_path(root, "blob")

    try do
      with {:ok, algorithm} <- source_algorithm(source, repository),
           {:ok, file} <- open_temp(temp, repository),
           {:ok, state} <-
             consume_and_close_source(
               source.enumerable,
               file,
               algorithm,
               source.descriptor,
               repository,
               config.progress
             ),
           {:ok, descriptor} <- complete_blob_descriptor(state, source, repository),
           :ok <- commit_verified_blob(root, descriptor, temp) do
        {:ok, descriptor}
      else
        {:error, %Error{}} = failure -> failure
      end
    rescue
      exception in Regc.Blob.Reader.Error ->
        {:error, exception.error}

      cause ->
        Error.result(
          :blob_put,
          :source_error,
          "blob source failed during local copy",
          reference: repository,
          cause: cause
        )
    catch
      kind, cause ->
        Error.result(
          :blob_put,
          :source_error,
          "blob source failed during local copy",
          reference: repository,
          cause: {kind, cause}
        )
    after
      _ = File.rm(temp)
    end
  end

  defp source_algorithm(%{descriptor: %Descriptor{digest: digest}}, repository) do
    case Digest.parse(digest) do
      {:ok, algorithm, _encoded} ->
        {:ok, algorithm}

      {:error, reason} ->
        Error.result(
          :blob_put,
          :invalid_digest,
          "blob descriptor digest is invalid",
          reference: repository,
          digest: digest,
          cause: reason
        )
    end
  end

  defp source_algorithm(_source, _repository), do: {:ok, :sha256}

  defp open_temp(path, repository) do
    case File.open(path, [:write, :binary, :exclusive, :raw]) do
      {:ok, file} ->
        {:ok, file}

      {:error, reason} ->
        Error.result(
          :blob_put,
          :file_error,
          "temporary OCI layout blob could not be opened",
          reference: repository,
          cause: reason
        )
    end
  end

  defp consume_source(enumerable, file, algorithm, expected, repository, progress) do
    Enum.reduce_while(
      enumerable,
      {:ok, %{hash: :crypto.hash_init(algorithm), algorithm: algorithm, bytes: 0}},
      fn chunk, {:ok, state} ->
        with {:ok, body} <- source_chunk(chunk, repository),
             bytes = state.bytes + byte_size(body),
             :ok <- source_within_size(bytes, expected, repository),
             :ok <- write_chunk(file, body, repository),
             :ok <- notify_blob_progress(progress, :active, expected, bytes) do
          {:cont,
           {:ok,
            %{
              state
              | hash: :crypto.hash_update(state.hash, body),
                bytes: bytes
            }}}
        else
          {:error, %Error{}} = failure -> {:halt, failure}
        end
      end
    )
  end

  defp consume_and_close_source(
         enumerable,
         file,
         algorithm,
         expected,
         repository,
         progress
       ) do
    try do
      consume_source(enumerable, file, algorithm, expected, repository, progress)
    after
      _ = File.close(file)
    end
  end

  defp source_chunk(chunk, repository) do
    try do
      {:ok, IO.iodata_to_binary(chunk)}
    rescue
      cause -> invalid_blob_source(repository, {:chunk, cause})
    end
  end

  defp source_within_size(bytes, %Descriptor{size: expected}, repository)
       when bytes > expected do
    Error.result(
      :blob_put,
      :size_mismatch,
      "blob source is larger than its descriptor",
      reference: repository,
      details: %{actual: bytes, expected: expected}
    )
  end

  defp source_within_size(_bytes, _expected, _repository), do: :ok

  defp write_chunk(file, body, repository) do
    IO.binwrite(file, body)
    :ok
  rescue
    cause ->
      Error.result(
        :blob_put,
        :file_error,
        "OCI layout blob could not be written",
        reference: repository,
        cause: cause
      )
  end

  defp complete_blob_descriptor(state, source, repository) do
    digest = Digest.format(state.algorithm, :crypto.hash_final(state.hash))

    descriptor =
      source.descriptor ||
        %Descriptor{
          media_type: source.media_type,
          digest: digest,
          size: state.bytes
        }

    cond do
      descriptor.size != state.bytes ->
        Error.result(
          :blob_put,
          :size_mismatch,
          "blob source size does not match its descriptor",
          reference: repository,
          digest: descriptor.digest,
          details: %{actual: state.bytes, expected: descriptor.size}
        )

      not Digest.equal?(descriptor.digest, digest) ->
        Error.result(
          :blob_put,
          :digest_mismatch,
          "blob source digest does not match its descriptor",
          reference: repository,
          digest: descriptor.digest,
          details: %{actual: digest, expected: descriptor.digest}
        )

      true ->
        {:ok, descriptor}
    end
  end

  defp verify_stored_blob(root, descriptor) do
    case Store.stat_blob(root, descriptor.digest) do
      {:ok, stat, path} ->
        with :ok <- validate_blob_size(stat.size, descriptor, root),
             {:ok, actual} <- digest_file(path, descriptor.digest, root),
             true <- Digest.equal?(actual, descriptor.digest) do
          :ok
        else
          false ->
            Error.result(
              :blob_verify,
              :digest_mismatch,
              "OCI layout blob content does not match its digest",
              reference: root,
              digest: descriptor.digest
            )

          {:error, %Error{}} = failure ->
            failure
        end

      {:error, %Error{}} = failure ->
        failure
    end
  end

  defp commit_verified_blob(root, descriptor, temp) do
    case Store.commit_blob(root, descriptor.digest, temp) do
      :ok ->
        case verify_stored_blob(root, descriptor) do
          :ok ->
            :ok

          {:error, %Error{}} = failure ->
            _ = Store.delete_blob(root, descriptor.digest)
            failure
        end

      {:error, %Error{}} = failure ->
        failure
    end
  end

  defp digest_file(path, expected, root) do
    with {:ok, algorithm, _encoded} <- Digest.parse(expected),
         {:ok, file} <- File.open(path, [:read, :binary, :raw]) do
      result = digest_file_chunks(file, :crypto.hash_init(algorithm), algorithm, root)
      _ = File.close(file)
      result
    else
      {:error, %Error{}} = failure ->
        failure

      {:error, reason} ->
        Error.result(
          :blob_verify,
          :file_error,
          "OCI layout blob could not be verified",
          reference: root,
          digest: expected,
          cause: reason
        )
    end
  end

  defp digest_file_chunks(file, hash, algorithm, root) do
    case IO.binread(file, 64 * 1024) do
      chunk when is_binary(chunk) ->
        digest_file_chunks(file, :crypto.hash_update(hash, chunk), algorithm, root)

      :eof ->
        {:ok, Digest.format(algorithm, :crypto.hash_final(hash))}

      {:error, reason} ->
        Error.result(
          :blob_verify,
          :file_error,
          "OCI layout blob could not be verified",
          reference: root,
          cause: reason
        )
    end
  end

  defp digest_matches?(body, digest) do
    case Digest.compute_for(body, digest) do
      {:ok, actual} -> Digest.equal?(actual, digest)
      {:error, _reason} -> false
    end
  end

  defp validate_blob_size(size, %Descriptor{size: size}, _reference), do: :ok

  defp validate_blob_size(actual, descriptor, reference) do
    Error.result(
      :blob_verify,
      :size_mismatch,
      "OCI layout blob size does not match its descriptor",
      reference: reference,
      digest: descriptor.digest,
      details: %{actual: actual, expected: descriptor.size}
    )
  end

  defp normalize_descriptor(%Descriptor{} = descriptor, max_inline_bytes) do
    descriptor
    |> descriptor_document(true)
    |> normalize_descriptor(max_inline_bytes)
  end

  defp normalize_descriptor(descriptor, max_inline_bytes) when is_map(descriptor) do
    case Descriptor.from_map(descriptor, max_data_bytes: max_inline_bytes) do
      {:ok, parsed} ->
        {:ok, parsed}

      {:error, reason} ->
        Error.result(
          :blob,
          :invalid_descriptor,
          "blob descriptor is invalid",
          cause: reason
        )
    end
  end

  defp normalize_descriptor(_descriptor, _max_inline_bytes) do
    Error.result(
      :blob,
      :invalid_descriptor,
      "blob descriptor is invalid"
    )
  end

  defp descriptor_from_map(document, reference) do
    case Descriptor.from_map(document, max_data_bytes: :infinity) do
      {:ok, descriptor} ->
        {:ok, descriptor}

      {:error, reason} ->
        Error.result(
          :manifest_get,
          :invalid_manifest,
          "OCI layout index descriptor is invalid",
          reference: reference,
          cause: reason
        )
    end
  end

  defp descriptor_document(descriptor, include_optional) do
    required = %{
      "mediaType" => descriptor.media_type,
      "digest" => descriptor.digest,
      "size" => descriptor.size
    }

    if include_optional do
      required
      |> put_optional("urls", descriptor.urls)
      |> put_optional("data", descriptor.data)
      |> put_optional("platform", platform_document(descriptor.platform))
      |> put_optional("artifactType", descriptor.artifact_type)
      |> put_optional("annotations", descriptor.annotations)
    else
      required
    end
  end

  defp platform_document(nil), do: nil
  defp platform_document(platform), do: Regc.Oci.Platform.Normalizer.document(platform)
  defp put_optional(map, _key, nil), do: map
  defp put_optional(map, _key, value) when value == %{}, do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)

  defp manifest_headers(descriptor) do
    %{
      "content-length" => Integer.to_string(descriptor.size),
      "content-type" => descriptor.media_type,
      "docker-content-digest" => descriptor.digest
    }
  end

  defp entry_tag(%{"annotations" => annotations}) when is_map(annotations),
    do: annotations[@ref_name]

  defp entry_tag(_entry), do: nil

  defp listing_config(opts) do
    page_size = Keyword.get(opts, :page_size)
    all = Keyword.get(opts, :all, is_nil(page_size))
    last = Keyword.get(opts, :last)

    cond do
      not is_nil(page_size) and (not is_integer(page_size) or page_size <= 0) ->
        invalid_listing_option(:page_size)

      not is_boolean(all) ->
        invalid_listing_option(:all)

      not is_nil(last) and not is_binary(last) ->
        invalid_listing_option(:last)

      true ->
        {:ok, %{page_size: page_size, all: all, last: last}}
    end
  end

  defp invalid_listing_option(option) do
    Error.result(
      :pagination,
      :invalid_option,
      "OCI layout listing option is invalid",
      cause: {:invalid_option, option}
    )
  end

  defp after_tag(items, nil), do: items
  defp after_tag(items, last), do: Enum.drop_while(items, &(&1 <= last))

  defp finish_local_listing(items, _reference, _operation, %{page_size: nil}),
    do: {:ok, items}

  defp finish_local_listing(items, _reference, _operation, %{all: true}),
    do: {:ok, items}

  defp finish_local_listing(items, reference, operation, config) do
    {page_items, remaining} = Enum.split(items, config.page_size)

    {:ok,
     %Page{
       items: page_items,
       backend: __MODULE__,
       operation: operation,
       request_url: reference.original,
       next_url: local_next_url(reference.original, remaining),
       context: %{
         reference: reference,
         remaining: remaining,
         page_size: config.page_size
       },
       metadata: RegistryMetadata.from_headers(%{})
     }}
  end

  defp local_next_url(_request_url, []), do: nil

  defp local_next_url(request_url, _remaining),
    do: request_url <> "#regc-local-page"

  defp validate_artifact_filter(nil), do: :ok

  defp validate_artifact_filter(value) when is_binary(value) do
    if Descriptor.media_type_valid?(value),
      do: :ok,
      else: invalid_listing_option(:artifact_type)
  end

  defp validate_artifact_filter(_value), do: invalid_listing_option(:artifact_type)

  defp local_referrers(root, entries, subject_digest, artifact_type) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, descriptors} ->
      with {:ok, descriptor} <- descriptor_from_map(entry, root),
           {:ok, body, _path} <-
             Store.read_blob(root, descriptor.digest, 16 * 1024 * 1024),
           {:ok, document} <- JSON.decode(body) do
        if get_in(document, ["subject", "digest"]) == subject_digest and
             (is_nil(artifact_type) or
                document["artifactType"] == artifact_type or
                descriptor.artifact_type == artifact_type) do
          descriptor = %{descriptor | artifact_type: document["artifactType"]}
          {:cont, {:ok, [descriptor | descriptors]}}
        else
          {:cont, {:ok, descriptors}}
        end
      else
        {:error, %Error{code: :blob_not_found}} ->
          {:cont, {:ok, descriptors}}

        {:error, %Error{}} = failure ->
          {:halt, failure}

        {:error, reason} ->
          {:halt,
           Error.result(
             :referrer_list,
             :invalid_manifest,
             "OCI layout referrer manifest contains invalid JSON",
             reference: root,
             cause: reason
           )}
      end
    end)
    |> case do
      {:ok, descriptors} ->
        {:ok,
         descriptors
         |> Enum.reverse()
         |> Enum.uniq_by(& &1.digest)}

      {:error, %Error{}} = failure ->
        failure
    end
  end

  defp validate_local_head_options(opts) do
    if Enum.all?(opts, fn
         {:require_digest, value} -> is_boolean(value)
         {:fallback, value} -> is_boolean(value)
         {:platform_match, value} -> value in [:exact, :compatible_best]
       end),
       do: :ok,
       else:
         Error.result(
           :manifest_head,
           :invalid_option,
           "OCI layout manifest head option is invalid"
         )
  end

  defp notify_blob_progress(nil, _event, _descriptor, _current), do: :ok

  defp notify_blob_progress(progress, event, descriptor, current) do
    progress.(%{
      event: event,
      digest: descriptor && descriptor.digest,
      current: current,
      total: descriptor && descriptor.size
    })

    :ok
  rescue
    cause ->
      Error.result(
        :blob_put,
        :progress_callback_failed,
        "blob progress callback failed",
        cause: cause
      )
  catch
    kind, cause ->
      Error.result(
        :blob_put,
        :progress_callback_failed,
        "blob progress callback failed",
        cause: {kind, cause}
      )
  end

  defp unsupported(operation, reference) do
    Error.result(
      operation,
      :backend_unsupported,
      "#{operation} is not supported for OCI layouts",
      operation: operation,
      reference: reference
    )
  end
end
