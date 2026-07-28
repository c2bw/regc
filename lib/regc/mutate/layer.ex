defmodule Regc.Mutate.Layer do
  @moduledoc """
  Cross-document layer removal and rebasing.

  These functions keep image-manifest layers, config `rootfs.diff_ids`, and
  non-empty history entries aligned. Rebasing verifies that the declared old
  base is an exact prefix of the image before replacing it.
  """

  alias Regc.Mutate
  alias Regc.Mutate.{Image, Result}
  alias Regc.Oci.{Descriptor, Digest, MediaType}

  @rebase_options [:base_name, :base_digest]

  @doc """
  Removes a zero-based layer and its corresponding diff ID/history entry.
  """
  @spec remove(Image.t(), non_neg_integer()) ::
          {:ok, Image.t()} | {:error, Regc.Error.t()}
  def remove(%Image{} = mutation, index)
      when is_integer(index) and index >= 0 do
    with {:ok, parts} <- image_parts(mutation, :layer_remove, false),
         {:ok, updated, removed} <- remove_layer(parts, index) do
      Mutate.update_image(
        mutation,
        updated.manifest,
        updated.config,
        :layer_remove,
        %{index: index, digest: removed.digest}
      )
    end
  end

  def remove(%Image{}, _index) do
    Mutate.error(
      :layer_remove,
      :invalid_option,
      "layer index must be a non-negative integer"
    )
  end

  @doc """
  Removes every non-empty history layer whose `created_by` value matches a
  regular expression.
  """
  @spec remove_by_created_by(Image.t(), Regex.t()) ::
          {:ok, Image.t()} | {:error, Regc.Error.t()}
  def remove_by_created_by(%Image{} = mutation, %Regex{} = expression) do
    with {:ok, parts} <- image_parts(mutation, :layer_remove, true),
         indexes when indexes != [] <-
           matching_history_indexes(parts.history, expression),
         {:ok, updated, removed} <-
           remove_layers(parts, Enum.reverse(indexes)) do
      Mutate.update_image(
        mutation,
        updated.manifest,
        updated.config,
        :layer_remove,
        %{
          indexes: indexes,
          digests: Enum.map(removed, & &1.digest),
          created_by: Regex.source(expression)
        }
      )
    else
      [] ->
        Mutate.error(
          :layer_remove,
          :layer_not_found,
          "no layer history entry matches the expression",
          details: %{created_by: Regex.source(expression)}
        )

      {:error, %Regc.Error{}} = failure ->
        failure
    end
  end

  def remove_by_created_by(%Image{}, _expression) do
    Mutate.error(
      :layer_remove,
      :invalid_option,
      "created_by matcher must be a Regex"
    )
  end

  @doc """
  Replaces an exact old-base prefix with a new image base.

  `old_base` and `new_base` may be mutation states or finalized mutation
  results and must include exact config bodies. The operation verifies layer
  descriptors, diff IDs, and full history prefixes before changing the image.

  If the image already contains
  `org.opencontainers.image.base.digest`, it is updated to the new base
  manifest digest. `:base_name` and `:base_digest` may explicitly set both OCI
  base annotations.
  """
  @spec rebase(Image.t(), Image.t() | Result.t(), Image.t() | Result.t(), keyword()) ::
          {:ok, Image.t()} | {:error, Regc.Error.t()}
  def rebase(mutation, old_base, new_base, opts \\ [])

  def rebase(%Image{} = mutation, old_base, new_base, opts)
      when is_list(opts) do
    if Keyword.keyword?(opts) do
      {rebase_opts, unknown_opts} = Keyword.split(opts, @rebase_options)

      with :ok <- reject_unknown_options(unknown_opts),
           {:ok, current} <- image_parts(mutation, :layer_rebase, true),
           {:ok, old} <- base_parts(old_base, :old),
           {:ok, new} <- base_parts(new_base, :new),
           :ok <- validate_rebase_options(rebase_opts),
           :ok <-
             validate_rebase_annotations(
               current.manifest,
               rebase_opts
             ),
           :ok <- validate_base_prefix(current, old),
           {:ok, manifest, config} <-
             replace_base(
               current,
               old,
               new,
               rebase_opts
             ) do
        Mutate.update_image(
          mutation,
          manifest,
          config,
          :layer_rebase,
          %{
            old_layers: length(old.layers),
            new_layers: length(new.layers),
            old_base: old.descriptor.digest,
            new_base: new.descriptor.digest
          }
        )
      end
    else
      invalid_rebase_options()
    end
  end

  def rebase(%Image{}, _old_base, _new_base, _opts),
    do: invalid_rebase_options()

  defp image_parts(%Image{kind: :image} = mutation, operation, require_history?) do
    with {:ok, config} <- Mutate.require_config(mutation, operation),
         layers when is_list(layers) <- mutation.manifest["layers"],
         %{"type" => "layers", "diff_ids" => diff_ids} = rootfs
         when is_list(diff_ids) <- config["rootfs"],
         history when is_list(history) <- config["history"] || [],
         :ok <-
           validate_image_alignment(
             layers,
             diff_ids,
             history,
             Map.has_key?(config, "history"),
             require_history?,
             operation
           ),
         {:ok, descriptors} <- normalize_descriptors(layers, operation) do
      {:ok,
       %{
         manifest: mutation.manifest,
         config: config,
         layers: layers,
         descriptors: descriptors,
         diff_ids: diff_ids,
         rootfs: rootfs,
         history: history,
         history_present?: Map.has_key?(config, "history"),
         descriptor: mutation.manifest_descriptor
       }}
    else
      {:error, %Regc.Error{}} = failure ->
        failure

      _invalid ->
        Mutate.error(
          operation,
          :invalid_image,
          "layer mutation requires an image manifest and aligned config"
        )
    end
  end

  defp image_parts(%Image{}, operation, _require_history?) do
    Mutate.error(
      operation,
      :invalid_image,
      "layer mutation requires an image manifest"
    )
  end

  defp base_parts(%Image{} = base, which) do
    with {:ok, parts} <- image_parts(base, :layer_rebase, true) do
      {:ok, Map.put(parts, :which, which)}
    end
  end

  defp base_parts(%Result{kind: :image, config: config} = base, which)
       when is_map(config) do
    state = %Image{
      kind: :image,
      manifest: base.manifest,
      config: config,
      manifest_raw: base.manifest_raw,
      config_raw: base.config_raw,
      manifest_descriptor: base.manifest_descriptor,
      config_descriptor: base.config_descriptor,
      original_manifest: base.manifest,
      original_config: config,
      original_manifest_raw: base.manifest_raw,
      original_config_raw: base.config_raw
    }

    base_parts(state, which)
  end

  defp base_parts(_base, which) do
    Mutate.error(
      :layer_rebase,
      :invalid_base,
      "#{which} base must be an image mutation state or result with config data"
    )
  end

  defp validate_image_alignment(
         layers,
         diff_ids,
         history,
         history_present?,
         require_history?,
         operation
       ) do
    non_empty_history = Enum.count(history, &(&1["empty_layer"] != true))

    cond do
      length(layers) != length(diff_ids) ->
        Mutate.error(
          operation,
          :layer_count_mismatch,
          "manifest layers and config diff IDs do not correspond",
          details: %{
            layers: length(layers),
            diff_ids: length(diff_ids)
          }
        )

      require_history? and not history_present? and layers != [] ->
        Mutate.error(
          operation,
          :history_required,
          "layer mutation requires history for every non-empty layer"
        )

      history_present? and non_empty_history != length(layers) ->
        Mutate.error(
          operation,
          :history_mismatch,
          "non-empty config history entries do not correspond to layers",
          details: %{
            layers: length(layers),
            history_layers: non_empty_history
          }
        )

      true ->
        :ok
    end
  end

  defp normalize_descriptors(documents, operation) do
    Enum.reduce_while(documents, {:ok, []}, fn document, {:ok, descriptors} ->
      case Descriptor.from_map(document, max_data_bytes: :infinity) do
        {:ok, descriptor} ->
          {:cont, {:ok, descriptors ++ [descriptor]}}

        {:error, reason} ->
          {:halt,
           Mutate.error(
             operation,
             :invalid_descriptor,
             "layer descriptor is invalid",
             cause: reason
           )}
      end
    end)
  end

  defp remove_layer(parts, index) when index < length(parts.layers) do
    removed = Enum.at(parts.descriptors, index)
    layers = List.delete_at(parts.layers, index)
    diff_ids = List.delete_at(parts.diff_ids, index)

    with {:ok, history} <-
           remove_history_layer(
             parts.history,
             parts.history_present?,
             index
           ) do
      manifest = Map.put(parts.manifest, "layers", layers)

      config =
        parts.config
        |> put_in(["rootfs", "diff_ids"], diff_ids)
        |> put_history(parts.history_present?, history)

      {:ok, %{parts | manifest: manifest, config: config}, removed}
    end
  end

  defp remove_layer(_parts, index) do
    Mutate.error(
      :layer_remove,
      :layer_not_found,
      "layer index is outside the image",
      details: %{index: index}
    )
  end

  defp remove_layers(parts, indexes) do
    Enum.reduce_while(indexes, {:ok, parts, []}, fn index, {:ok, current, removed} ->
      case remove_layer(current, index) do
        {:ok, updated, descriptor} ->
          updated =
            %{updated | layers: updated.manifest["layers"]}
            |> Map.put(:descriptors, List.delete_at(current.descriptors, index))
            |> Map.put(:diff_ids, get_in(updated.config, ["rootfs", "diff_ids"]))
            |> Map.put(:history, updated.config["history"] || [])

          {:cont, {:ok, updated, [descriptor | removed]}}

        {:error, %Regc.Error{}} = failure ->
          {:halt, failure}
      end
    end)
  end

  defp remove_history_layer(history, false, _index), do: {:ok, history}

  defp remove_history_layer(history, true, layer_index) do
    case history_index(history, layer_index) do
      nil ->
        Mutate.error(
          :layer_remove,
          :history_mismatch,
          "config history does not contain the selected layer"
        )

      index ->
        {:ok, List.delete_at(history, index)}
    end
  end

  defp history_index(history, layer_index) do
    history
    |> Enum.with_index()
    |> Enum.reduce_while(0, fn {entry, history_index}, current_layer ->
      if entry["empty_layer"] == true do
        {:cont, current_layer}
      else
        if current_layer == layer_index,
          do: {:halt, {:found, history_index}},
          else: {:cont, current_layer + 1}
      end
    end)
    |> case do
      {:found, index} -> index
      _missing -> nil
    end
  end

  defp matching_history_indexes(history, expression) do
    history
    |> Enum.reduce({0, []}, fn entry, {layer_index, matches} ->
      if entry["empty_layer"] == true do
        {layer_index, matches}
      else
        created_by = entry["created_by"] || ""

        matches =
          if Regex.match?(expression, created_by),
            do: matches ++ [layer_index],
            else: matches

        {layer_index + 1, matches}
      end
    end)
    |> elem(1)
  end

  defp validate_base_prefix(current, old) do
    cond do
      length(old.descriptors) > length(current.descriptors) ->
        rebase_mismatch(
          "old base has more layers than the image",
          %{base_layers: length(old.descriptors), image_layers: length(current.descriptors)}
        )

      not descriptor_prefix?(current.descriptors, old.descriptors) ->
        rebase_mismatch("old base layer descriptors do not match the image")

      not List.starts_with?(current.diff_ids, old.diff_ids) ->
        rebase_mismatch("old base diff IDs do not match the image")

      not List.starts_with?(current.history, old.history) ->
        rebase_mismatch("old base history does not match the image")

      true ->
        :ok
    end
  end

  defp descriptor_prefix?(current, old) do
    current
    |> Enum.take(length(old))
    |> Enum.zip(old)
    |> Enum.all?(fn {left, right} ->
      left.size == right.size and Digest.equal?(left.digest, right.digest)
    end)
  end

  defp replace_base(current, old, new, opts) do
    layers =
      new.layers ++
        Enum.drop(current.layers, length(old.layers))

    diff_ids =
      new.diff_ids ++
        Enum.drop(current.diff_ids, length(old.diff_ids))

    history =
      new.history ++
        Enum.drop(current.history, length(old.history))

    manifest =
      current.manifest
      |> Map.put("layers", layers)
      |> update_base_annotations(new.descriptor, opts)

    config =
      current.config
      |> put_in(["rootfs", "diff_ids"], diff_ids)
      |> Map.put("history", history)

    {:ok, manifest, config}
  end

  defp update_base_annotations(manifest, new_descriptor, opts) do
    if MediaType.oci_manifest_document?(manifest["mediaType"]) do
      update_oci_base_annotations(manifest, new_descriptor, opts)
    else
      manifest
    end
  end

  defp update_oci_base_annotations(manifest, new_descriptor, opts) do
    annotations = manifest["annotations"] || %{}
    configured_name = Keyword.get(opts, :base_name)
    configured_digest = Keyword.get(opts, :base_digest)
    has_base_digest? = Map.has_key?(annotations, "org.opencontainers.image.base.digest")

    annotations =
      if has_base_digest? or is_binary(configured_name) or is_binary(configured_digest) do
        annotations
        |> Map.put(
          "org.opencontainers.image.base.digest",
          configured_digest || new_descriptor.digest
        )
        |> put_optional_annotation(
          "org.opencontainers.image.base.name",
          configured_name
        )
      else
        annotations
      end

    if annotations == %{},
      do: Map.delete(manifest, "annotations"),
      else: Map.put(manifest, "annotations", annotations)
  end

  defp validate_rebase_annotations(manifest, opts) do
    configured? =
      is_binary(Keyword.get(opts, :base_name)) or
        is_binary(Keyword.get(opts, :base_digest))

    if configured? and
         not MediaType.oci_manifest_document?(manifest["mediaType"]) do
      Mutate.error(
        :layer_rebase,
        :unsupported_media_type,
        "base annotations require an OCI manifest media type"
      )
    else
      :ok
    end
  end

  defp put_optional_annotation(annotations, _name, nil), do: annotations
  defp put_optional_annotation(annotations, name, value), do: Map.put(annotations, name, value)

  defp put_history(config, false, _history), do: config
  defp put_history(config, true, history), do: Map.put(config, "history", history)

  defp validate_rebase_options(opts) do
    base_name = Keyword.get(opts, :base_name)
    base_digest = Keyword.get(opts, :base_digest)

    cond do
      not is_nil(base_name) and (not is_binary(base_name) or base_name == "") ->
        invalid_rebase_options()

      not is_nil(base_digest) and not valid_digest?(base_digest) ->
        invalid_rebase_options()

      true ->
        :ok
    end
  end

  defp valid_digest?(digest) when is_binary(digest),
    do: match?({:ok, _algorithm, _encoded}, Digest.parse(digest))

  defp valid_digest?(_digest), do: false

  defp reject_unknown_options([]), do: :ok

  defp reject_unknown_options(options) do
    Mutate.error(
      :layer_rebase,
      :invalid_option,
      "rebase option is not supported",
      cause: {:invalid_option, options |> Keyword.keys() |> hd()}
    )
  end

  defp invalid_rebase_options do
    Mutate.error(
      :layer_rebase,
      :invalid_option,
      "rebase options require an optional base_name string and valid base_digest"
    )
  end

  defp rebase_mismatch(message, details \\ %{}) do
    Mutate.error(
      :layer_rebase,
      :base_mismatch,
      message,
      details: details
    )
  end
end
