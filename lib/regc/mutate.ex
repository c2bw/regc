defmodule Regc.Mutate do
  @moduledoc """
  Pure, immutable mutation of OCI/Docker manifest and image-config documents.

  Mutation is deliberately separate from registry persistence:

      with {:ok, mutation} <- Regc.Mutate.new(manifest, config_bytes),
           {:ok, mutation} <-
             Regc.Mutate.Config.put_label(
               mutation,
               "org.example.release",
               "stable"
             ),
           {:ok, result} <- Regc.Mutate.finalize(mutation) do
        # Upload result.config_raw, then publish result.manifest_raw.
        {:ok, result}
      end

  `new/3` verifies exact input bytes against their descriptors. `finalize/2`
  validates the transformed documents, updates the config descriptor in the
  manifest, and computes publishable manifest/config descriptors. No network
  or filesystem write occurs.
  """

  alias Regc.Error
  alias Regc.Mutate.{Image, Result}

  alias Regc.Oci.{
    Descriptor,
    Digest,
    Manifest,
    Options,
    Reference
  }

  alias Regc.Oci.Image.Config
  alias Regc.Oci.Manifest.Decoder
  alias Regc.Oci.Transport.Response

  @new_options [:media_type, :manifest_descriptor, :config_media_type]
  @finalize_options [:digest_algorithm]
  @digest_algorithms [:sha256, :sha384, :sha512]

  @doc """
  Builds verified mutation state from a manifest and optional config body.

  `manifest` accepts a decoded `Regc.Oci.Manifest`, exact JSON bytes, or a
  document map. For an image, `config` should be the exact config blob bytes
  whenever config or layer fields will be changed.

  Raw manifest bytes require `:media_type` when the document does not declare
  one. A caller-supplied `:manifest_descriptor` is strictly verified.
  """
  @spec new(Manifest.t() | binary() | map(), binary() | map() | Config.t() | nil, keyword()) ::
          {:ok, Image.t()} | {:error, Error.t()}
  def new(manifest, config \\ nil, opts \\ [])

  def new(manifest, config, opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      {new_opts, unknown_opts} = Keyword.split(opts, @new_options)

      with :ok <- reject_unknown_options(unknown_opts, :new),
           {:ok, normalized_manifest} <-
             normalize_manifest(manifest, new_opts),
           {:ok, normalized_config} <-
             normalize_config(
               config,
               normalized_manifest,
               new_opts
             ) do
        {:ok,
         %Image{
           kind: normalized_manifest.kind,
           manifest: normalized_manifest.document,
           config: normalized_config.document,
           manifest_raw: normalized_manifest.raw,
           config_raw: normalized_config.raw,
           manifest_descriptor: normalized_manifest.descriptor,
           config_descriptor: normalized_config.descriptor,
           original_manifest: normalized_manifest.document,
           original_config: normalized_config.document,
           original_manifest_raw: normalized_manifest.raw,
           original_config_raw: normalized_config.raw
         }}
      end
    else
      invalid_options(:new)
    end
  end

  def new(_manifest, _config, _opts), do: invalid_options(:new)

  @doc """
  Produces validated bytes and descriptors after one or more transformations.

  `:digest_algorithm` may be `:sha256`, `:sha384`, or `:sha512`. It applies to
  materialized manifest and config bytes; referenced layer and child-manifest
  digests remain unchanged because their bytes are not part of mutation state.
  """
  @spec finalize(Image.t(), keyword()) :: {:ok, Result.t()} | {:error, Error.t()}
  def finalize(mutation, opts \\ [])

  def finalize(%Image{} = mutation, opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      {finalize_opts, unknown_opts} = Keyword.split(opts, @finalize_options)
      configured_algorithm = Keyword.get(finalize_opts, :digest_algorithm)

      with :ok <- reject_unknown_options(unknown_opts, :finalize),
           :ok <- validate_digest_algorithm(configured_algorithm),
           {:ok, config_result} <-
             finalize_config(mutation, configured_algorithm),
           manifest_document <-
             put_final_config_descriptor(
               mutation.manifest,
               config_result.descriptor
             ),
           {:ok, manifest_result} <-
             finalize_manifest(
               mutation,
               manifest_document,
               configured_algorithm
             ),
           {:ok, added_layers, removed_layers} <-
             layer_changes(
               mutation.original_manifest,
               manifest_document
             ) do
        digest_change =
          digest_algorithm_change(
            mutation,
            manifest_result.descriptor,
            config_result.descriptor,
            configured_algorithm
          )

        changes =
          if is_nil(digest_change),
            do: mutation.changes,
            else: mutation.changes ++ [digest_change]

        changed? =
          manifest_result.raw != mutation.original_manifest_raw or
            config_result.raw != mutation.original_config_raw or
            manifest_result.descriptor != mutation.manifest_descriptor or
            config_result.descriptor != mutation.config_descriptor

        {:ok,
         %Result{
           kind: manifest_result.kind,
           manifest: manifest_document,
           config: config_result.document,
           manifest_raw: manifest_result.raw,
           config_raw: config_result.raw,
           manifest_descriptor: manifest_result.descriptor,
           config_descriptor: config_result.descriptor,
           changed?: changed?,
           changes: changes,
           added_layers: added_layers,
           removed_layers: removed_layers
         }}
      end
    else
      invalid_options(:finalize)
    end
  end

  def finalize(%Image{}, _opts), do: invalid_options(:finalize)

  def finalize(_mutation, _opts) do
    error(
      :mutate_finalize,
      :invalid_mutation,
      "finalize requires mutation state returned by Regc.Mutate.new/3"
    )
  end

  @doc false
  @spec update_manifest(Image.t(), map(), atom(), map()) :: {:ok, Image.t()}
  def update_manifest(%Image{} = mutation, document, operation, details \\ %{})
      when is_map(document) and is_atom(operation) and is_map(details) do
    if document == mutation.manifest do
      {:ok, mutation}
    else
      {:ok,
       %{
         mutation
         | manifest: document,
           manifest_changed?: true,
           changes: mutation.changes ++ [change(operation, details)]
       }}
    end
  end

  @doc false
  @spec update_config(Image.t(), map(), atom(), map()) :: {:ok, Image.t()}
  def update_config(%Image{} = mutation, document, operation, details \\ %{})
      when is_map(document) and is_atom(operation) and is_map(details) do
    if document == mutation.config do
      {:ok, mutation}
    else
      {:ok,
       %{
         mutation
         | config: document,
           config_changed?: true,
           changes: mutation.changes ++ [change(operation, details)]
       }}
    end
  end

  @doc false
  @spec update_image(Image.t(), map(), map(), atom(), map()) :: {:ok, Image.t()}
  def update_image(
        %Image{} = mutation,
        manifest,
        config,
        operation,
        details \\ %{}
      )
      when is_map(manifest) and is_map(config) and is_atom(operation) and
             is_map(details) do
    if manifest == mutation.manifest and config == mutation.config do
      {:ok, mutation}
    else
      {:ok,
       %{
         mutation
         | manifest: manifest,
           config: config,
           manifest_changed?: manifest != mutation.manifest or mutation.manifest_changed?,
           config_changed?: config != mutation.config or mutation.config_changed?,
           changes: mutation.changes ++ [change(operation, details)]
       }}
    end
  end

  @doc false
  @spec require_config(Image.t(), atom()) :: {:ok, map()} | {:error, Error.t()}
  def require_config(%Image{kind: :image, config: config}, _operation) when is_map(config),
    do: {:ok, config}

  def require_config(%Image{}, operation) do
    error(
      operation,
      :config_required,
      "mutation requires the exact image config body"
    )
  end

  @doc false
  @spec error(atom(), atom(), String.t(), keyword()) :: {:error, Error.t()}
  def error(operation, code, message, opts \\ []) do
    Error.result(
      :mutate,
      code,
      message,
      Keyword.put(opts, :operation, operation)
    )
  end

  defp normalize_manifest(%Manifest{} = manifest, opts) do
    configured_media_type = Keyword.get(opts, :media_type)
    configured_descriptor = Keyword.get(opts, :manifest_descriptor)

    cond do
      not is_nil(configured_media_type) and
          configured_media_type != manifest.descriptor.media_type ->
        error(
          :mutate_new,
          :media_type_mismatch,
          "configured manifest media type does not match the decoded manifest"
        )

      not is_nil(configured_descriptor) ->
        with {:ok, descriptor} <- normalize_descriptor(configured_descriptor, :manifest),
             :ok <- descriptors_equal(descriptor, manifest.descriptor, :manifest),
             :ok <- verify_bytes(manifest.raw, descriptor, :manifest),
             {:ok, decoded} <-
               decode_manifest(
                 manifest.raw,
                 descriptor.media_type,
                 descriptor
               ) do
          {:ok,
           %{
             kind: decoded.kind,
             document: decoded.document,
             raw: manifest.raw,
             descriptor: descriptor
           }}
        end

      true ->
        with :ok <- verify_bytes(manifest.raw, manifest.descriptor, :manifest),
             {:ok, decoded} <-
               decode_manifest(
                 manifest.raw,
                 manifest.descriptor.media_type,
                 manifest.descriptor
               ) do
          {:ok,
           %{
             kind: decoded.kind,
             document: decoded.document,
             raw: manifest.raw,
             descriptor: manifest.descriptor
           }}
        end
    end
  end

  defp normalize_manifest(manifest, opts) when is_binary(manifest) or is_map(manifest) do
    with {:ok, raw, document} <- manifest_document(manifest),
         {:ok, media_type} <-
           manifest_media_type(document, Keyword.get(opts, :media_type)),
         {:ok, descriptor} <-
           initial_manifest_descriptor(
             Keyword.get(opts, :manifest_descriptor),
             raw,
             media_type
           ),
         :ok <- verify_bytes(raw, descriptor, :manifest),
         {:ok, decoded} <- decode_manifest(raw, media_type, descriptor) do
      {:ok,
       %{
         kind: decoded.kind,
         document: decoded.document,
         raw: raw,
         descriptor: descriptor
       }}
    end
  end

  defp normalize_manifest(_manifest, _opts) do
    error(
      :mutate_new,
      :invalid_manifest,
      "manifest must be decoded manifest data, exact JSON bytes, or a map"
    )
  end

  defp normalize_config(nil, normalized_manifest, _opts) do
    with {:ok, descriptor} <-
           manifest_config_descriptor(
             normalized_manifest.kind,
             normalized_manifest.document
           ) do
      {:ok, %{document: nil, raw: nil, descriptor: descriptor}}
    end
  end

  defp normalize_config(config, %{kind: :image} = normalized_manifest, opts) do
    with {:ok, raw} <- config_bytes(config),
         {:ok, descriptor} <-
           manifest_config_descriptor(
             normalized_manifest.kind,
             normalized_manifest.document
           ),
         :ok <-
           validate_configured_media_type(
             descriptor,
             Keyword.get(opts, :config_media_type)
           ),
         :ok <- verify_bytes(raw, descriptor, :config),
         {:ok, decoded_config} <-
           decode_config(raw, descriptor.media_type),
         :ok <-
           validate_layer_count(
             normalized_manifest.document,
             decoded_config.raw
           ) do
      {:ok,
       %{
         document: decoded_config.raw,
         raw: raw,
         descriptor: descriptor
       }}
    end
  end

  defp normalize_config(_config, _normalized_manifest, _opts) do
    error(
      :mutate_new,
      :config_not_allowed,
      "config data is accepted only for image manifests"
    )
  end

  defp manifest_document(raw) when is_binary(raw) do
    case JSON.decode(raw) do
      {:ok, document} when is_map(document) -> {:ok, raw, document}
      {:ok, _other} -> invalid_json(:manifest, :not_an_object)
      {:error, reason} -> invalid_json(:manifest, reason)
    end
  end

  defp manifest_document(document) when is_map(document) do
    with {:ok, raw} <- encode_json(document, :manifest) do
      {:ok, raw, document}
    end
  end

  defp config_bytes(raw) when is_binary(raw), do: {:ok, raw}

  defp config_bytes(%Config{raw: document}), do: encode_json(document, :config)
  defp config_bytes(document) when is_map(document), do: encode_json(document, :config)

  defp config_bytes(_config) do
    error(
      :mutate_new,
      :invalid_config,
      "config must be exact JSON bytes, a decoded config, or a map"
    )
  end

  defp encode_json(document, kind) do
    try do
      {:ok, JSON.encode!(document)}
    rescue
      cause ->
        error(
          :mutate_encode,
          :"invalid_#{kind}",
          "#{kind} document could not be encoded",
          cause: cause
        )
    end
  end

  defp invalid_json(kind, reason) do
    error(
      :mutate_new,
      :"invalid_#{kind}",
      "#{kind} contains invalid JSON",
      cause: reason
    )
  end

  defp manifest_media_type(document, configured) do
    declared = document["mediaType"]

    cond do
      is_binary(configured) and is_binary(declared) and configured != declared ->
        error(
          :mutate_new,
          :media_type_mismatch,
          "configured and declared manifest media types disagree"
        )

      is_binary(configured) ->
        {:ok, configured}

      is_binary(declared) ->
        {:ok, declared}

      true ->
        error(
          :mutate_new,
          :unsupported_media_type,
          "manifest media type is required"
        )
    end
  end

  defp initial_manifest_descriptor(nil, raw, media_type) do
    {:ok,
     %Descriptor{
       media_type: media_type,
       digest: Digest.compute(raw),
       size: byte_size(raw)
     }}
  end

  defp initial_manifest_descriptor(descriptor, _raw, media_type) do
    with {:ok, descriptor} <- normalize_descriptor(descriptor, :manifest) do
      if descriptor.media_type == media_type do
        {:ok, descriptor}
      else
        error(
          :mutate_new,
          :media_type_mismatch,
          "manifest descriptor media type does not match the document"
        )
      end
    end
  end

  defp manifest_config_descriptor(:image, %{"config" => descriptor}) do
    normalize_descriptor(descriptor, :config)
  end

  defp manifest_config_descriptor(:image, _document) do
    error(
      :mutate_new,
      :invalid_manifest,
      "image manifest does not contain a config descriptor"
    )
  end

  defp manifest_config_descriptor(_kind, _document), do: {:ok, nil}

  defp normalize_descriptor(%Descriptor{} = descriptor, _kind), do: {:ok, descriptor}

  defp normalize_descriptor(document, kind) when is_map(document) do
    case Descriptor.from_map(document, max_data_bytes: :infinity) do
      {:ok, descriptor} ->
        {:ok, descriptor}

      {:error, reason} ->
        error(
          :mutate_new,
          :invalid_descriptor,
          "#{kind} descriptor is invalid",
          cause: reason
        )
    end
  end

  defp normalize_descriptor(_descriptor, kind) do
    error(
      :mutate_new,
      :invalid_descriptor,
      "#{kind} descriptor is invalid"
    )
  end

  defp descriptors_equal(left, right, kind) do
    if left.media_type == right.media_type and
         left.size == right.size and
         Digest.equal?(left.digest, right.digest) do
      :ok
    else
      error(
        :mutate_new,
        :descriptor_mismatch,
        "#{kind} descriptor does not match the decoded input"
      )
    end
  end

  defp verify_bytes(bytes, %Descriptor{} = descriptor, kind) do
    cond do
      byte_size(bytes) != descriptor.size ->
        error(
          :mutate_verify,
          :size_mismatch,
          "#{kind} bytes do not match their descriptor size",
          digest: descriptor.digest,
          details: %{
            actual: byte_size(bytes),
            expected: descriptor.size
          }
        )

      true ->
        case Digest.compute_for(bytes, descriptor.digest) do
          {:ok, actual} ->
            if Digest.equal?(actual, descriptor.digest) do
              :ok
            else
              error(
                :mutate_verify,
                :digest_mismatch,
                "#{kind} bytes do not match their descriptor digest",
                digest: descriptor.digest,
                details: %{actual: actual, expected: descriptor.digest}
              )
            end

          {:error, reason} ->
            error(
              :mutate_verify,
              :invalid_digest,
              "#{kind} descriptor digest is invalid",
              digest: descriptor.digest,
              cause: reason
            )
        end
    end
  end

  defp decode_manifest(raw, media_type, descriptor) do
    max_bytes = max(byte_size(raw), 1)

    with {:ok, options} <-
           Options.parse(
             max_manifest_bytes: max_bytes,
             max_config_bytes: max_bytes
           ),
         {:ok, decoded} <-
           Decoder.decode(
             %Response{
               status: 200,
               headers: %{"content-type" => media_type},
               body: raw
             },
             mutation_reference(),
             descriptor,
             options,
             max_bytes
           ) do
      {:ok, decoded}
    else
      {:error, %Regc.Oci.Error{} = error} ->
        {:error, Error.from_oci(error, operation: :mutate)}
    end
  end

  defp decode_config(raw, media_type) do
    case Config.decode(raw, mutation_reference(), media_type) do
      {:ok, config} -> {:ok, config}
      {:error, %Regc.Oci.Error{} = error} -> {:error, Error.from_oci(error, operation: :mutate)}
    end
  end

  defp mutation_reference do
    %Reference{
      scheme: "https",
      registry: "mutate.invalid",
      repository: "regc/input",
      tag: "input",
      original: "mutate.invalid/regc/input:input"
    }
  end

  defp validate_configured_media_type(_descriptor, nil), do: :ok

  defp validate_configured_media_type(descriptor, media_type)
       when is_binary(media_type) do
    if descriptor.media_type == media_type do
      :ok
    else
      error(
        :mutate_new,
        :media_type_mismatch,
        "configured config media type does not match the manifest descriptor"
      )
    end
  end

  defp validate_configured_media_type(_descriptor, _media_type) do
    error(
      :mutate_new,
      :invalid_option,
      "config_media_type must be a media type string"
    )
  end

  defp validate_layer_count(manifest, config) do
    layers = manifest["layers"]
    diff_ids = get_in(config, ["rootfs", "diff_ids"])

    if is_list(layers) and is_list(diff_ids) and length(layers) == length(diff_ids) do
      :ok
    else
      error(
        :mutate_new,
        :layer_count_mismatch,
        "manifest layers and config rootfs diff IDs do not correspond",
        details: %{
          layers: if(is_list(layers), do: length(layers), else: nil),
          diff_ids: if(is_list(diff_ids), do: length(diff_ids), else: nil)
        }
      )
    end
  end

  defp finalize_config(%Image{config: nil} = mutation, _configured_algorithm) do
    with {:ok, descriptor} <-
           manifest_config_descriptor(
             mutation.kind,
             mutation.manifest
           ) do
      {:ok, %{document: nil, raw: nil, descriptor: descriptor}}
    end
  end

  defp finalize_config(%Image{} = mutation, configured_algorithm) do
    current_descriptor_document = mutation.manifest["config"]

    with {:ok, current_descriptor} <-
           normalize_descriptor(current_descriptor_document, :config),
         {:ok, algorithm} <-
           selected_algorithm(
             configured_algorithm,
             mutation.config_descriptor.digest
           ),
         {:ok, raw} <-
           finalized_json(
             mutation.config,
             mutation.original_config,
             mutation.original_config_raw,
             algorithm,
             mutation.config_descriptor.digest,
             :config
           ) do
      descriptor = %{
        mutation.config_descriptor
        | media_type: current_descriptor.media_type,
          digest: Digest.compute(raw, algorithm),
          size: byte_size(raw)
      }

      with :ok <- verify_bytes(raw, descriptor, :config),
           {:ok, decoded} <- decode_config(raw, descriptor.media_type) do
        {:ok,
         %{
           document: decoded.raw,
           raw: raw,
           descriptor: descriptor
         }}
      end
    end
  end

  defp put_final_config_descriptor(manifest, nil), do: manifest

  defp put_final_config_descriptor(%{"config" => current} = manifest, descriptor)
       when is_map(current) do
    updated =
      current
      |> Map.put("mediaType", descriptor.media_type)
      |> Map.put("digest", descriptor.digest)
      |> Map.put("size", descriptor.size)

    Map.put(manifest, "config", updated)
  end

  defp put_final_config_descriptor(manifest, _descriptor), do: manifest

  defp finalize_manifest(mutation, document, configured_algorithm) do
    with {:ok, algorithm} <-
           selected_algorithm(
             configured_algorithm,
             mutation.manifest_descriptor.digest
           ),
         {:ok, raw} <-
           finalized_json(
             document,
             mutation.original_manifest,
             mutation.original_manifest_raw,
             algorithm,
             mutation.manifest_descriptor.digest,
             :manifest
           ),
         media_type when is_binary(media_type) <- document["mediaType"] do
      descriptor = %{
        mutation.manifest_descriptor
        | media_type: media_type,
          digest: Digest.compute(raw, algorithm),
          size: byte_size(raw)
      }

      with :ok <- verify_bytes(raw, descriptor, :manifest),
           {:ok, decoded} <- decode_manifest(raw, media_type, descriptor) do
        {:ok,
         %{
           kind: decoded.kind,
           raw: raw,
           descriptor: descriptor
         }}
      end
    else
      nil ->
        error(
          :mutate_finalize,
          :unsupported_media_type,
          "mutated manifest does not declare a media type"
        )

      {:error, %Error{}} = failure ->
        failure

      _invalid ->
        error(
          :mutate_finalize,
          :unsupported_media_type,
          "mutated manifest media type is invalid"
        )
    end
  end

  defp finalized_json(
         document,
         original_document,
         original_raw,
         algorithm,
         original_digest,
         kind
       ) do
    with {:ok, original_algorithm} <- digest_algorithm(original_digest) do
      if document == original_document and algorithm == original_algorithm do
        {:ok, original_raw}
      else
        encode_json(document, kind)
      end
    end
  end

  defp selected_algorithm(nil, digest), do: digest_algorithm(digest)
  defp selected_algorithm(algorithm, _digest), do: {:ok, algorithm}

  defp digest_algorithm(digest) do
    case Digest.parse(digest) do
      {:ok, algorithm, _encoded} ->
        {:ok, algorithm}

      {:error, reason} ->
        error(
          :mutate_finalize,
          :invalid_digest,
          "input descriptor digest is invalid",
          digest: digest,
          cause: reason
        )
    end
  end

  defp validate_digest_algorithm(nil), do: :ok
  defp validate_digest_algorithm(algorithm) when algorithm in @digest_algorithms, do: :ok

  defp validate_digest_algorithm(_algorithm) do
    error(
      :mutate_finalize,
      :invalid_option,
      "digest_algorithm must be :sha256, :sha384, or :sha512"
    )
  end

  defp digest_algorithm_change(
         _mutation,
         _manifest_descriptor,
         _config_descriptor,
         nil
       ),
       do: nil

  defp digest_algorithm_change(
         mutation,
         manifest_descriptor,
         config_descriptor,
         configured
       ) do
    changed? =
      not Digest.same_algorithm?(
        mutation.manifest_descriptor.digest,
        manifest_descriptor.digest
      ) or
        config_algorithm_changed?(
          mutation.config_descriptor,
          config_descriptor
        )

    if changed? do
      change(:digest_algorithm, %{algorithm: configured})
    end
  end

  defp config_algorithm_changed?(nil, _new), do: false
  defp config_algorithm_changed?(_old, nil), do: false

  defp config_algorithm_changed?(old, new),
    do: not Digest.same_algorithm?(old.digest, new.digest)

  defp layer_changes(original, current) do
    with {:ok, original_layers} <- descriptor_list(original["layers"]),
         {:ok, current_layers} <- descriptor_list(current["layers"]) do
      added = multiset_difference(current_layers, original_layers)
      removed = multiset_difference(original_layers, current_layers)
      {:ok, added, removed}
    end
  end

  defp multiset_difference(candidates, matched) do
    counts = Enum.frequencies_by(matched, & &1.digest)

    candidates
    |> Enum.reduce({counts, []}, fn descriptor, {remaining, difference} ->
      count = Map.get(remaining, descriptor.digest, 0)

      if count > 0 do
        {Map.put(remaining, descriptor.digest, count - 1), difference}
      else
        {remaining, difference ++ [descriptor]}
      end
    end)
    |> elem(1)
  end

  defp descriptor_list(nil), do: {:ok, []}

  defp descriptor_list(documents) when is_list(documents) do
    Enum.reduce_while(documents, {:ok, []}, fn document, {:ok, descriptors} ->
      case normalize_descriptor(document, :layer) do
        {:ok, descriptor} -> {:cont, {:ok, descriptors ++ [descriptor]}}
        {:error, %Error{}} = failure -> {:halt, failure}
      end
    end)
  end

  defp descriptor_list(_documents) do
    error(
      :mutate_finalize,
      :invalid_manifest,
      "manifest layers must be a list"
    )
  end

  defp reject_unknown_options([], _operation), do: :ok

  defp reject_unknown_options(options, operation) do
    error(
      :"mutate_#{operation}",
      :invalid_option,
      "mutation option is not supported",
      cause: {:invalid_option, options |> Keyword.keys() |> hd()}
    )
  end

  defp invalid_options(operation) do
    error(
      :"mutate_#{operation}",
      :invalid_option,
      "mutation options must be a keyword list"
    )
  end

  defp change(operation, details) when details == %{}, do: %{operation: operation}
  defp change(operation, details), do: %{operation: operation, details: details}
end
