defmodule Regc.Backend.Registry do
  @moduledoc false

  @behaviour Regc.Backend

  alias Regc.{Client, Error, Host, Page}
  alias Regc.Blob.Metadata, as: BlobMetadata
  alias Regc.Blob.Reader, as: BlobReader
  alias Regc.Manifest.Metadata, as: ManifestMetadata
  alias Regc.Oci.{Content, Descriptor, Digest, Manifest, MediaType, Platform, Reference}
  alias Regc.Oci.Registry.{Authority, Fetch, RequestBuilder, Retry}
  alias Regc.Oci.Transport.{Failure, Reader, Request, Response}
  alias Regc.Oci.Transport.Http.Syntax
  alias Regc.Registry.{Metadata, Pagination, Ping}

  @manifest_head_options [:require_digest, :fallback, :platform_match]
  @blob_options [:fallback, :max_inline_bytes]
  @listing_options [:all, :page_size, :last, :max_pages, :max_page_bytes]
  @referrer_options [:artifact_type, :fallback] ++ @listing_options
  @default_max_pages 1_000
  @oci_index "application/vnd.oci.image.index.v1+json"
  @ping_max_bytes 64 * 1024

  @impl Regc.Backend
  def ping(%Client{} = client, host, opts) when is_binary(host) and is_list(opts) do
    with {:ok, options} <- client_options(client, opts),
         {:ok, url, normalized_host, host_config} <- ping_url(host, options),
         request = ping_request(url, host_config),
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
             Keyword.get(head_opts, :platform_match, :exact),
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
  def blob_get(%Client{} = client, repository, descriptor, opts) when is_list(opts) do
    {blob_opts, transport_opts} = Keyword.split(opts, @blob_options)
    max_inline_bytes = Keyword.get(blob_opts, :max_inline_bytes, :infinity)

    with :ok <- validate_max_inline_bytes(max_inline_bytes),
         {:ok, options} <- client_options(client, transport_opts),
         {:ok, repository} <- normalize_repository(repository, options),
         {:ok, descriptor} <- normalize_descriptor(descriptor, max_inline_bytes) do
      case descriptor.data do
        data when is_binary(data) ->
          inline_blob(repository, descriptor, data, max_inline_bytes)

        nil ->
          remote_blob(repository, descriptor, options)
      end
    end
  end

  @impl Regc.Backend
  def blob_head(%Client{} = client, repository, descriptor, opts) when is_list(opts) do
    {blob_opts, transport_opts} = Keyword.split(opts, @blob_options)

    with :ok <- validate_blob_head_options(blob_opts),
         {:ok, options} <- client_options(client, transport_opts),
         {:ok, repository} <- normalize_repository(repository, options),
         {:ok, descriptor} <- normalize_descriptor(descriptor, :infinity) do
      if is_binary(descriptor.data) do
        {:ok, inline_blob_metadata(repository, descriptor)}
      else
        head_blob(
          client,
          repository,
          descriptor,
          options,
          Keyword.get(blob_opts, :fallback, true)
        )
      end
    end
  end

  @impl Regc.Backend
  def blob_put(_client, _repository, _source, _opts), do: unsupported(:blob_put)

  @impl Regc.Backend
  def blob_mount(_client, _target, _source, _descriptor, _opts), do: unsupported(:blob_mount)

  @impl Regc.Backend
  def blob_delete(_client, _repository, _descriptor, _opts), do: unsupported(:blob_delete)

  @impl Regc.Backend
  def tag_list(%Client{} = client, repository, opts) when is_list(opts) do
    {listing_opts, transport_opts} = Keyword.split(opts, @listing_options)

    with {:ok, config} <- listing_config(listing_opts),
         {:ok, options} <- client_options(client, transport_opts),
         config <- effective_listing_config(config, options),
         {:ok, reference} <- normalize_repository(repository, options),
         request <-
           RequestBuilder.listing(
             reference,
             "/v2/#{RequestBuilder.repository_path(reference)}/tags/list",
             config.max_page_bytes,
             query: listing_query(config)
           ),
         context <-
           page_context(
             reference,
             transport_opts,
             :tags,
             :tag_list,
             :tags,
             config
           ),
         {:ok, page} <- fetch_page(request, options, context, MapSet.new(), 1) do
      finish_listing(client, page, config)
    end
  end

  @impl Regc.Backend
  def tag_delete(_client, _reference, _opts), do: unsupported(:tag_delete)

  @impl Regc.Backend
  def repository_list(%Client{} = client, opts) when is_list(opts) do
    {host, opts} = Keyword.pop(opts, :host)
    {listing_opts, transport_opts} = Keyword.split(opts, @listing_options)

    with {:ok, config} <- listing_config(listing_opts),
         {:ok, options} <- client_options(client, transport_opts),
         config <- effective_listing_config(config, options),
         {:ok, reference} <- catalog_reference(host, options),
         request <-
           RequestBuilder.listing(
             reference,
             "/v2/_catalog",
             config.max_page_bytes,
             query: listing_query(config)
           ),
         context <-
           page_context(
             reference,
             transport_opts,
             :catalog,
             :repository_list,
             :repositories,
             config
           ),
         {:ok, page} <- fetch_page(request, options, context, MapSet.new(), 1) do
      finish_listing(client, page, config)
    end
  end

  @impl Regc.Backend
  def referrer_list(%Client{} = client, reference, opts) when is_list(opts) do
    {referrer_opts, transport_opts} = Keyword.split(opts, @referrer_options)

    with {:ok, config} <- referrer_config(referrer_opts),
         {:ok, options} <- client_options(client, transport_opts),
         config <- effective_listing_config(config, options),
         {:ok, reference} <- normalize_reference(reference, options),
         {:ok, reference} <- resolve_referrer_digest(client, reference, options),
         request <- referrer_request(reference, config),
         context <-
           page_context(
             reference,
             transport_opts,
             :referrers,
             :referrer_list,
             :referrers,
             config
           ) do
      fallback_statuses = if config.fallback, do: [404, 405], else: []

      case fetch_page(
             request,
             options,
             context,
             MapSet.new(),
             1,
             fallback_statuses
           ) do
        {:ok, page} ->
          finish_listing(client, page, config)

        {:fallback, _status} ->
          with {:ok, page} <-
                 fallback_referrer_page(reference, options, context, config) do
            finish_listing(client, page, config)
          end

        {:error, %Error{}} = error ->
          error
      end
    end
  end

  @impl Regc.Backend
  def page_next(
        %Client{} = client,
        %Page{
          backend: __MODULE__,
          next_url: next_url,
          context: context,
          visited: visited
        }
      )
      when is_binary(next_url) and is_map(context) do
    with :ok <- page_budget(context),
         {:ok, options} <-
           client_options(client, Map.fetch!(context, :transport_options)),
         request <-
           RequestBuilder.page(
             next_url,
             Map.fetch!(context, :max_page_bytes),
             Map.fetch!(context, :accept),
             Map.fetch!(context, :reference)
           ) do
      fetch_page(
        request,
        options,
        context,
        visited,
        Map.fetch!(context, :pages_fetched) + 1
      )
    end
  end

  def page_next(%Client{}, %Page{backend: __MODULE__, next_url: nil}), do: :done

  def page_next(%Client{}, %Page{}) do
    Error.result(
      :pagination,
      :invalid_page,
      "page does not belong to the registry backend"
    )
  end

  defp listing_config(opts) do
    page_size = Keyword.get(opts, :page_size)
    last = Keyword.get(opts, :last)
    max_pages = Keyword.get(opts, :max_pages, @default_max_pages)
    max_page_bytes = Keyword.get(opts, :max_page_bytes)
    all = Keyword.get(opts, :all, not Keyword.has_key?(opts, :page_size))

    with :ok <- validate_boolean_option(:all, all),
         :ok <- validate_optional_positive_option(:page_size, page_size),
         :ok <- validate_optional_string_option(:last, last),
         :ok <- validate_positive_option(:max_pages, max_pages),
         :ok <- validate_optional_positive_option(:max_page_bytes, max_page_bytes) do
      {:ok,
       %{
         all: all,
         page_size: page_size,
         last: last,
         max_pages: max_pages,
         max_page_bytes: max_page_bytes,
         artifact_type: nil,
         fallback: true
       }}
    end
  end

  defp referrer_config(opts) do
    artifact_type = Keyword.get(opts, :artifact_type)
    fallback = Keyword.get(opts, :fallback, true)

    with {:ok, config} <-
           opts
           |> Keyword.drop([:artifact_type, :fallback])
           |> listing_config(),
         :ok <- validate_artifact_type(artifact_type),
         :ok <- validate_boolean_option(:fallback, fallback) do
      {:ok, %{config | artifact_type: artifact_type, fallback: fallback}}
    end
  end

  defp effective_listing_config(config, options) do
    %{config | max_page_bytes: config.max_page_bytes || options.max_manifest_bytes}
  end

  defp validate_boolean_option(_name, value) when is_boolean(value), do: :ok

  defp validate_boolean_option(name, _value),
    do: listing_option_error(name, "#{name} must be a boolean")

  defp validate_positive_option(_name, value) when is_integer(value) and value > 0, do: :ok

  defp validate_positive_option(name, _value),
    do: listing_option_error(name, "#{name} must be a positive integer")

  defp validate_optional_positive_option(_name, nil), do: :ok

  defp validate_optional_positive_option(name, value),
    do: validate_positive_option(name, value)

  defp validate_optional_string_option(_name, nil), do: :ok

  defp validate_optional_string_option(_name, value)
       when is_binary(value) and value != "",
       do: :ok

  defp validate_optional_string_option(name, _value),
    do: listing_option_error(name, "#{name} must be a non-empty string")

  defp validate_artifact_type(nil), do: :ok

  defp validate_artifact_type(artifact_type) do
    if Descriptor.media_type_valid?(artifact_type),
      do: :ok,
      else: listing_option_error(:artifact_type, "artifact_type must be a valid media type")
  end

  defp listing_option_error(option, message) do
    Error.result(:pagination, :invalid_option, message, cause: {:invalid_option, option})
  end

  defp listing_query(config) do
    []
    |> maybe_query(:n, config.page_size)
    |> maybe_query(:last, config.last)
  end

  defp referrer_query(config) do
    config
    |> listing_query()
    |> maybe_query(:artifactType, config.artifact_type)
  end

  defp maybe_query(query, _name, nil), do: query
  defp maybe_query(query, name, value), do: query ++ [{name, value}]

  defp referrer_request(reference, config) do
    digest = URI.encode_www_form(reference.digest)

    RequestBuilder.listing(
      reference,
      "/v2/#{RequestBuilder.repository_path(reference)}/referrers/#{digest}",
      config.max_page_bytes,
      query: referrer_query(config),
      accept: @oci_index
    )
  end

  defp page_context(reference, transport_opts, subject, operation, parser, config) do
    %{
      reference: reference,
      transport_options: transport_opts,
      subject: subject,
      operation: operation,
      parser: parser,
      artifact_type: config.artifact_type,
      accept: if(parser == :referrers, do: @oci_index, else: "application/json"),
      max_page_bytes: config.max_page_bytes,
      max_pages: config.max_pages,
      pages_fetched: 0
    }
  end

  defp fetch_page(
         request,
         options,
         context,
         visited,
         page_number,
         fallback_statuses \\ []
       ) do
    reference = Map.fetch!(context, :reference)
    subject = Map.fetch!(context, :subject)
    operation = Map.fetch!(context, :operation)

    case Fetch.request_raw(request, options, reference, subject) do
      {:ok, %Response{} = response} ->
        result =
          cond do
            response.status in fallback_statuses ->
              {:fallback, response.status}

            response.status == 200 ->
              with {:ok, canonical} <- Pagination.canonical_url(request.url),
                   visited = MapSet.put(visited, canonical),
                   {:ok, items} <-
                     parse_page(Map.fetch!(context, :parser), response, context),
                   {:ok, next_url} <-
                     Pagination.next_url(response.headers, request.url, visited) do
                {:ok,
                 %Page{
                   items: items,
                   backend: __MODULE__,
                   operation: operation,
                   request_url: request.url,
                   next_url: next_url,
                   context: %{context | pages_fetched: page_number},
                   metadata: Metadata.from_headers(response.headers),
                   visited: visited
                 }}
              end

            true ->
              status_error(
                operation,
                request,
                response,
                reference,
                reference.digest
              )
          end

        close_response(response)
        result

      {:error, %Regc.Oci.Error{} = error} ->
        {:error,
         Error.from_oci(error,
           operation: operation,
           method: request.method,
           url: request.url
         )}
    end
  end

  defp parse_page(:tags, %Response{body: body}, context) do
    with {:ok, document} <- decode_listing_json(body, context),
         true <- is_binary(document["name"]),
         {:ok, tags} <- string_list(document["tags"], true) do
      {:ok, tags}
    else
      {:error, %Error{}} = error -> error
      _invalid -> invalid_listing_response(context, "registry returned an invalid tag list")
    end
  end

  defp parse_page(:repositories, %Response{body: body}, context) do
    with {:ok, document} <- decode_listing_json(body, context),
         {:ok, repositories} <- string_list(document["repositories"], false) do
      {:ok, repositories}
    else
      {:error, %Error{}} = error -> error
      _invalid -> invalid_listing_response(context, "registry returned an invalid catalog")
    end
  end

  defp parse_page(:referrers, %Response{body: body, headers: headers}, context) do
    with true <- content_type(headers) == @oci_index,
         {:ok, document} <- decode_listing_json(body, context),
         true <- document["schemaVersion"] == 2,
         true <- document["mediaType"] == @oci_index,
         manifests when is_list(manifests) <- document["manifests"],
         {:ok, descriptors} <- decode_referrer_descriptors(manifests, context) do
      {:ok, filter_artifact_type(descriptors, context.artifact_type)}
    else
      {:error, %Error{}} = error ->
        error

      _invalid ->
        invalid_listing_response(context, "registry returned an invalid referrers index")
    end
  end

  defp decode_listing_json(body, context) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, document} when is_map(document) ->
        {:ok, document}

      {:ok, _document} ->
        invalid_listing_response(context, "registry returned an invalid listing document")

      {:error, cause} ->
        invalid_listing_response(
          context,
          "registry returned malformed listing JSON",
          cause
        )
    end
  end

  defp decode_listing_json(_body, context),
    do: invalid_listing_response(context, "registry returned an invalid listing body")

  defp string_list(nil, true), do: {:ok, []}

  defp string_list(values, _nullable) when is_list(values) do
    if Enum.all?(values, &(is_binary(&1) and &1 != "")),
      do: {:ok, values},
      else: :error
  end

  defp string_list(_values, _nullable), do: :error

  defp decode_referrer_descriptors(manifests, context) do
    Enum.reduce_while(manifests, {:ok, []}, fn manifest, {:ok, descriptors} ->
      case Descriptor.from_map(manifest, max_data_bytes: context.max_page_bytes) do
        {:ok, descriptor} ->
          {:cont, {:ok, descriptors ++ [descriptor]}}

        {:error, reason} ->
          {:halt,
           invalid_listing_response(
             context,
             "registry returned an invalid referrer descriptor",
             reason
           )}
      end
    end)
  end

  defp filter_artifact_type(descriptors, nil), do: descriptors

  defp filter_artifact_type(descriptors, artifact_type) do
    Enum.filter(descriptors, &(&1.artifact_type == artifact_type))
  end

  defp invalid_listing_response(context, message, cause \\ nil) do
    Error.result(Map.fetch!(context, :operation), :invalid_response, message,
      operation: Map.fetch!(context, :operation),
      reference: Map.fetch!(context, :reference),
      cause: cause
    )
  end

  defp finish_listing(_client, %Page{} = page, %{all: false}), do: {:ok, page}

  defp finish_listing(client, %Page{} = page, %{all: true}) do
    collect_pages(client, page, [page.items])
  end

  defp collect_pages(client, page, item_pages) do
    case Page.next(client, page) do
      :done ->
        {:ok, item_pages |> Enum.reverse() |> List.flatten()}

      {:ok, next_page} ->
        collect_pages(client, next_page, [next_page.items | item_pages])

      {:error, %Error{}} = error ->
        error
    end
  end

  defp page_budget(context) do
    if Map.fetch!(context, :pages_fetched) < Map.fetch!(context, :max_pages) do
      :ok
    else
      Error.result(
        :pagination,
        :pagination_limit,
        "registry pagination exceeded max_pages",
        operation: Map.fetch!(context, :operation),
        reference: Map.fetch!(context, :reference),
        details: %{max_pages: Map.fetch!(context, :max_pages)}
      )
    end
  end

  defp resolve_referrer_digest(_client, %Reference{digest: digest} = reference, _options)
       when is_binary(digest),
       do: {:ok, Reference.pin(reference, digest)}

  defp resolve_referrer_digest(client, %Reference{tag: tag} = reference, options)
       when is_binary(tag) do
    with {:ok, %ManifestMetadata{digest: digest}} <-
           head_one(client, reference, options, true, true, nil),
         true <- is_binary(digest) do
      {:ok, Reference.pin(reference, digest)}
    else
      {:error, %Error{}} = error ->
        error

      false ->
        Error.result(
          :referrer_list,
          :digest_missing,
          "subject manifest digest is unavailable",
          operation: :referrer_list,
          reference: reference
        )
    end
  end

  defp resolve_referrer_digest(_client, reference, _options) do
    Error.result(
      :referrer_list,
      :invalid_reference,
      "referrer subject must include a tag or digest",
      operation: :referrer_list,
      reference: reference
    )
  end

  defp fallback_referrer_page(reference, options, context, config) do
    with {:ok, fallback_reference} <- fallback_referrer_reference(reference) do
      options = %{options | max_manifest_bytes: config.max_page_bytes}

      request =
        RequestBuilder.manifest(
          fallback_reference,
          config.max_page_bytes,
          :get
        )

      case get_manifest(fallback_reference, options, nil) do
        {:ok, %Manifest{kind: :index, descriptor: %{media_type: @oci_index}} = manifest} ->
          descriptors =
            filter_artifact_type(manifest.manifests, config.artifact_type)

          fallback_page(
            request.url,
            descriptors,
            context,
            Metadata.from_headers(manifest.headers)
          )

        {:ok, %Manifest{} = manifest} ->
          fallback_page(
            request.url,
            [],
            context,
            Metadata.from_headers(manifest.headers)
          )

        {:error, %Error{code: :manifest_not_found}} ->
          fallback_page(request.url, [], context, Metadata.from_headers(%{}))

        {:error, %Error{}} = error ->
          error
      end
    end
  end

  defp fallback_referrer_reference(%Reference{digest: digest} = reference) do
    case Digest.parse(digest) do
      {:ok, algorithm, encoded} ->
        tag = "#{algorithm}-#{String.slice(encoded, 0, 64)}"
        {:ok, %{reference | digest: nil, tag: tag}}

      {:error, reason} ->
        Error.result(
          :referrer_list,
          :invalid_reference,
          "subject digest is invalid",
          operation: :referrer_list,
          reference: reference,
          cause: reason
        )
    end
  end

  defp fallback_page(request_url, items, context, metadata) do
    with {:ok, canonical} <- Pagination.canonical_url(request_url) do
      {:ok,
       %Page{
         items: items,
         backend: __MODULE__,
         operation: :referrer_list,
         request_url: request_url,
         next_url: nil,
         context: %{context | pages_fetched: 1},
         metadata: metadata,
         visited: MapSet.new([canonical])
       }}
    end
  end

  defp catalog_reference(host, options) when is_binary(host) do
    case ping_url(host, options) do
      {:ok, url, authority, host_config} ->
        uri = URI.parse(url)

        {:ok,
         %Reference{
           scheme: uri.scheme,
           registry: authority,
           api_registry: host_config.hostname,
           path_prefix: host_config.path_prefix,
           host: host_config,
           repository: "",
           original: host
         }}

      {:error, %Error{} = error} ->
        {:error,
         %{
           error
           | stage: :repository_list,
             operation: :repository_list
         }}
    end
  end

  defp catalog_reference(host, _options) do
    Error.result(
      :repository_list,
      :invalid_reference,
      "registry host must be a string",
      operation: :repository_list,
      reference: host
    )
  end

  defp inline_blob(repository, descriptor, data, max_inline_bytes) do
    case Content.decode_inline_source(data, descriptor, max_inline_bytes) do
      {:ok, bytes} ->
        BlobReader.open(
          bytes,
          descriptor,
          inline_blob_metadata(repository, descriptor)
        )

      {:error, reason} ->
        inline_blob_error(reason, repository, descriptor, max_inline_bytes)
    end
  end

  defp remote_blob(repository, descriptor, options) do
    request =
      repository
      |> RequestBuilder.blob(descriptor, :infinity, :get)
      |> Map.put(:response_mode, :stream)

    case Fetch.request_raw(request, options, repository, {:blob, descriptor.digest}) do
      {:ok, %Response{status: 200} = response} ->
        with {:ok, metadata} <-
               blob_metadata(response, repository, descriptor, request, :blob_get),
             {:ok, source} <- blob_source(response, repository, descriptor, request),
             {:ok, reader} <- BlobReader.open(source, descriptor, metadata) do
          {:ok, reader}
        else
          {:error, %Error{} = error} ->
            close_response(response)
            {:error, error}
        end

      {:ok, %Response{} = response} ->
        close_response(response)
        status_error(:blob_get, request, response, repository, descriptor.digest)

      {:error, %Regc.Oci.Error{} = error} ->
        {:error,
         Error.from_oci(error,
           operation: :blob_get,
           method: :get,
           url: request.url
         )}
    end
  end

  defp head_blob(client, repository, descriptor, options, fallback) do
    if head_disabled?(client, repository) do
      if fallback,
        do: get_blob_metadata(repository, descriptor, options),
        else: blob_head_unsupported(repository, descriptor, nil)
    else
      request = RequestBuilder.blob(repository, descriptor, 0, :head)

      case Fetch.request_raw(request, options, repository, {:blob, descriptor.digest}) do
        {:ok, %Response{status: 200} = response} ->
          blob_metadata(response, repository, descriptor, request, :blob_head)

        {:ok, %Response{status: status}} when status in [405, 501] ->
          if fallback,
            do: get_blob_metadata(repository, descriptor, options),
            else: blob_head_unsupported(repository, descriptor, status)

        {:ok, %Response{} = response} ->
          status_error(:blob_head, request, response, repository, descriptor.digest)

        {:error, %Regc.Oci.Error{} = error} ->
          {:error,
           Error.from_oci(error,
             operation: :blob_head,
             method: :head,
             url: request.url
           )}
      end
    end
  end

  defp get_blob_metadata(repository, descriptor, options) do
    request =
      repository
      |> RequestBuilder.blob(descriptor, :infinity, :get)
      |> Map.put(:response_mode, :stream)

    case Fetch.request_raw(request, options, repository, {:blob, descriptor.digest}) do
      {:ok, %Response{status: 200} = response} ->
        result = blob_metadata(response, repository, descriptor, request, :blob_head)
        close_response(response)
        result

      {:ok, %Response{} = response} ->
        close_response(response)
        status_error(:blob_head, request, response, repository, descriptor.digest)

      {:error, %Regc.Oci.Error{} = error} ->
        {:error,
         Error.from_oci(error,
           operation: :blob_head,
           method: :get,
           url: request.url
         )}
    end
  end

  defp blob_metadata(response, repository, descriptor, request, operation) do
    header_digest = Map.get(response.headers, "docker-content-digest")

    with :ok <-
           validate_blob_header_digest(
             header_digest,
             descriptor,
             repository,
             request,
             operation
           ),
         {:ok, header_size} <-
           blob_content_length(
             response.headers,
             descriptor,
             repository,
             request,
             operation
           ) do
      {:ok,
       %BlobMetadata{
         repository: repository,
         digest: header_digest || descriptor.digest,
         size: header_size || descriptor.size,
         media_type: content_type(response.headers) || descriptor.media_type,
         status: response.status,
         headers: response.headers,
         metadata: Metadata.from_headers(response.headers)
       }}
    end
  end

  defp blob_source(
         %Response{body: %Reader{} = reader},
         _repository,
         _descriptor,
         _request
       ),
       do: {:ok, reader}

  defp blob_source(
         %Response{body: body} = response,
         _repository,
         _descriptor,
         _request
       )
       when is_binary(body) do
    close_response(response)
    {:ok, body}
  end

  defp blob_source(_response, repository, descriptor, request) do
    Error.result(
      :blob_get,
      :invalid_response,
      "transport returned an invalid streaming response",
      operation: :blob_get,
      method: :get,
      url: request.url,
      reference: repository,
      digest: descriptor.digest
    )
  end

  defp inline_blob_metadata(repository, descriptor) do
    %BlobMetadata{
      repository: repository,
      digest: descriptor.digest,
      size: descriptor.size,
      media_type: descriptor.media_type,
      status: nil,
      headers: %{},
      metadata: Metadata.from_headers(%{})
    }
  end

  defp normalize_repository(%Reference{} = repository, _options), do: {:ok, repository}

  defp normalize_repository(repository, options) when is_binary(repository) do
    parseable = ensure_repository_selector(repository)

    case Reference.parse(parseable, options) do
      {:ok, parsed} ->
        {:ok, %{parsed | tag: nil, digest: nil, original: repository}}

      {:error, %Regc.Oci.Error{} = error} ->
        {:error, Error.from_oci(error)}
    end
  end

  defp normalize_repository(repository, _options) do
    Error.result(
      :reference,
      :invalid_reference,
      "repository must be a string or reference",
      reference: repository
    )
  end

  defp ensure_repository_selector(repository) do
    unqualified =
      case String.split(repository, "://", parts: 2) do
        [_scheme, rest] -> rest
        [rest] -> rest
      end

    last_component = unqualified |> String.split("/") |> List.last()

    if String.contains?(repository, "@") or String.contains?(last_component, ":"),
      do: repository,
      else: repository <> ":latest"
  end

  defp normalize_descriptor(%Descriptor{} = descriptor, _max_inline_bytes),
    do: {:ok, descriptor}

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

  defp normalize_descriptor(descriptor, _max_inline_bytes) do
    Error.result(
      :blob,
      :invalid_descriptor,
      "blob descriptor is invalid",
      cause: descriptor
    )
  end

  defp validate_blob_header_digest(nil, _descriptor, _repository, _request, _operation),
    do: :ok

  defp validate_blob_header_digest(digest, descriptor, repository, request, operation) do
    case Digest.parse(digest) do
      {:ok, _algorithm, _encoded} ->
        if not Digest.same_algorithm?(digest, descriptor.digest) or
             Digest.equal?(digest, descriptor.digest) do
          :ok
        else
          Error.result(
            operation,
            :digest_mismatch,
            "blob digest metadata disagrees with its descriptor",
            operation: operation,
            method: request.method,
            url: request.url,
            reference: repository,
            digest: descriptor.digest,
            details: %{
              actual: digest,
              expected: descriptor.digest,
              source: :header
            }
          )
        end

      {:error, reason} ->
        Error.result(
          operation,
          :invalid_digest,
          "registry returned an invalid blob digest",
          operation: operation,
          method: request.method,
          url: request.url,
          reference: repository,
          digest: descriptor.digest,
          cause: reason
        )
    end
  end

  defp blob_content_length(headers, descriptor, repository, request, operation) do
    case Syntax.parse_content_length(headers) do
      {:ok, size} when size == descriptor.size ->
        {:ok, size}

      {:ok, size} ->
        Error.result(
          operation,
          :size_mismatch,
          "blob size metadata disagrees with its descriptor",
          operation: operation,
          method: request.method,
          url: request.url,
          reference: repository,
          digest: descriptor.digest,
          details: %{actual: size, expected: descriptor.size, source: :header}
        )

      :none ->
        {:ok, nil}

      :invalid ->
        Error.result(
          operation,
          :invalid_response,
          "registry returned an invalid Content-Length",
          operation: operation,
          method: request.method,
          url: request.url,
          reference: repository,
          digest: descriptor.digest
        )
    end
  end

  defp validate_blob_head_options(opts) do
    if is_boolean(Keyword.get(opts, :fallback, true)),
      do: :ok,
      else: Error.result(:blob_head, :invalid_option, "fallback must be a boolean")
  end

  defp validate_max_inline_bytes(:infinity), do: :ok

  defp validate_max_inline_bytes(value) when is_integer(value) and value >= 0,
    do: :ok

  defp validate_max_inline_bytes(_value) do
    Error.result(
      :blob_get,
      :invalid_option,
      "max_inline_bytes must be a non-negative integer or :infinity"
    )
  end

  defp inline_blob_error(reason, repository, descriptor, max_inline_bytes) do
    {code, message, details} =
      case reason do
        :invalid_data ->
          {:invalid_blob, "inline blob data is not valid Base64", %{}}

        :invalid_data_limit ->
          {:invalid_option, "max_inline_bytes is invalid", %{}}

        {:data_too_large, details} ->
          {:blob_too_large, "inline blob exceeds the configured byte limit", details}

        {:size_mismatch, details} ->
          {:size_mismatch, "inline blob size does not match its descriptor", details}

        {:digest_mismatch, details} ->
          {:digest_mismatch, "inline blob digest does not match its descriptor", details}
      end

    Error.result(:blob_verify, code, message,
      reference: repository,
      digest: descriptor.digest,
      details: Map.put(Map.new(details), :limit, max_inline_bytes)
    )
  end

  defp blob_head_unsupported(repository, descriptor, status) do
    Error.result(
      :blob_head,
      :head_unsupported,
      "registry does not support blob HEAD",
      operation: :blob_head,
      method: :head,
      reference: repository,
      digest: descriptor.digest,
      status: status
    )
  end

  defp close_response(%Response{close: close}) when is_function(close, 0) do
    _ = close.()
    :ok
  end

  defp close_response(_response), do: :ok

  defp resolve_head(
         client,
         reference,
         options,
         platform,
         platform_match,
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
            platform_match,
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
            platform_match,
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
         platform_match,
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
        platform_match,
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
         platform_match,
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
          platform_match,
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
         platform_match,
         require_digest,
         fallback,
         depth,
         seen,
         budget
       ) do
    descriptors = Enum.filter(index.manifests, &MediaType.supported_manifest?(&1.media_type))

    case Platform.select(descriptors, platform, reference, platform_match) do
      {:ok, descriptor} ->
        resolve_descriptor(
          client,
          reference,
          descriptor,
          options,
          platform,
          platform_match,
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
          platform_match,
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
         platform_match,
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
      platform_match,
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
         platform_match,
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
               platform_match,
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
    if head_disabled?(client, reference) do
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
         digest: reference.digest || (expected && expected.digest) || header_digest,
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
        401 ->
          {:unauthorized, "registry authentication is required", false}

        403 ->
          {:denied, "registry denied the request", false}

        404 when operation in [:blob_get, :blob_head] ->
          {:blob_not_found, "blob was not found", false}

        404 when operation == :tag_list ->
          {:repository_not_found, "repository was not found", false}

        404 when operation == :repository_list ->
          {:catalog_unsupported, "registry catalog is unavailable", false}

        404 when operation == :referrer_list ->
          {:referrers_unsupported, "registry referrers API is unavailable", false}

        404 ->
          {:manifest_not_found, "manifest was not found", false}

        405 when operation in [:tag_list, :repository_list, :referrer_list] ->
          {:unsupported_api, "registry does not support this listing operation", false}

        429 ->
          {:rate_limited, "registry rate limit was exceeded", true}

        status when status >= 500 ->
          {:registry_error, "registry returned HTTP #{status}", true}

        status ->
          {:registry_error, "registry returned HTTP #{status}", false}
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
    input =
      if String.match?(host, ~r/\Ahttps?:\/\//i),
        do: host,
        else: "https://" <> host

    with {:ok, raw_authority} <- extract_authority(input),
         {:ok, uri} <- URI.new(input),
         true <- uri.scheme in ["http", "https"] and is_binary(uri.host),
         true <-
           uri.path in [nil, "", "/"] and is_nil(uri.query) and
             is_nil(uri.fragment) and is_nil(uri.userinfo),
         {:ok, parsed_authority} <- Authority.parse(raw_authority),
         authority <- normalized_authority(parsed_authority, uri.scheme),
         :ok <- validate_plain_http(uri.scheme, authority, options, host),
         {:ok, resolved} <-
           Host.resolve(
             %Reference{
               scheme: uri.scheme,
               registry: authority,
               repository: "_ping",
               original: host
             },
             options.host_configs
           ),
         {:ok, endpoint} <-
           URI.new("#{resolved.scheme}://#{resolved.api_registry}") do
      normalized = %{
        endpoint
        | path: "/v2" <> (resolved.path_prefix || "") <> "/",
          query: nil,
          fragment: nil
      }

      {:ok, URI.to_string(normalized), authority, resolved.host}
    else
      {:error, %Error{}} = error ->
        error

      _invalid ->
        Error.result(:ping, :invalid_reference, "registry host is invalid", reference: host)
    end
  rescue
    _cause ->
      Error.result(:ping, :invalid_reference, "registry host is invalid", reference: host)
  end

  defp extract_authority(input) do
    case Regex.run(~r/\Ahttps?:\/\/([^\/?#]+)(?:[\/?#].*)?\z/i, input) do
      [_, authority] -> {:ok, authority}
      _invalid -> {:error, :invalid_authority}
    end
  end

  defp normalized_authority(%{host: host, port: port, kind: kind}, scheme) do
    host =
      case kind do
        :ipv6 -> "[#{String.downcase(host)}]"
        :hostname -> String.downcase(host)
      end

    if port in [nil, default_port_string(scheme)],
      do: host,
      else: "#{host}:#{port}"
  end

  defp default_port_string("https"), do: "443"
  defp default_port_string("http"), do: "80"

  defp validate_plain_http("http", authority, options, host) do
    if options.allow_insecure or Regc.Oci.Registry.Host.local?(authority) or
         Host.tls_disabled?(options.host_configs, authority) do
      :ok
    else
      Error.result(
        :ping,
        :invalid_reference,
        "plain HTTP requires allow_insecure: true",
        reference: host
      )
    end
  end

  defp validate_plain_http("https", _authority, _options, _host), do: :ok

  defp ping_request(url, host_config) do
    %Request{
      method: :get,
      url: url,
      response_mode: {:buffer, @ping_max_bytes},
      max_body_bytes: @ping_max_bytes,
      metadata: %{regc_host: host_config, logical_registry: host_config.name},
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

      Keyword.get(opts, :platform_match, :exact) not in [:exact, :compatible_best] ->
        Error.result(
          :manifest_head,
          :invalid_option,
          "platform_match must be :exact or :compatible_best"
        )

      true ->
        :ok
    end
  end

  defp head_disabled?(_client, %Reference{host: %Host{disable_head: disabled}}),
    do: disabled

  defp head_disabled?(client, %Reference{registry: registry}) do
    case Map.get(client.host_configs, String.downcase(registry)) do
      %Host{disable_head: disabled} -> disabled
      _other -> false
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

    with nil <-
           Enum.find(digests, fn {_source, digest} ->
             match?({:error, _reason}, Digest.parse(digest))
           end),
         nil <- conflicting_digest_group(digests) do
      :ok
    else
      {source, invalid_digest} ->
        Error.result(
          :manifest_head,
          :invalid_digest,
          "manifest digest metadata is invalid",
          operation: :manifest_head,
          method: :head,
          url: request.url,
          reference: reference,
          digest: invalid_digest,
          details: %{source: source}
        )

      conflicting when is_list(conflicting) ->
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

  defp conflicting_digest_group(digests) do
    digests
    |> Enum.group_by(fn {_source, digest} ->
      {:ok, algorithm, _encoded} = Digest.parse(digest)
      algorithm
    end)
    |> Enum.find_value(fn {_algorithm, sources} ->
      if Enum.uniq_by(sources, fn {_source, digest} -> digest end) |> length() > 1,
        do: sources
    end)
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
