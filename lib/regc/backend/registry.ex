defmodule Regc.Backend.Registry do
  @moduledoc false

  @behaviour Regc.Backend

  alias Regc.{Client, Error}
  alias Regc.Manifest.Metadata, as: ManifestMetadata
  alias Regc.Oci.{Descriptor, Digest, Manifest, MediaType, Platform, Reference}
  alias Regc.Oci.Registry.{Authority, Fetch, RequestBuilder, Retry}
  alias Regc.Oci.Transport.{Failure, Request, Response}
  alias Regc.Oci.Transport.Http.Syntax
  alias Regc.Registry.{Metadata, Ping}

  @manifest_head_options [:require_digest, :fallback, :platform_match]
  @ping_max_bytes 64 * 1024

  @impl Regc.Backend
  def ping(%Client{} = client, host, opts) when is_binary(host) and is_list(opts) do
    with {:ok, options} <- client_options(client, opts),
         {:ok, url, normalized_host} <- ping_url(host, options),
         request = ping_request(url),
         {:ok, response} <- retry_request(request, options, :ping),
         :ok <- expect_ping_status(response, request) do
      {:ok,
       %Ping{
         host: normalized_host,
         status: response.status,
         api_version: Map.get(response.headers, "docker-distribution-api-version"),
         auth: auth_schemes(response.headers),
         metadata: Metadata.from_headers(response.headers)
       }}
    end
  end

  @impl Regc.Backend
  def manifest_get(%Client{} = client, reference, opts) when is_list(opts) do
    {operation_opts, transport_opts} = Keyword.split(opts, [:expected])

    with {:ok, options} <- client_options(client, transport_opts),
         {:ok, reference} <- normalize_reference(reference, options),
         {:ok, manifest} <-
           get_manifest(
             reference,
             options,
             Keyword.get(operation_opts, :expected)
           ) do
      {:ok,
       %{
         manifest
         | metadata:
             manifest.headers
             |> Metadata.from_headers()
             |> Map.from_struct()
       }}
    end
  end

  @impl Regc.Backend
  def manifest_head(%Client{} = client, reference, opts) when is_list(opts) do
    {head_opts, transport_opts} = Keyword.split(opts, @manifest_head_options)

    with :ok <- validate_head_options(head_opts),
         {:ok, options} <- client_options(client, transport_opts),
         {:ok, reference} <- normalize_reference(reference, options),
         {:ok, platform} <- parse_platform(options.platform),
         {:ok, metadata} <-
           resolve_head(
             client,
             reference,
             options,
             platform,
             Keyword.get(head_opts, :require_digest, false),
             Keyword.get(head_opts, :fallback, true),
             nil,
             0,
             MapSet.new(),
             options.max_index_manifests
           ) do
      {:ok, metadata}
    end
  end

  @impl Regc.Backend
  def manifest_put(_client, _reference, _manifest, _opts), do: unsupported(:manifest_put)

  @impl Regc.Backend
  def manifest_delete(_client, _reference, _opts), do: unsupported(:manifest_delete)

  @impl Regc.Backend
  def blob_get(_client, _repository, _descriptor, _opts), do: unsupported(:blob_get)

  @impl Regc.Backend
  def blob_head(_client, _repository, _descriptor, _opts), do: unsupported(:blob_head)

  @impl Regc.Backend
  def blob_put(_client, _repository, _source, _opts), do: unsupported(:blob_put)

  @impl Regc.Backend
  def blob_mount(_client, _target, _source, _descriptor, _opts), do: unsupported(:blob_mount)

  @impl Regc.Backend
  def blob_delete(_client, _repository, _descriptor, _opts), do: unsupported(:blob_delete)

  @impl Regc.Backend
  def tag_list(_client, _repository, _opts), do: unsupported(:tag_list)

  @impl Regc.Backend
  def tag_delete(_client, _reference, _opts), do: unsupported(:tag_delete)

  @impl Regc.Backend
  def repository_list(_client, _opts), do: unsupported(:repository_list)

  @impl Regc.Backend
  def referrer_list(_client, _reference, _opts), do: unsupported(:referrer_list)

  defp resolve_head(
         client,
         reference,
         options,
         platform,
         require_digest,
         fallback,
         expected,
         depth,
         seen,
         budget
       ) do
    with :ok <- check_cycle(reference, seen),
         {:ok, metadata} <-
           head_one(client, reference, options, require_digest, fallback, expected) do
      cond do
        is_nil(platform) ->
          {:ok, metadata}

        is_nil(metadata.media_type) ->
          resolve_unknown_media_type(
            client,
            reference,
            options,
            platform,
            require_digest,
            fallback,
            depth,
            MapSet.put(seen, metadata.digest || Reference.selector(reference)),
            budget
          )

        not MediaType.index?(metadata.media_type) ->
          {:ok, metadata}

        depth >= options.max_index_depth ->
          Error.result(
            :manifest_resolve,
            :index_depth_exceeded,
            "image index exceeds the configured depth of #{options.max_index_depth}",
            reference: reference
          )

        budget == 0 ->
          Error.result(
            :manifest_resolve,
            :index_manifest_limit_exceeded,
            "image index resolution exceeds the configured manifest limit of #{options.max_index_manifests}",
            reference: reference
          )

        true ->
          resolve_index(
            client,
            reference,
            options,
            platform,
            require_digest,
            fallback,
            depth,
            MapSet.put(seen, metadata.digest || Reference.selector(reference)),
            budget
          )
      end
    end
  end

  defp resolve_index(
         client,
         reference,
         options,
         platform,
         require_digest,
         fallback,
         depth,
         seen,
         budget
       ) do
    with {:ok, index} <- get_manifest(reference, options, nil) do
      resolve_index_manifest(
        client,
        reference,
        index,
        options,
        platform,
        require_digest,
        fallback,
        depth,
        seen,
        budget
      )
    end
  end

  defp resolve_unknown_media_type(
         client,
         reference,
         options,
         platform,
         require_digest,
         fallback,
         depth,
         seen,
         budget
       ) do
    with {:ok, manifest} <- get_manifest(reference, options, nil) do
      if manifest.kind == :index do
        resolve_index_manifest(
          client,
          reference,
          manifest,
          options,
          platform,
          require_digest,
          fallback,
          depth,
          seen,
          budget
        )
      else
        {:ok, metadata_from_manifest(manifest, reference)}
      end
    end
  end

  defp resolve_index_manifest(
         client,
         reference,
         index,
         options,
         platform,
         require_digest,
         fallback,
         depth,
         seen,
         budget
       ) do
    descriptors = Enum.filter(index.manifests, &MediaType.supported_manifest?(&1.media_type))

    case Platform.select(descriptors, platform, reference) do
      {:ok, descriptor} ->
        resolve_descriptor(
          client,
          reference,
          descriptor,
          options,
          platform,
          require_digest,
          fallback,
          depth,
          seen,
          budget
        )

      {:error, %Regc.Oci.Error{code: :platform_not_found} = not_found} ->
        search_nested_indexes(
          client,
          reference,
          descriptors,
          options,
          platform,
          require_digest,
          fallback,
          depth,
          seen,
          budget,
          Error.from_oci(not_found)
        )

      {:error, %Regc.Oci.Error{} = error} ->
        {:error, Error.from_oci(error)}
    end
  end

  defp resolve_descriptor(
         client,
         parent_reference,
         %Descriptor{} = descriptor,
         options,
         platform,
         require_digest,
         fallback,
         depth,
         seen,
         budget
       ) do
    child_reference = Reference.pin(parent_reference, descriptor.digest)

    resolve_head(
      client,
      child_reference,
      options,
      platform,
      require_digest,
      fallback,
      descriptor,
      depth + 1,
      seen,
      budget - 1
    )
  end

  defp search_nested_indexes(
         client,
         reference,
         descriptors,
         options,
         platform,
         require_digest,
         fallback,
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
      if left == 0 do
        {:halt, {:error, manifest_budget_error(reference, options)}}
      else
        case resolve_descriptor(
               client,
               reference,
               descriptor,
               options,
               platform,
               require_digest,
               fallback,
               depth,
               seen,
               left
             ) do
          {:ok, metadata} when selection == :none ->
            {:cont, {{:ok, metadata}, left - 1}}

          {:ok, _metadata} ->
            {:halt,
             {:error,
              Error.new(
                :manifest_resolve,
                :ambiguous_platform,
                "multiple manifests match the requested platform",
                reference: reference
              )}}

          {:error, %Error{code: :platform_not_found}} ->
            {:cont, {selection, left - 1}}

          {:error, %Error{} = error} ->
            {:halt, {:error, error}}
        end
      end
    end)
    |> case do
      {{:ok, metadata}, _left} -> {:ok, metadata}
      {:none, _left} -> {:error, not_found}
      {:error, %Error{} = error} -> {:error, error}
    end
  end

  defp head_one(client, reference, options, require_digest, fallback, expected) do
    if head_disabled?(client, reference.registry) do
      if fallback,
        do: get_metadata(reference, options, expected),
        else: head_unsupported(reference, nil)
    else
      request = RequestBuilder.manifest(reference, 0, :head)

      case Fetch.request_raw(request, options, reference, :manifest) do
        {:ok, %Response{status: 200} = response} ->
          with {:ok, metadata} <- head_metadata(response, reference, expected, request) do
            if require_digest and is_nil(metadata.digest),
              do: get_metadata(reference, options, expected),
              else: {:ok, metadata}
          end

        {:ok, %Response{status: status}} when status in [405, 501] ->
          if fallback,
            do: get_metadata(reference, options, expected),
            else: head_unsupported(reference, status)

        {:ok, %Response{} = response} ->
          status_error(:manifest_head, request, response, reference, nil)

        {:error, %Regc.Oci.Error{} = error} ->
          {:error,
           Error.from_oci(error,
             operation: :manifest_head,
             method: :head,
             url: request.url
           )}
      end
    end
  end

  defp head_metadata(response, reference, expected, request) do
    header_digest = Map.get(response.headers, "docker-content-digest")
    media_type = content_type(response.headers) || (expected && expected.media_type)

    with {:ok, header_size} <- content_length(response.headers, reference, request),
         :ok <- validate_optional_digest(header_digest, reference, request),
         :ok <-
           validate_digest_sources(
             [
               {:requested, reference.digest},
               {:header, header_digest},
               {:parent, expected && expected.digest}
             ],
             reference,
             request
           ),
         :ok <- validate_head_size(header_size, expected, reference, request) do
      {:ok,
       %ManifestMetadata{
         reference: reference,
         digest: header_digest || reference.digest || (expected && expected.digest),
         size: header_size || (expected && expected.size),
         media_type: media_type,
         status: response.status,
         headers: response.headers,
         metadata: Metadata.from_headers(response.headers)
       }}
    end
  end

  defp get_metadata(reference, options, expected) do
    with {:ok, manifest} <- get_manifest(reference, options, expected) do
      {:ok, metadata_from_manifest(manifest, reference)}
    end
  end

  defp metadata_from_manifest(manifest, reference) do
    %ManifestMetadata{
      reference: reference,
      digest: manifest.descriptor.digest,
      size: manifest.descriptor.size,
      media_type: manifest.descriptor.media_type,
      status: 200,
      verified_body?: true,
      headers: manifest.headers,
      metadata: Metadata.from_headers(manifest.headers)
    }
  end

  defp get_manifest(reference, options, expected) do
    case Manifest.fetch_with_options(reference, options, expected) do
      {:ok, manifest} -> {:ok, manifest}
      {:error, %Regc.Oci.Error{} = error} -> {:error, Error.from_oci(error)}
    end
  end

  defp retry_request(request, options, operation) do
    case Retry.request(request, options) do
      {:ok, response} ->
        {:ok, response}

      {:error, %Failure{} = failure} ->
        Error.result(
          operation,
          transport_code(failure.cause),
          "#{operation} request failed",
          operation: operation,
          method: request.method,
          url: request.url,
          cause: failure.cause,
          retryable?: failure.retryable?
        )
    end
  end

  defp expect_ping_status(%Response{status: status}, _request) when status in [200, 401],
    do: :ok

  defp expect_ping_status(%Response{} = response, request) do
    status_error(:ping, request, response, nil, nil)
  end

  defp status_error(operation, request, response, reference, digest) do
    {code, message, retryable?} =
      case response.status do
        401 -> {:unauthorized, "registry authentication is required", false}
        403 -> {:denied, "registry denied the request", false}
        404 -> {:manifest_not_found, "manifest was not found", false}
        429 -> {:rate_limited, "registry rate limit was exceeded", true}
        status when status >= 500 -> {:registry_error, "registry returned HTTP #{status}", true}
        status -> {:registry_error, "registry returned HTTP #{status}", false}
      end

    Error.result(operation, code, message,
      operation: operation,
      method: request.method,
      url: request.url,
      reference: reference,
      digest: digest,
      status: response.status,
      retryable?: retryable?,
      metadata: Map.from_struct(Metadata.from_headers(response.headers))
    )
  end

  defp ping_url(host, options) do
    uri =
      if String.match?(host, ~r/\Ahttps?:\/\//i),
        do: URI.parse(host),
        else: URI.parse("https://" <> host)

    authority =
      if is_integer(uri.port) and uri.port not in [80, 443],
        do: "#{uri.host}:#{uri.port}",
        else: uri.host

    cond do
      uri.scheme not in ["http", "https"] or not is_binary(uri.host) ->
        Error.result(:ping, :invalid_reference, "registry host is invalid", reference: host)

      uri.path not in [nil, "", "/"] or not is_nil(uri.query) or not is_nil(uri.userinfo) ->
        Error.result(:ping, :invalid_reference, "registry host is invalid", reference: host)

      Authority.validate(authority) != :ok ->
        Error.result(:ping, :invalid_reference, "registry host is invalid", reference: host)

      uri.scheme == "http" and not options.allow_insecure and
          not Regc.Oci.Registry.Host.local?(authority) ->
        Error.result(
          :ping,
          :invalid_reference,
          "plain HTTP requires allow_insecure: true",
          reference: host
        )

      true ->
        normalized = %{uri | path: "/v2/", query: nil, fragment: nil}
        {:ok, URI.to_string(normalized), authority}
    end
  end

  defp ping_request(url) do
    %Request{
      method: :get,
      url: url,
      response_mode: {:buffer, @ping_max_bytes},
      max_body_bytes: @ping_max_bytes,
      headers: [
        {"accept", "application/json"},
        {"accept-encoding", "identity"},
        {"user-agent", Regc.Oci.Transport.user_agent()}
      ]
    }
  end

  defp auth_schemes(headers) do
    challenge = String.downcase(Map.get(headers, "www-authenticate", ""))

    []
    |> maybe_auth(:basic, String.contains?(challenge, "basic"))
    |> maybe_auth(:bearer, String.contains?(challenge, "bearer"))
  end

  defp maybe_auth(auth, scheme, true), do: auth ++ [scheme]
  defp maybe_auth(auth, _scheme, false), do: auth

  defp normalize_reference(%Reference{} = reference, _options), do: {:ok, reference}

  defp normalize_reference(reference, options) do
    case Reference.parse(reference, options) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, %Regc.Oci.Error{} = error} -> {:error, Error.from_oci(error)}
    end
  end

  defp client_options(client, opts) do
    case Client.options(client, opts) do
      {:ok, options} -> {:ok, options}
      {:error, %Error{} = error} -> {:error, error}
    end
  end

  defp parse_platform(nil), do: {:ok, nil}

  defp parse_platform(platform) do
    case Platform.parse(platform) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, %Regc.Oci.Error{} = error} -> {:error, Error.from_oci(error)}
    end
  end

  defp validate_head_options(opts) do
    cond do
      not is_boolean(Keyword.get(opts, :require_digest, false)) ->
        Error.result(:manifest_head, :invalid_option, "require_digest must be a boolean")

      not is_boolean(Keyword.get(opts, :fallback, true)) ->
        Error.result(:manifest_head, :invalid_option, "fallback must be a boolean")

      Keyword.get(opts, :platform_match, :exact) != :exact ->
        Error.result(
          :manifest_head,
          :invalid_option,
          "platform_match must currently be :exact"
        )

      true ->
        :ok
    end
  end

  defp head_disabled?(client, registry) do
    case Map.get(client.hosts, registry) do
      config when is_map(config) ->
        Map.get(config, :disable_head, Map.get(config, "disable_head", false))

      _other ->
        false
    end
  end

  defp validate_optional_digest(nil, _reference, _request), do: :ok

  defp validate_optional_digest(digest, reference, request) do
    case Digest.parse(digest) do
      {:ok, _algorithm, _encoded} ->
        :ok

      {:error, reason} ->
        Error.result(
          :manifest_head,
          :invalid_digest,
          "registry returned an invalid manifest digest",
          operation: :manifest_head,
          method: :head,
          url: request.url,
          reference: reference,
          cause: reason
        )
    end
  end

  defp validate_digest_sources(sources, reference, request) do
    digests = Enum.filter(sources, fn {_source, digest} -> is_binary(digest) end)

    case Enum.uniq_by(digests, fn {_source, digest} -> String.downcase(digest) end) do
      [] ->
        :ok

      [_one] ->
        :ok

      conflicting ->
        Error.result(
          :manifest_head,
          :digest_mismatch,
          "manifest digest metadata disagrees",
          operation: :manifest_head,
          method: :head,
          url: request.url,
          reference: reference,
          details: %{sources: Map.new(conflicting)}
        )
    end
  end

  defp validate_head_size(nil, _expected, _reference, _request), do: :ok
  defp validate_head_size(_size, nil, _reference, _request), do: :ok
  defp validate_head_size(size, %Descriptor{size: size}, _reference, _request), do: :ok

  defp validate_head_size(actual, %Descriptor{size: expected}, reference, request) do
    Error.result(
      :manifest_head,
      :size_mismatch,
      "manifest size does not match its parent descriptor",
      operation: :manifest_head,
      method: :head,
      url: request.url,
      reference: reference,
      details: %{actual: actual, expected: expected}
    )
  end

  defp content_length(headers, reference, request) do
    case Syntax.parse_content_length(headers) do
      {:ok, size} ->
        {:ok, size}

      :none ->
        {:ok, nil}

      :invalid ->
        Error.result(
          :manifest_head,
          :invalid_response,
          "registry returned an invalid Content-Length",
          operation: :manifest_head,
          method: :head,
          url: request.url,
          reference: reference
        )
    end
  end

  defp content_type(headers) do
    case Map.get(headers, "content-type") do
      nil ->
        nil

      content_type ->
        content_type
        |> String.split(";", parts: 2)
        |> hd()
        |> String.trim()
        |> String.downcase()
    end
  end

  defp check_cycle(%Reference{} = reference, seen) do
    selector = Reference.selector(reference)

    if MapSet.member?(seen, selector),
      do:
        Error.result(
          :manifest_resolve,
          :index_cycle,
          "image index contains a digest cycle",
          reference: reference
        ),
      else: :ok
  end

  defp manifest_budget_error(reference, options) do
    Error.new(
      :manifest_resolve,
      :index_manifest_limit_exceeded,
      "image index resolution exceeds the configured manifest limit of #{options.max_index_manifests}",
      reference: reference
    )
  end

  defp head_unsupported(reference, status) do
    Error.result(
      :manifest_head,
      :head_unsupported,
      "registry does not support manifest HEAD",
      operation: :manifest_head,
      method: :head,
      reference: reference,
      status: status
    )
  end

  defp transport_code(:deadline_exceeded), do: :deadline_exceeded
  defp transport_code(:non_replayable_body), do: :non_replayable_body
  defp transport_code(_cause), do: :transport_error

  defp unsupported(operation) do
    Error.result(
      :backend,
      :backend_unsupported,
      "#{operation} is not implemented by the registry backend",
      operation: operation
    )
  end
end
