defmodule Regc.Image do
  @moduledoc """
  Backend-independent image graph operations.

  `copy/4` verifies the source manifest graph before mutating the target,
  deduplicates blobs by digest, copies blobs with bounded concurrency, and
  publishes manifests in dependency order with the requested root reference
  last.
  """

  alias Regc.{Blob, Client, Error, Manifest, Page, Referrer, Tag}
  alias Regc.OCILayout.Reference, as: LayoutReference
  alias Regc.Oci.{Descriptor, Digest, Platform, Reference}
  alias Regc.Oci.Platform.{Compatibility, Matcher}

  @copy_options [
    :concurrency,
    :mount,
    :progress,
    :platforms,
    :platform_match,
    :include_referrers,
    :referrer_options,
    :include_digest_tags,
    :cancel
  ]
  @layout_options [:layout_tag]

  @doc """
  Copies an image or multi-platform image graph.

  Options:

    * `:concurrency` - maximum concurrent blob copies (default `4`)
    * `:mount` - attempt server-side blob mounts (default `true`)
    * `:progress` - arity-one callback receiving blob and manifest events
    * `:platforms` - platform strings to retain from recursive indexes
    * `:platform_match` - `:exact` or `:compatible_best` (default)
    * `:include_referrers` - recursively copy subject referrers (default `false`)
    * `:referrer_options` - options such as `:artifact_type` for referrer discovery
    * `:include_digest_tags` - preserve `algorithm-encoded.*` artifact tags
    * `:cancel` - zero-arity function returning true to cancel cooperatively

  Exact source manifest bytes are preserved, so digest-addressed child
  manifests retain their digest at the target. When a platform filter changes
  an index, Regc writes a new, internally consistent index containing only the
  selected descriptors.
  """
  @spec copy(
          Client.t(),
          String.t() | Reference.t(),
          String.t() | Reference.t(),
          keyword()
        ) :: :ok | {:error, Error.t()}
  def copy(client, source, target, opts \\ [])

  def copy(%Client{} = client, source, target, opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      with {:ok, result} <- copy_graph(client, source, target, opts, nil),
           :ok <- copy_requested_digest_tags(client, result),
           :ok <- copy_requested_referrers(client, result) do
        :ok
      end
    else
      invalid_copy_options()
    end
  end

  def copy(%Client{}, _source, _target, _opts) do
    Error.result(
      :image_copy,
      :invalid_option,
      "image copy options must be a keyword list"
    )
  end

  @doc """
  Adds a tag to a manifest in the same repository without transferring blobs
  or child manifests.
  """
  @spec retag(
          Client.t(),
          String.t() | Reference.t(),
          String.t() | Reference.t(),
          keyword()
        ) :: :ok | {:error, Error.t()}
  def retag(client, source, target, opts \\ [])

  def retag(%Client{} = client, source, target, opts)
      when is_list(opts) do
    if Keyword.keyword?(opts) do
      with {:ok, source_reference} <-
             operation_reference(client, source, :image_retag),
           {:ok, target_reference} <-
             operation_reference(client, target, :image_retag),
           :ok <- validate_retag_references(source_reference, target_reference),
           {:ok, manifest} <- Manifest.get(client, source_reference, opts),
           {:ok, _metadata} <-
             Manifest.put(client, target_reference, manifest, opts) do
        :ok
      end
    else
      invalid_image_option(:image_retag)
    end
  end

  def retag(%Client{}, _source, _target, _opts),
    do: invalid_image_option(:image_retag)

  @doc """
  Exports an image graph to an OCI image-layout directory.

  `layout` may be an `ocidir://` reference or a filesystem path. For a path,
  `:layout_tag` defaults to the source tag and then to `latest`.
  """
  @spec export(
          Client.t(),
          String.t() | Reference.t(),
          String.t() | Reference.t(),
          keyword()
        ) :: :ok | {:error, Error.t()}
  def export(client, source, layout, opts \\ [])

  def export(%Client{} = client, source, layout, opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      {layout_opts, copy_opts} = Keyword.split(opts, @layout_options)

      with {:ok, source_reference} <-
             operation_reference(client, source, :image_export),
           tag = Keyword.get(layout_opts, :layout_tag, source_reference.tag || "latest"),
           {:ok, layout_reference} <-
             normalize_layout_reference(layout, tag, :image_export) do
        copy(client, source_reference, layout_reference, copy_opts)
      end
    else
      invalid_image_option(:image_export)
    end
  end

  def export(%Client{}, _source, _layout, _opts),
    do: invalid_image_option(:image_export)

  @doc """
  Imports an image graph from an OCI image-layout directory.

  `layout` may be an `ocidir://` reference or a filesystem path. For a path,
  `:layout_tag` defaults to the target tag and then to `latest`.
  """
  @spec import(
          Client.t(),
          String.t() | Reference.t(),
          String.t() | Reference.t(),
          keyword()
        ) :: :ok | {:error, Error.t()}
  def import(client, layout, target, opts \\ [])

  def import(%Client{} = client, layout, target, opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      {layout_opts, copy_opts} = Keyword.split(opts, @layout_options)

      with {:ok, target_reference} <-
             operation_reference(client, target, :image_import),
           tag = Keyword.get(layout_opts, :layout_tag, target_reference.tag || "latest"),
           {:ok, layout_reference} <-
             normalize_layout_reference(layout, tag, :image_import) do
        copy(client, layout_reference, target_reference, copy_opts)
      end
    else
      invalid_image_option(:image_import)
    end
  end

  def import(%Client{}, _layout, _target, _opts),
    do: invalid_image_option(:image_import)

  defp copy_graph(client, source, target, opts, expected) do
    {copy_opts, operation_opts} = Keyword.split(opts, @copy_options)
    concurrency = Keyword.get(copy_opts, :concurrency, 4)
    mount? = Keyword.get(copy_opts, :mount, true)
    progress = Keyword.get(copy_opts, :progress)
    platforms = Keyword.get(copy_opts, :platforms, [])
    platform_match = Keyword.get(copy_opts, :platform_match, :compatible_best)
    include_referrers? = Keyword.get(copy_opts, :include_referrers, false)
    referrer_options = Keyword.get(copy_opts, :referrer_options, [])
    include_digest_tags? = Keyword.get(copy_opts, :include_digest_tags, false)
    cancel = Keyword.get(copy_opts, :cancel)

    with :ok <-
           validate_copy_options(
             concurrency,
             mount?,
             progress,
             platforms,
             platform_match,
             include_referrers?,
             referrer_options,
             include_digest_tags?,
             cancel
           ),
         :ok <- check_cancel(cancel),
         {:ok, platform_filters} <- normalize_platform_filters(platforms),
         {:ok, target_reference} <- target_reference(client, target),
         {:ok, limits} <- graph_limits(client, operation_opts),
         {:ok, graph} <-
           load_graph(
             client,
             source,
             operation_opts,
             limits,
             expected,
             cancel
           ),
         {:ok, graph} <- filter_graph(graph, platform_filters, platform_match),
         :ok <-
           copy_blobs(
             client,
             graph,
             target_reference,
             operation_opts,
             concurrency,
             mount?,
             progress,
             cancel
           ),
         :ok <-
           publish_manifests(
             client,
             graph,
             target_reference,
             operation_opts,
             progress,
             cancel
           ) do
      {:ok,
       %{
         cancel: cancel,
         concurrency: concurrency,
         graph: graph,
         include_digest_tags?: include_digest_tags?,
         include_referrers?: include_referrers?,
         limits: limits,
         mount?: mount?,
         operation_opts: operation_opts,
         platform_match: platform_match,
         progress: progress,
         referrer_options: referrer_options,
         target_reference: target_reference
       }}
    end
  end

  defp validate_copy_options(
         concurrency,
         mount?,
         progress,
         platforms,
         platform_match,
         include_referrers?,
         referrer_options,
         include_digest_tags?,
         cancel
       )
       when is_integer(concurrency) and concurrency > 0 and is_boolean(mount?) and
              (is_nil(progress) or is_function(progress, 1)) and is_list(platforms) and
              platform_match in [:exact, :compatible_best] and
              is_boolean(include_referrers?) and is_list(referrer_options) do
    if Keyword.keyword?(referrer_options) and is_boolean(include_digest_tags?) and
         (is_nil(cancel) or is_function(cancel, 0)),
       do: :ok,
       else: invalid_copy_options()
  end

  defp validate_copy_options(
         _concurrency,
         _mount?,
         _progress,
         _platforms,
         _platform_match,
         _include_referrers?,
         _referrer_options,
         _include_digest_tags?,
         _cancel
       ),
       do: invalid_copy_options()

  defp invalid_copy_options do
    Error.result(
      :image_copy,
      :invalid_option,
      "copy concurrency, mount, progress, platforms, platform matching, and referrer options are invalid"
    )
  end

  defp normalize_platform_filters(platforms) do
    Enum.reduce_while(platforms, {:ok, []}, fn
      "", {:ok, filters} ->
        {:cont, {:ok, filters ++ [:unassigned]}}

      %Platform{} = platform, {:ok, filters} ->
        {:cont, {:ok, filters ++ [platform]}}

      platform, {:ok, filters} ->
        case Platform.parse(platform) do
          {:ok, parsed} ->
            {:cont, {:ok, filters ++ [parsed]}}

          {:error, %Regc.Oci.Error{} = error} ->
            {:halt, {:error, Error.from_oci(error, operation: :image_copy)}}
        end
    end)
    |> case do
      {:ok, filters} -> {:ok, Enum.uniq(filters)}
      {:error, %Error{}} = failure -> failure
    end
  end

  defp target_reference(client, target),
    do: operation_reference(client, target, :image_copy)

  defp operation_reference(_client, %Reference{} = reference, _operation),
    do: {:ok, reference}

  defp operation_reference(client, value, operation) when is_binary(value) do
    parser_result =
      if String.starts_with?(value, "ocidir://") do
        LayoutReference.parse(value)
      else
        Reference.parse(value, Client.option_keyword(client))
      end

    case parser_result do
      {:ok, reference} ->
        {:ok, reference}

      {:error, %Regc.Oci.Error{} = error} ->
        {:error, Error.from_oci(error, operation: operation)}

      {:error, %Error{}} = failure ->
        failure
    end
  end

  defp operation_reference(_client, value, operation) do
    Error.result(
      operation,
      :invalid_reference,
      "image reference must be a registry or OCI-layout reference",
      reference: value
    )
  end

  defp normalize_layout_reference(
         %Reference{scheme: "ocidir"} = reference,
         _tag,
         _operation
       ),
       do: {:ok, reference}

  defp normalize_layout_reference(path, tag, _operation)
       when is_binary(path) and is_binary(tag) do
    value =
      if String.starts_with?(path, "ocidir://"),
        do: path,
        else: LayoutReference.format(path, tag)

    case LayoutReference.parse(value) do
      {:ok, reference} -> {:ok, reference}
      {:error, %Error{}} = failure -> failure
    end
  end

  defp normalize_layout_reference(value, _tag, operation) do
    Error.result(
      operation,
      :invalid_reference,
      "OCI layout must be a filesystem path or ocidir reference",
      reference: value
    )
  end

  defp validate_retag_references(
         %Reference{tag: _source_tag} = source,
         %Reference{tag: target_tag} = target
       ) do
    cond do
      not is_binary(target_tag) ->
        Error.result(
          :image_retag,
          :tag_required,
          "image retag target must include a tag",
          reference: target
        )

      repository_identity(source) != repository_identity(target) ->
        Error.result(
          :image_retag,
          :repository_mismatch,
          "image retag source and target must use the same repository",
          reference: target,
          details: %{
            source: repository_identity(source),
            target: repository_identity(target)
          }
        )

      true ->
        :ok
    end
  end

  defp repository_identity(%Reference{scheme: "ocidir", registry: path}),
    do: {:ocidir, Path.expand(path)}

  defp repository_identity(%Reference{} = reference) do
    endpoint = reference.api_registry || reference.registry
    {:registry, endpoint, reference.path_prefix, reference.repository}
  end

  defp invalid_image_option(operation) do
    Error.result(
      operation,
      :invalid_option,
      "image operation options must be a keyword list"
    )
  end

  defp graph_limits(client, operation_opts) do
    case Client.options(client, operation_opts) do
      {:ok, options} ->
        {:ok,
         %{
           max_depth: options.max_index_depth,
           max_manifests: options.max_index_manifests
         }}

      {:error, %Error{}} = error ->
        error
    end
  end

  defp load_graph(client, source, operation_opts, limits, expected, cancel) do
    get_opts =
      if is_nil(expected),
        do: operation_opts,
        else: [expected: expected] ++ operation_opts

    with :ok <- check_cancel(cancel),
         {:ok, root} <- Manifest.get(client, source, get_opts),
         {:ok, graph} <-
           load_manifest_node(
             client,
             root,
             operation_opts,
             limits,
             0,
             cancel,
             %{nodes: %{}, order: [], visiting: MapSet.new()}
           ) do
      {:ok,
       Map.merge(graph, %{
         order: Enum.reverse(graph.order),
         root_digest: root.descriptor.digest,
         source_root_digest: root.descriptor.digest,
         source_repository: root.reference
       })}
    end
  end

  defp load_manifest_node(
         _client,
         manifest,
         _operation_opts,
         _limits,
         _depth,
         _cancel,
         graph
       )
       when is_map_key(graph.nodes, manifest.descriptor.digest),
       do: {:ok, graph}

  defp load_manifest_node(
         client,
         manifest,
         operation_opts,
         limits,
         depth,
         cancel,
         graph
       ) do
    digest = manifest.descriptor.digest

    cond do
      depth > limits.max_depth ->
        Error.result(
          :image_copy,
          :index_depth_exceeded,
          "image copy exceeded max_index_depth",
          digest: digest,
          details: %{max_index_depth: limits.max_depth}
        )

      map_size(graph.nodes) >= limits.max_manifests ->
        Error.result(
          :image_copy,
          :index_manifest_limit,
          "image copy exceeded max_index_manifests",
          digest: digest,
          details: %{max_index_manifests: limits.max_manifests}
        )

      MapSet.member?(graph.visiting, digest) ->
        Error.result(
          :image_copy,
          :manifest_cycle,
          "image manifest graph contains a cycle",
          digest: digest
        )

      true ->
        graph = %{graph | visiting: MapSet.put(graph.visiting, digest)}

        with {:ok, graph} <-
               load_manifest_children(
                 client,
                 manifest,
                 operation_opts,
                 limits,
                 depth,
                 cancel,
                 graph
               ) do
          {:ok,
           %{
             graph
             | nodes: Map.put(graph.nodes, digest, manifest),
               order: [digest | graph.order],
               visiting: MapSet.delete(graph.visiting, digest)
           }}
        end
    end
  end

  defp load_manifest_children(
         _client,
         %{kind: kind},
         _operation_opts,
         _limits,
         _depth,
         _cancel,
         graph
       )
       when kind in [:image, :artifact],
       do: {:ok, graph}

  defp load_manifest_children(
         client,
         %{kind: :index, manifests: descriptors, reference: reference},
         operation_opts,
         limits,
         depth,
         cancel,
         graph
       ) do
    Enum.reduce_while(descriptors, {:ok, graph}, fn descriptor, {:ok, graph} ->
      child_reference = Reference.pin(reference, descriptor.digest)

      with :ok <- check_cancel(cancel),
           {:ok, child} <-
             Manifest.get(
               client,
               child_reference,
               [expected: descriptor] ++ operation_opts
             ),
           {:ok, graph} <-
             load_manifest_node(
               client,
               child,
               operation_opts,
               limits,
               depth + 1,
               cancel,
               graph
             ) do
        {:cont, {:ok, graph}}
      else
        {:error, %Error{}} = error -> {:halt, error}
      end
    end)
  end

  defp filter_graph(graph, [], _platform_match) do
    digest_map = Map.new(graph.nodes, fn {digest, _manifest} -> {digest, digest} end)
    {:ok, Map.put(graph, :digest_map, digest_map)}
  end

  defp filter_graph(graph, filters, platform_match) do
    state = %{
      source_nodes: graph.nodes,
      nodes: %{},
      order: [],
      digest_map: %{}
    }

    case transform_manifest_node(graph.root_digest, filters, platform_match, state) do
      {:ok, root, state} ->
        {:ok,
         %{
           graph
           | nodes: state.nodes,
             order: Enum.reverse(state.order),
             root_digest: root.descriptor.digest
         }
         |> Map.put(:digest_map, state.digest_map)}

      {:no_match, _state} ->
        Error.result(
          :image_copy,
          :platform_not_found,
          "no manifest matches the requested platform filters",
          digest: graph.root_digest
        )

      {:error, %Error{}} = failure ->
        failure
    end
  end

  defp transform_manifest_node(source_digest, filters, platform_match, state) do
    case Map.fetch(state.digest_map, source_digest) do
      {:ok, target_digest} ->
        {:ok, Map.fetch!(state.nodes, target_digest), state}

      :error ->
        manifest = Map.fetch!(state.source_nodes, source_digest)

        if manifest.kind == :index do
          transform_index_manifest(
            source_digest,
            manifest,
            filters,
            platform_match,
            state
          )
        else
          {:ok, manifest, add_transformed_manifest(state, source_digest, manifest)}
        end
    end
  end

  defp transform_index_manifest(
         source_digest,
         manifest,
         filters,
         platform_match,
         state
       ) do
    documents = manifest.document["manifests"]

    entries =
      manifest.manifests
      |> Enum.zip(documents)

    case transform_index_entries(entries, filters, platform_match, state) do
      {:ok, [], state} ->
        {:no_match, state}

      {:ok, transformed, state} ->
        {descriptors, documents} = transformed |> Enum.reverse() |> Enum.unzip()

        with {:ok, transformed_manifest} <-
               rebuild_index_manifest(manifest, descriptors, documents) do
          state =
            add_transformed_manifest(state, source_digest, transformed_manifest)

          {:ok, transformed_manifest, state}
        end

      {:error, %Error{}} = failure ->
        failure
    end
  end

  defp transform_index_entries(entries, filters, platform_match, state) do
    Enum.reduce_while(entries, {:ok, [], state}, fn
      {descriptor, document}, {:ok, transformed, state} ->
        child = Map.fetch!(state.source_nodes, descriptor.digest)

        if include_index_entry?(descriptor, child, filters, platform_match) do
          case transform_manifest_node(
                 descriptor.digest,
                 filters,
                 platform_match,
                 state
               ) do
            {:ok, transformed_child, state} ->
              {transformed_descriptor, transformed_document} =
                update_child_descriptor(descriptor, document, transformed_child.descriptor)

              {:cont,
               {:ok, [{transformed_descriptor, transformed_document} | transformed], state}}

            {:no_match, state} ->
              {:cont, {:ok, transformed, state}}

            {:error, %Error{}} = failure ->
              {:halt, failure}
          end
        else
          {:cont, {:ok, transformed, state}}
        end
    end)
  end

  defp update_child_descriptor(%{digest: digest} = descriptor, document, %{digest: digest}),
    do: {descriptor, document}

  defp update_child_descriptor(descriptor, document, child) do
    # Inline bytes and download URLs refer to the original child.
    updated = %{
      descriptor
      | media_type: child.media_type,
        digest: child.digest,
        size: child.size,
        data: nil,
        urls: nil
    }

    document =
      document
      |> Map.drop(["data", "urls"])
      |> Map.put("mediaType", child.media_type)
      |> Map.put("digest", child.digest)
      |> Map.put("size", child.size)

    {updated, document}
  end

  defp include_index_entry?(
         %Descriptor{platform: nil},
         %{kind: :index},
         _filters,
         _platform_match
       ),
       do: true

  defp include_index_entry?(
         %Descriptor{platform: nil},
         _child,
         filters,
         _platform_match
       ),
       do: :unassigned in filters

  defp include_index_entry?(descriptor, _child, filters, platform_match) do
    Enum.any?(filters, fn
      :unassigned -> false
      requested -> platform_matches?(descriptor.platform, requested, platform_match)
    end)
  end

  defp platform_matches?(descriptor_platform, requested, :exact) do
    case Platform.from_descriptor(descriptor_platform) do
      {:ok, %Platform{} = actual} ->
        Matcher.config_matches?(actual, requested) and
          (requested.features == [] or
             Enum.sort(requested.features) == Enum.sort(actual.features))

      _invalid ->
        false
    end
  end

  defp platform_matches?(descriptor_platform, requested, :compatible_best) do
    case Platform.from_descriptor(descriptor_platform) do
      {:ok, %Platform{} = actual} -> Compatibility.compatible?(requested, actual)
      _invalid -> false
    end
  end

  defp rebuild_index_manifest(manifest, descriptors, documents) do
    if documents == manifest.document["manifests"] do
      {:ok, manifest}
    else
      document = Map.put(manifest.document, "manifests", documents)
      raw = JSON.encode!(document)

      case Digest.compute_for(raw, manifest.descriptor.digest) do
        {:ok, digest} ->
          {:ok,
           %{
             manifest
             | descriptor: %{
                 manifest.descriptor
                 | digest: digest,
                   size: byte_size(raw)
               },
               document: document,
               manifests: descriptors,
               raw: raw
           }}

        {:error, reason} ->
          Error.result(
            :image_copy,
            :invalid_digest,
            "filtered image index digest could not be computed",
            digest: manifest.descriptor.digest,
            cause: reason
          )
      end
    end
  end

  defp add_transformed_manifest(state, source_digest, manifest) do
    target_digest = manifest.descriptor.digest
    already_present? = Map.has_key?(state.nodes, target_digest)

    %{
      state
      | digest_map: Map.put(state.digest_map, source_digest, target_digest),
        nodes: Map.put_new(state.nodes, target_digest, manifest),
        order:
          if(already_present?,
            do: state.order,
            else: [target_digest | state.order]
          )
    }
  end

  defp copy_blobs(
         client,
         graph,
         target_reference,
         operation_opts,
         concurrency,
         mount?,
         progress,
         cancel
       ) do
    graph.nodes
    |> Map.values()
    |> Enum.flat_map(&manifest_blobs/1)
    |> Enum.uniq_by(& &1.digest)
    |> Task.async_stream(
      fn descriptor ->
        with :ok <- check_cancel(cancel) do
          Blob.copy(
            client,
            graph.source_repository,
            target_reference,
            descriptor,
            [
              mount: mount?,
              progress: progress
            ] ++ operation_opts
          )
        end
      end,
      max_concurrency: concurrency,
      ordered: false,
      timeout: :infinity
    )
    |> Enum.reduce_while(:ok, fn
      {:ok, :ok}, :ok ->
        {:cont, :ok}

      {:ok, {:error, %Error{}} = error}, :ok ->
        {:halt, error}

      {:exit, reason}, :ok ->
        {:halt,
         Error.result(
           :image_copy,
           :copy_task_failed,
           "a concurrent blob copy task failed",
           cause: reason
         )}
    end)
  end

  defp manifest_blobs(%{kind: :image, config: config, layers: layers}),
    do: [config | layers] |> Enum.reject(&is_nil/1)

  defp manifest_blobs(%{kind: :artifact, blobs: blobs}), do: blobs
  defp manifest_blobs(%{kind: :index}), do: []

  defp publish_manifests(
         client,
         graph,
         target_reference,
         operation_opts,
         progress,
         cancel
       ) do
    Enum.reduce_while(graph.order, :ok, fn digest, :ok ->
      manifest = Map.fetch!(graph.nodes, digest)

      reference =
        if digest == graph.root_digest,
          do: target_reference,
          else: Reference.pin(target_reference, digest)

      with :ok <- check_cancel(cancel),
           :ok <-
             notify_progress(
               progress,
               :manifest_started,
               digest,
               reference
             ),
           {:ok, _metadata} <-
             Manifest.put(client, reference, manifest, operation_opts),
           :ok <-
             notify_progress(
               progress,
               :manifest_finished,
               digest,
               reference
             ) do
        {:cont, :ok}
      else
        {:error, %Error{}} = error -> {:halt, error}
      end
    end)
  end

  defp copy_requested_digest_tags(
         _client,
         %{include_digest_tags?: false}
       ),
       do: :ok

  defp copy_requested_digest_tags(
         client,
         %{include_digest_tags?: true} = result
       ) do
    listing_opts = Keyword.put(result.operation_opts, :all, true)

    with {:ok, listing} <-
           Tag.list(client, result.graph.source_repository, listing_opts),
         {:ok, tags} <- collect_items(client, listing),
         digest_tags =
           matching_digest_tags(
             tags,
             result.graph.digest_map
           ),
         :ok <- validate_digest_tag_count(digest_tags, result.limits) do
      Enum.reduce_while(digest_tags, :ok, fn tag, :ok ->
        source_reference = put_reference_tag(result.graph.source_repository, tag)
        target_reference = put_reference_tag(result.target_reference, tag)

        case check_cancel(result.cancel) do
          :ok ->
            case copy_graph(
                   client,
                   source_reference,
                   target_reference,
                   recursive_copy_options(result),
                   nil
                 ) do
              {:ok, _tag_result} -> {:cont, :ok}
              {:error, %Error{}} = failure -> {:halt, failure}
            end

          {:error, %Error{}} = failure ->
            {:halt, failure}
        end
      end)
    end
  end

  defp matching_digest_tags(tags, digest_map) do
    prefixes =
      digest_map
      |> Enum.flat_map(fn
        {digest, digest} -> [String.replace(digest, ":", "-", global: false)]
        {_source_digest, _target_digest} -> []
      end)

    tags
    |> Enum.filter(fn tag ->
      Enum.any?(prefixes, &String.starts_with?(tag, &1))
    end)
    |> Enum.uniq()
  end

  defp validate_digest_tag_count(tags, limits)
       when length(tags) <= limits.max_manifests,
       do: :ok

  defp validate_digest_tag_count(tags, limits) do
    Error.result(
      :image_copy,
      :digest_tag_limit,
      "image copy exceeded the digest-tag limit",
      details: %{actual: length(tags), limit: limits.max_manifests}
    )
  end

  defp put_reference_tag(%Reference{} = reference, tag),
    do: %{reference | tag: tag, digest: nil}

  defp copy_requested_referrers(
         _client,
         %{include_referrers?: false}
       ),
       do: :ok

  defp copy_requested_referrers(client, %{include_referrers?: true} = result) do
    state = %{
      seen: MapSet.new(Map.keys(result.graph.digest_map)),
      count: 0
    }

    case copy_referrers_from_graph(client, result, state, result) do
      {:ok, _state} -> :ok
      {:error, %Error{}} = failure -> failure
    end
  end

  defp copy_referrers_from_graph(client, result, state, root_result) do
    state = %{
      state
      | seen:
          MapSet.union(
            state.seen,
            MapSet.new(Map.keys(result.graph.digest_map))
          )
    }

    Enum.reduce_while(result.graph.digest_map, {:ok, state}, fn
      {source_digest, target_digest}, {:ok, state}
      when source_digest == target_digest ->
        case copy_subject_referrers(
               client,
               result,
               source_digest,
               state,
               root_result
             ) do
          {:ok, state} -> {:cont, {:ok, state}}
          {:error, %Error{}} = failure -> {:halt, failure}
        end

      {source_digest, _target_digest}, {:ok, state} ->
        case notify_progress(
               root_result.progress,
               :referrers_skipped_after_platform_filter,
               source_digest,
               result.target_reference
             ) do
          :ok -> {:cont, {:ok, state}}
          {:error, %Error{}} = failure -> {:halt, failure}
        end
    end)
  end

  defp copy_subject_referrers(
         client,
         result,
         subject_digest,
         state,
         root_result
       ) do
    subject_reference = Reference.pin(result.graph.source_repository, subject_digest)

    listing_opts =
      result.operation_opts
      |> Keyword.merge(root_result.referrer_options)
      |> Keyword.put(:all, true)

    with :ok <- check_cancel(root_result.cancel),
         {:ok, listing} <- Referrer.list(client, subject_reference, listing_opts),
         {:ok, descriptors} <- collect_items(client, listing) do
      Enum.reduce_while(descriptors, {:ok, state}, fn descriptor, {:ok, state} ->
        case copy_referrer_descriptor(
               client,
               result,
               descriptor,
               state,
               root_result
             ) do
          {:ok, state} -> {:cont, {:ok, state}}
          {:error, %Error{}} = failure -> {:halt, failure}
        end
      end)
    end
  end

  defp collect_items(_client, items) when is_list(items), do: {:ok, items}

  defp collect_items(client, %Page{} = page),
    do: collect_pages(client, page, page.items)

  defp collect_pages(client, page, items) do
    case Page.next(client, page) do
      {:ok, next_page} ->
        collect_pages(
          client,
          next_page,
          items ++ next_page.items
        )

      :done ->
        {:ok, items}

      {:error, %Error{}} = failure ->
        failure
    end
  end

  defp copy_referrer_descriptor(
         client,
         result,
         descriptor,
         state,
         root_result
       ) do
    cond do
      MapSet.member?(state.seen, descriptor.digest) ->
        {:ok, state}

      state.count >= root_result.limits.max_manifests ->
        Error.result(
          :image_copy,
          :referrer_limit,
          "image copy exceeded the recursive referrer limit",
          digest: descriptor.digest,
          details: %{limit: root_result.limits.max_manifests}
        )

      true ->
        state = %{
          state
          | seen: MapSet.put(state.seen, descriptor.digest),
            count: state.count + 1
        }

        source_reference =
          Reference.pin(result.graph.source_repository, descriptor.digest)

        target_reference =
          Reference.pin(result.target_reference, descriptor.digest)

        with :ok <- check_cancel(root_result.cancel),
             {:ok, nested_result} <-
               copy_graph(
                 client,
                 source_reference,
                 target_reference,
                 recursive_copy_options(root_result),
                 descriptor
               ),
             {:ok, state} <-
               copy_referrers_from_graph(
                 client,
                 nested_result,
                 state,
                 root_result
               ) do
          {:ok, state}
        end
    end
  end

  defp recursive_copy_options(result) do
    [
      concurrency: result.concurrency,
      mount: result.mount?,
      progress: result.progress,
      platforms: [],
      platform_match: result.platform_match,
      include_referrers: false,
      cancel: result.cancel
    ] ++ result.operation_opts
  end

  defp check_cancel(nil), do: :ok

  defp check_cancel(cancel) do
    if cancel.() do
      Error.result(
        :image_copy,
        :cancelled,
        "image copy was cancelled"
      )
    else
      :ok
    end
  rescue
    cause ->
      Error.result(
        :image_copy,
        :cancel_callback_failed,
        "image copy cancellation callback failed",
        cause: cause
      )
  catch
    kind, cause ->
      Error.result(
        :image_copy,
        :cancel_callback_failed,
        "image copy cancellation callback failed",
        cause: {kind, cause}
      )
  end

  defp notify_progress(nil, _event, _digest, _reference), do: :ok

  defp notify_progress(progress, event, digest, reference) do
    progress.(%{
      operation: :image_copy,
      event: event,
      digest: digest,
      reference: reference
    })

    :ok
  rescue
    cause ->
      Error.result(
        :image_copy,
        :progress_callback_failed,
        "image copy progress callback failed",
        cause: cause
      )
  catch
    kind, cause ->
      Error.result(
        :image_copy,
        :progress_callback_failed,
        "image copy progress callback failed",
        cause: {kind, cause}
      )
  end
end
