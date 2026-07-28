defmodule Regc.Backend.Registry do
  @moduledoc false

  @behaviour Regc.Backend

  alias Regc.{Client, Error, Host, Page}
  alias Regc.Blob.Metadata, as: BlobMetadata
  alias Regc.Blob.Reader, as: BlobReader
  alias Regc.Blob.Upload
  alias Regc.Manifest.Metadata, as: ManifestMetadata
  alias Regc.Oci.{Content, Descriptor, Digest, Manifest, MediaType, Platform, Reference}
  alias Regc.Oci.Registry.{Authority, Fetch, RequestBuilder, Retry}
  alias Regc.Oci.Transport.{Failure, Reader, Request, Response}
  alias Regc.Oci.Transport.Http.Syntax
  alias Regc.Oci.Transport.Http.{Connector, Deadline, Redirect.TargetPolicy, RequestEncoder}
  alias Regc.Registry.{Metadata, Pagination, Ping}

  @manifest_head_options [:require_digest, :fallback, :platform_match]
  @manifest_put_options [:media_type]
  @blob_options [:fallback, :max_inline_bytes]
  @blob_put_options [:descriptor, :media_type, :mode, :chunk_size, :progress, :mount]
  @listing_options [:all, :page_size, :last, :max_pages, :max_page_bytes]
  @tag_delete_options [:fallback]
  @referrer_options [:artifact_type, :fallback] ++ @listing_options
  @default_max_pages 1_000
  @oci_index "application/vnd.oci.image.index.v1+json"
  @ping_max_bytes 64 * 1024
  @blob_media_type "application/octet-stream"
  @default_blob_chunk_size 4 * 1024 * 1024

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
  def manifest_put(%Client{} = client, reference, manifest, opts) when is_list(opts) do
    {put_opts, transport_opts} = Keyword.split(opts, @manifest_put_options)

    with {:ok, options} <- client_options(client, transport_opts),
         {:ok, reference} <- normalize_reference(reference, options),
         {:ok, body, media_type, expected} <- manifest_payload(manifest, put_opts),
         :ok <- validate_manifest_put_body(body, media_type, expected, reference, options),
         request <- manifest_put_request(reference, body, media_type, options),
         {:ok, response} <-
           write_request(
             request,
             write_options(options, [:pull, :push]),
             reference,
             :manifest,
             :manifest_put
           ) do
      result =
        if response.status == 201 do
          manifest_put_metadata(response, request, reference, body, media_type)
        else
          status_error(:manifest_put, request, response, reference, reference.digest)
        end

      close_response(response)
      result
    end
  end

  @impl Regc.Backend
  def manifest_delete(%Client{} = client, reference, opts) when is_list(opts) do
    with {:ok, options} <- client_options(client, opts),
         {:ok, reference} <- normalize_reference(reference, options),
         :ok <- require_manifest_digest(reference),
         request <-
           reference
           |> RequestBuilder.manifest(@ping_max_bytes, :delete)
           |> Map.put(:retry_policy, :idempotent),
         {:ok, response} <-
           write_request(
             request,
             write_options(options, [:pull, :push, :delete]),
             reference,
             :manifest,
             :manifest_delete
           ) do
      result =
        if response.status == 202,
          do: :ok,
          else:
            status_error(
              :manifest_delete,
              request,
              response,
              reference,
              reference.digest
            )

      close_response(response)
      result
    end
  end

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
  def blob_put(%Client{} = client, repository, source, opts) when is_list(opts) do
    {put_opts, transport_opts} = Keyword.split(opts, @blob_put_options)

    with {:ok, config} <- blob_put_config(put_opts),
         {:ok, options} <- client_options(client, transport_opts),
         {:ok, repository} <- normalize_repository(repository, options),
         {:ok, source} <- normalize_blob_source(source, config, repository),
         :ok <- notify_progress(config.progress, :started, source.descriptor, 0),
         result <-
           put_blob_source(
             client,
             repository,
             source,
             config,
             transport_opts,
             options
           ) do
      finish_blob_put_progress(result, config.progress, source.descriptor)
    end
  end

  @impl Regc.Backend
  def blob_mount(%Client{} = client, target, source, descriptor, opts)
      when is_list(opts) do
    with {:ok, options} <- client_options(client, opts),
         {:ok, target} <- normalize_repository(target, options),
         {:ok, source} <- normalize_repository(source, options),
         :ok <- same_mount_registry(target, source),
         {:ok, descriptor} <- normalize_descriptor(descriptor, :infinity) do
      case mount_or_upload(target, source, descriptor, options) do
        :mounted ->
          :ok

        {:upload, upload} ->
          _ = cancel_upload(upload, options)

          Error.result(
            :blob_mount,
            :mount_unsupported,
            "registry did not complete the blob mount",
            operation: :blob_mount,
            reference: target,
            digest: descriptor.digest,
            details: %{uuid: upload.uuid}
          )

        {:error, %Error{}} = error ->
          error
      end
    end
  end

  @impl Regc.Backend
  def blob_delete(%Client{} = client, repository, descriptor, opts)
      when is_list(opts) do
    with {:ok, options} <- client_options(client, opts),
         {:ok, repository} <- normalize_repository(repository, options),
         {:ok, descriptor} <- normalize_descriptor(descriptor, :infinity),
         request <-
           repository
           |> RequestBuilder.blob(descriptor, @ping_max_bytes, :delete)
           |> Map.put(:retry_policy, :idempotent),
         {:ok, response} <-
           write_request(
             request,
             write_options(options, [:pull, :push, :delete]),
             repository,
             {:blob, descriptor.digest},
             :blob_delete
           ) do
      result =
        if response.status == 202,
          do: :ok,
          else:
            status_error(
              :blob_delete,
              request,
              response,
              repository,
              descriptor.digest
            )

      close_response(response)
      result
    end
  end

  @impl Regc.Backend
  def blob_upload_start(%Client{} = client, repository, opts) when is_list(opts) do
    with {:ok, options} <- client_options(client, opts),
         {:ok, repository} <- normalize_repository(repository, options) do
      start_upload_session(repository, options)
    end
  end

  @impl Regc.Backend
  def blob_upload_status(%Client{} = client, %Upload{} = upload, opts)
      when is_list(opts) do
    with :ok <- active_upload(upload, :blob_upload_status),
         {:ok, options} <- client_options(client, opts),
         request <- upload_request(upload, :get, :none),
         {:ok, response} <-
           write_request(
             request,
             write_options(options, [:pull, :push]),
             upload.endpoint,
             {:blob, ""},
             :blob_upload_status
           ) do
      result =
        if response.status == 204,
          do: update_upload(response, request, upload, options, upload.offset),
          else:
            status_error(
              :blob_upload_status,
              request,
              response,
              upload.repository,
              nil
            )

      close_response(response)
      result
    end
  end

  @impl Regc.Backend
  def blob_upload_chunk(%Client{} = client, %Upload{} = upload, chunk, opts)
      when is_list(opts) do
    {chunk_opts, transport_opts} = Keyword.split(opts, [:offset])
    offset = Keyword.get(chunk_opts, :offset, upload.offset)

    with :ok <- active_upload(upload, :blob_upload_chunk),
         :ok <- validate_upload_offset(offset, upload),
         {:ok, body} <- upload_chunk_body(chunk, upload),
         :ok <- validate_nonempty_chunk(body, upload),
         {:ok, options} <- client_options(client, transport_opts),
         request <- upload_chunk_request(upload, body, offset),
         {:ok, response} <-
           write_request(
             request,
             write_options(options, [:pull, :push]),
             upload.endpoint,
             {:blob, ""},
             :blob_upload_chunk
           ) do
      expected_offset = offset + byte_size(body)

      result =
        cond do
          response.status == 202 ->
            with {:ok, updated} <-
                   update_upload(
                     response,
                     request,
                     upload,
                     options,
                     expected_offset
                   ),
                 :ok <-
                   validate_server_upload_offset(
                     updated.offset,
                     expected_offset,
                     upload,
                     request
                   ) do
              {:ok, updated}
            end

          response.status == 201 ->
            with {:ok, updated} <-
                   update_upload(
                     response,
                     request,
                     upload,
                     options,
                     expected_offset
                   ) do
              {:ok, %{updated | status: :complete}}
            end

          true ->
            status_error(
              :blob_upload_chunk,
              request,
              response,
              upload.repository,
              nil
            )
        end

      close_response(response)
      result
    end
  end

  @impl Regc.Backend
  def blob_upload_finalize(%Client{} = client, %Upload{} = upload, digest, opts)
      when is_list(opts) do
    {finalize_opts, transport_opts} = Keyword.split(opts, [:media_type, :size])
    media_type = Keyword.get(finalize_opts, :media_type, @blob_media_type)
    size = Keyword.get(finalize_opts, :size, upload.offset)

    with :ok <- active_upload(upload, :blob_upload_finalize),
         :ok <- validate_upload_digest(digest, upload),
         :ok <- validate_finalize_size(size, upload),
         :ok <- validate_blob_media_type(media_type, upload),
         {:ok, options} <- client_options(client, transport_opts),
         request <- upload_finalize_request(upload, digest),
         {:ok, response} <-
           write_request(
             request,
             write_options(options, [:pull, :push]),
             upload.endpoint,
             {:blob, digest},
             :blob_upload_finalize
           ) do
      result =
        if response.status in [201, 204] do
          with :ok <-
                 validate_uploaded_digest_header(
                   response,
                   digest,
                   upload,
                   request,
                   :blob_upload_finalize
                 ) do
            {:ok,
             %Descriptor{
               media_type: media_type,
               digest: digest,
               size: size
             }}
          end
        else
          status_error(
            :blob_upload_finalize,
            request,
            response,
            upload.repository,
            digest
          )
        end

      close_response(response)
      result
    end
  end

  @impl Regc.Backend
  def blob_upload_cancel(%Client{} = client, %Upload{} = upload, opts)
      when is_list(opts) do
    with :ok <- active_upload(upload, :blob_upload_cancel),
         {:ok, options} <- client_options(client, opts),
         request <-
           upload
           |> upload_request(:delete, :none)
           |> Map.put(:retry_policy, :idempotent),
         {:ok, response} <-
           write_request(
             request,
             write_options(options, [:pull, :push, :delete]),
             upload.endpoint,
             {:blob, ""},
             :blob_upload_cancel
           ) do
      result =
        if response.status == 202,
          do: :ok,
          else:
            status_error(
              :blob_upload_cancel,
              request,
              response,
              upload.repository,
              nil
            )

      close_response(response)
      result
    end
  end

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
  def tag_delete(%Client{} = client, reference, opts) when is_list(opts) do
    {delete_opts, transport_opts} = Keyword.split(opts, @tag_delete_options)
    fallback = Keyword.get(delete_opts, :fallback, true)

    with :ok <- validate_tag_delete_fallback(fallback),
         {:ok, options} <- client_options(client, transport_opts),
         {:ok, reference} <- normalize_reference(reference, options),
         :ok <- require_tag(reference) do
      case direct_tag_delete(reference, options) do
        :ok ->
          :ok

        {:error, %Error{}} = error when not fallback ->
          error

        {:error, %Error{}} ->
          fallback_tag_delete(client, reference, transport_opts)
      end
    end
  end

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

  defp normalize_descriptor(%Descriptor{} = descriptor, max_inline_bytes) do
    descriptor
    |> descriptor_validation_document()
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

  defp normalize_descriptor(descriptor, _max_inline_bytes) do
    Error.result(
      :blob,
      :invalid_descriptor,
      "blob descriptor is invalid",
      cause: descriptor
    )
  end

  defp descriptor_validation_document(descriptor) do
    %{
      "mediaType" => descriptor.media_type,
      "digest" => descriptor.digest,
      "size" => descriptor.size,
      "urls" => descriptor.urls,
      "data" => descriptor.data,
      "platform" => descriptor_platform_document(descriptor.platform),
      "artifactType" => descriptor.artifact_type,
      "annotations" => descriptor.annotations
    }
  end

  defp descriptor_platform_document(nil), do: nil

  defp descriptor_platform_document(platform) when is_map(platform),
    do: Regc.Oci.Platform.Normalizer.document(platform)

  defp descriptor_platform_document(platform), do: platform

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
    descriptors =
      Enum.filter(index.manifests, &MediaType.image_graph_manifest?(&1.media_type))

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

  defp manifest_payload(%Manifest{raw: body, descriptor: %Descriptor{} = descriptor}, opts)
       when is_binary(body) do
    configured = Keyword.get(opts, :media_type)

    if is_nil(configured) or configured == descriptor.media_type do
      {:ok, body, descriptor.media_type, descriptor}
    else
      Error.result(
        :manifest_put,
        :invalid_option,
        "media_type does not match the manifest descriptor",
        cause: {:invalid_option, :media_type}
      )
    end
  end

  defp manifest_payload(body, opts) when is_binary(body) do
    case Keyword.get(opts, :media_type) do
      media_type when is_binary(media_type) ->
        {:ok, body, media_type, nil}

      _missing ->
        Error.result(
          :manifest_put,
          :invalid_option,
          "media_type is required for raw manifest bytes",
          cause: {:invalid_option, :media_type}
        )
    end
  end

  defp manifest_payload(document, opts) when is_map(document) do
    media_type =
      Keyword.get(opts, :media_type) ||
        Map.get(document, "mediaType") ||
        Map.get(document, :mediaType) ||
        Map.get(document, :media_type)

    if is_binary(media_type) do
      encode_manifest_document(document, media_type)
    else
      Error.result(
        :manifest_put,
        :invalid_option,
        "media_type is required for a manifest map",
        cause: {:invalid_option, :media_type}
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

  defp encode_manifest_document(document, media_type) do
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

  defp validate_manifest_put_body(body, media_type, expected, reference, options) do
    with :ok <- validate_manifest_media_type(media_type, reference),
         :ok <- validate_manifest_put_size(body, options.max_manifest_bytes, reference),
         :ok <- validate_expected_manifest_size(body, expected, reference),
         :ok <-
           validate_manifest_put_digest(body, expected && expected.digest, :descriptor, reference),
         :ok <- validate_manifest_put_digest(body, reference.digest, :reference, reference) do
      :ok
    end
  end

  defp validate_manifest_media_type(media_type, _reference) do
    if Descriptor.media_type_valid?(media_type) do
      :ok
    else
      Error.result(
        :manifest_put,
        :unsupported_media_type,
        "manifest media type is invalid",
        details: %{media_type: media_type}
      )
    end
  end

  defp validate_manifest_put_size(body, limit, _reference)
       when limit == :infinity or byte_size(body) <= limit,
       do: :ok

  defp validate_manifest_put_size(body, limit, reference) do
    Error.result(
      :manifest_put,
      :manifest_too_large,
      "manifest exceeds the configured byte limit",
      reference: reference,
      details: %{actual: byte_size(body), limit: limit}
    )
  end

  defp validate_expected_manifest_size(_body, nil, _reference), do: :ok

  defp validate_expected_manifest_size(body, %Descriptor{size: size}, _reference)
       when byte_size(body) == size,
       do: :ok

  defp validate_expected_manifest_size(body, %Descriptor{size: size}, reference) do
    Error.result(
      :manifest_put,
      :size_mismatch,
      "manifest size does not match its descriptor",
      reference: reference,
      details: %{actual: byte_size(body), expected: size}
    )
  end

  defp validate_manifest_put_digest(_body, nil, _source, _reference), do: :ok

  defp validate_manifest_put_digest(body, digest, source, reference) do
    case Digest.compute_for(body, digest) do
      {:ok, actual} when actual == digest ->
        :ok

      {:ok, actual} ->
        Error.result(
          :manifest_put,
          :digest_mismatch,
          "manifest digest does not match #{source}",
          reference: reference,
          digest: digest,
          details: %{actual: actual, expected: digest, source: source}
        )

      {:error, reason} ->
        Error.result(
          :manifest_put,
          :invalid_digest,
          "manifest #{source} digest is invalid",
          reference: reference,
          digest: digest,
          cause: reason,
          details: %{source: source}
        )
    end
  end

  defp manifest_put_request(reference, body, media_type, options) do
    request = RequestBuilder.manifest(reference, @ping_max_bytes, :put)

    headers =
      request.headers
      |> Enum.reject(fn {name, _value} ->
        String.downcase(to_string(name)) in ["accept", "content-type"]
      end)
      |> then(&[{"content-type", media_type} | &1])

    %{
      request
      | body: {:iodata, body},
        content_length: byte_size(body),
        headers: headers,
        max_body_bytes: min_response_limit(options.max_manifest_bytes),
        response_mode: {:buffer, min_response_limit(options.max_manifest_bytes)},
        retry_policy: :idempotent
    }
  end

  defp manifest_put_metadata(response, request, reference, body, media_type) do
    header_digest = Map.get(response.headers, "docker-content-digest")

    with {:ok, digest} <- manifest_response_digest(header_digest, body, reference, request) do
      {:ok,
       %ManifestMetadata{
         reference: reference,
         digest: digest,
         size: byte_size(body),
         media_type: media_type,
         status: response.status,
         verified_body?: true,
         headers: response.headers,
         metadata: Metadata.from_headers(response.headers)
       }}
    end
  end

  defp manifest_response_digest(nil, body, _reference, _request),
    do: {:ok, Digest.compute(body)}

  defp manifest_response_digest(digest, body, reference, request) do
    case Digest.compute_for(body, digest) do
      {:ok, actual} when actual == digest ->
        {:ok, digest}

      {:ok, actual} ->
        Error.result(
          :manifest_put,
          :digest_mismatch,
          "registry returned a digest that does not match the uploaded manifest",
          operation: :manifest_put,
          method: :put,
          url: request.url,
          reference: reference,
          digest: digest,
          details: %{actual: actual, expected: digest, source: :header}
        )

      {:error, reason} ->
        Error.result(
          :manifest_put,
          :invalid_digest,
          "registry returned an invalid manifest digest",
          operation: :manifest_put,
          method: :put,
          url: request.url,
          reference: reference,
          digest: digest,
          cause: reason
        )
    end
  end

  defp require_manifest_digest(%Reference{digest: digest}) when is_binary(digest), do: :ok

  defp require_manifest_digest(reference) do
    Error.result(
      :manifest_delete,
      :digest_required,
      "manifest deletion requires a digest reference",
      operation: :manifest_delete,
      reference: reference
    )
  end

  defp write_options(options, actions), do: %{options | auth_actions: actions}

  defp write_request(request, options, reference, subject, operation) do
    case Fetch.request_raw(request, options, reference, subject) do
      {:ok, %Response{} = response} ->
        {:ok, response}

      {:error, %Regc.Oci.Error{} = error} ->
        {:error,
         Error.from_oci(error,
           operation: operation,
           method: request.method,
           url: request.url
         )}
    end
  end

  defp min_response_limit(:infinity), do: @ping_max_bytes
  defp min_response_limit(limit), do: min(limit, @ping_max_bytes)

  defp blob_put_config(opts) do
    mode = Keyword.get(opts, :mode, :auto)
    chunk_size = Keyword.get(opts, :chunk_size, @default_blob_chunk_size)
    progress = Keyword.get(opts, :progress)
    mount = Keyword.get(opts, :mount, true)
    media_type = Keyword.get(opts, :media_type)

    with :ok <- validate_blob_put_mode(mode),
         :ok <- validate_blob_chunk_size(chunk_size),
         :ok <- validate_progress_callback(progress),
         :ok <- validate_blob_mount_option(mount),
         {:ok, descriptor} <- optional_blob_descriptor(Keyword.get(opts, :descriptor)),
         {:ok, media_type} <- blob_put_media_type(media_type, descriptor) do
      {:ok,
       %{
         mode: mode,
         chunk_size: chunk_size,
         progress: progress,
         mount: mount,
         descriptor: descriptor,
         media_type: media_type
       }}
    end
  end

  defp validate_blob_put_mode(mode) when mode in [:auto, :monolithic, :chunked], do: :ok

  defp validate_blob_put_mode(_mode),
    do:
      Error.result(
        :blob_put,
        :invalid_option,
        "mode must be auto, monolithic, or chunked",
        cause: {:invalid_option, :mode}
      )

  defp validate_blob_chunk_size(size) when is_integer(size) and size > 0, do: :ok

  defp validate_blob_chunk_size(_size),
    do:
      Error.result(
        :blob_put,
        :invalid_option,
        "chunk_size must be a positive integer",
        cause: {:invalid_option, :chunk_size}
      )

  defp validate_progress_callback(nil), do: :ok
  defp validate_progress_callback(callback) when is_function(callback, 1), do: :ok

  defp validate_progress_callback(_callback),
    do:
      Error.result(
        :blob_put,
        :invalid_option,
        "progress must be an arity-one function",
        cause: {:invalid_option, :progress}
      )

  defp validate_blob_mount_option(value) when is_boolean(value), do: :ok

  defp validate_blob_mount_option(_value),
    do:
      Error.result(
        :blob_put,
        :invalid_option,
        "mount must be a boolean",
        cause: {:invalid_option, :mount}
      )

  defp optional_blob_descriptor(nil), do: {:ok, nil}
  defp optional_blob_descriptor(descriptor), do: normalize_descriptor(descriptor, :infinity)

  defp blob_put_media_type(nil, %Descriptor{media_type: media_type}),
    do: {:ok, media_type}

  defp blob_put_media_type(nil, nil), do: {:ok, @blob_media_type}

  defp blob_put_media_type(media_type, %Descriptor{media_type: descriptor_media_type})
       when media_type == descriptor_media_type,
       do: {:ok, media_type}

  defp blob_put_media_type(media_type, %Descriptor{}) when is_binary(media_type) do
    Error.result(
      :blob_put,
      :invalid_option,
      "media_type does not match the blob descriptor",
      cause: {:invalid_option, :media_type}
    )
  end

  defp blob_put_media_type(media_type, nil) when is_binary(media_type) do
    if Descriptor.media_type_valid?(media_type),
      do: {:ok, media_type},
      else:
        Error.result(
          :blob_put,
          :invalid_option,
          "media_type must be a valid media type",
          cause: {:invalid_option, :media_type}
        )
  end

  defp blob_put_media_type(_media_type, _descriptor) do
    Error.result(
      :blob_put,
      :invalid_option,
      "media_type must be a valid media type",
      cause: {:invalid_option, :media_type}
    )
  end

  defp normalize_blob_source(source, config, repository) when is_binary(source) do
    binary_blob_source(source, config, repository)
  end

  defp normalize_blob_source({:iodata, data}, config, repository) do
    try do
      data
      |> IO.iodata_to_binary()
      |> binary_blob_source(config, repository)
    rescue
      cause -> invalid_blob_source(repository, cause)
    end
  end

  defp normalize_blob_source({:stream, enumerable}, config, repository) do
    if Enumerable.impl_for(enumerable) do
      {:ok,
       %{
         kind: :stream,
         enumerable: enumerable,
         descriptor: config.descriptor,
         media_type: config.media_type,
         replayable?: false
       }}
    else
      invalid_blob_source(repository, :not_enumerable)
    end
  end

  defp normalize_blob_source({:factory, factory}, config, _repository)
       when is_function(factory, 0) do
    {:ok,
     %{
       kind: :factory,
       factory: factory,
       descriptor: config.descriptor,
       media_type: config.media_type,
       replayable?: true
     }}
  end

  defp normalize_blob_source(_source, _config, repository),
    do: invalid_blob_source(repository, :invalid_source)

  defp binary_blob_source(body, config, repository) do
    descriptor =
      config.descriptor ||
        %Descriptor{
          media_type: config.media_type,
          digest: Digest.compute(body),
          size: byte_size(body)
        }

    with :ok <- verify_blob_source_size(body, descriptor, repository),
         :ok <- verify_blob_source_digest(body, descriptor, repository) do
      {:ok,
       %{
         kind: :binary,
         body: body,
         descriptor: descriptor,
         media_type: descriptor.media_type,
         replayable?: true
       }}
    end
  end

  defp verify_blob_source_size(body, %Descriptor{size: size}, _repository)
       when byte_size(body) == size,
       do: :ok

  defp verify_blob_source_size(body, descriptor, repository) do
    Error.result(
      :blob_put,
      :size_mismatch,
      "blob source size does not match its descriptor",
      reference: repository,
      digest: descriptor.digest,
      details: %{actual: byte_size(body), expected: descriptor.size}
    )
  end

  defp verify_blob_source_digest(body, descriptor, repository) do
    case Digest.compute_for(body, descriptor.digest) do
      {:ok, actual} when actual == descriptor.digest ->
        :ok

      {:ok, actual} ->
        Error.result(
          :blob_put,
          :digest_mismatch,
          "blob source digest does not match its descriptor",
          reference: repository,
          digest: descriptor.digest,
          details: %{actual: actual, expected: descriptor.digest}
        )

      {:error, reason} ->
        Error.result(
          :blob_put,
          :invalid_digest,
          "blob descriptor digest is invalid",
          reference: repository,
          digest: descriptor.digest,
          cause: reason
        )
    end
  end

  defp invalid_blob_source(repository, cause) do
    Error.result(
      :blob_put,
      :invalid_body,
      "blob source must be binary, iodata, a stream, or a factory",
      reference: repository,
      cause: cause
    )
  end

  defp put_blob_source(client, repository, source, config, transport_opts, options) do
    case begin_blob_put(repository, source, config, options) do
      {:mounted, descriptor} ->
        with :ok <- notify_progress(config.progress, :skipped, descriptor, descriptor.size) do
          {:ok, descriptor}
        end

      {:upload, upload} ->
        upload_blob_source(
          client,
          upload,
          source,
          config,
          transport_opts,
          options
        )

      {:error, %Error{}} = error ->
        error
    end
  end

  defp begin_blob_put(
         repository,
         %{descriptor: %Descriptor{} = descriptor},
         %{mount: true},
         options
       ) do
    case anonymous_mount_or_upload(repository, descriptor, options) do
      :mounted -> {:mounted, descriptor}
      {:upload, upload} -> {:upload, upload}
      {:error, %Error{}} -> plain_upload(repository, options)
    end
  end

  defp begin_blob_put(repository, _source, _config, options),
    do: plain_upload(repository, options)

  defp plain_upload(repository, options) do
    case start_upload_session(repository, options) do
      {:ok, upload} -> {:upload, upload}
      {:error, %Error{}} = error -> error
    end
  end

  defp start_upload_session(repository, options) do
    request =
      repository
      |> RequestBuilder.upload(@ping_max_bytes)
      |> Map.put(:retry_policy, :never)

    case write_request(
           request,
           write_options(options, [:pull, :push]),
           repository,
           {:blob, ""},
           :blob_upload_start
         ) do
      {:ok, %Response{status: 202} = response} ->
        result = upload_from_response(response, request, repository, options, 0)
        close_response(response)
        result

      {:ok, %Response{} = response} ->
        error = status_error(:blob_upload_start, request, response, repository, nil)
        close_response(response)
        error

      {:error, %Error{}} = error ->
        error
    end
  end

  defp anonymous_mount_or_upload(repository, descriptor, options) do
    request =
      repository
      |> RequestBuilder.upload(
        @ping_max_bytes,
        :post,
        mount: descriptor.digest
      )
      |> Map.put(:retry_policy, :never)

    case write_request(
           request,
           write_options(options, [:pull, :push]),
           repository,
           {:blob, descriptor.digest},
           :blob_mount
         ) do
      {:ok, %Response{status: 201} = response} ->
        close_response(response)
        :mounted

      {:ok, %Response{status: 202} = response} ->
        result =
          case upload_from_response(response, request, repository, options, 0) do
            {:ok, upload} -> {:upload, upload}
            {:error, %Error{}} = error -> error
          end

        close_response(response)
        result

      {:ok, %Response{} = response} ->
        close_response(response)

        Error.result(
          :blob_mount,
          :mount_unsupported,
          "registry did not accept the anonymous blob mount",
          status: response.status,
          reference: repository,
          digest: descriptor.digest
        )

      {:error, %Error{}} = error ->
        error
    end
  end

  defp upload_blob_source(client, upload, source, config, transport_opts, options) do
    case effective_blob_put_mode(config.mode, source) do
      :monolithic ->
        case monolithic_upload(upload, source, options) do
          {:ok, descriptor} ->
            {:ok, descriptor}

          {:error, %Error{}} when config.mode == :auto and source.replayable? ->
            _ = cancel_upload(upload, options)

            case start_upload_session(upload.repository, options) do
              {:ok, fresh_upload} ->
                chunked_upload(
                  client,
                  fresh_upload,
                  source,
                  config,
                  transport_opts,
                  options
                )

              {:error, %Error{}} = fresh_error ->
                fresh_error
            end

          {:error, %Error{}} = error ->
            _ = cancel_upload(upload, options)
            error
        end

      :chunked ->
        chunked_upload(
          client,
          upload,
          source,
          config,
          transport_opts,
          options
        )
    end
  end

  defp effective_blob_put_mode(:auto, %{kind: :binary}), do: :monolithic
  defp effective_blob_put_mode(:auto, _source), do: :chunked
  defp effective_blob_put_mode(mode, _source), do: mode

  defp monolithic_upload(_upload, %{descriptor: nil}, _options) do
    Error.result(
      :blob_put,
      :descriptor_required,
      "monolithic blob upload requires a known descriptor"
    )
  end

  defp monolithic_upload(upload, source, options) do
    descriptor = source.descriptor

    with {:ok, body} <- monolithic_body(source, upload.repository) do
      request =
        upload_monolithic_request(
          upload,
          descriptor.digest,
          body,
          descriptor.size
        )

      case write_request(
             request,
             write_options(options, [:pull, :push]),
             upload.endpoint,
             {:blob, descriptor.digest},
             :blob_put
           ) do
        {:ok, %Response{status: status} = response} when status in [201, 204] ->
          result =
            with :ok <-
                   validate_uploaded_digest_header(
                     response,
                     descriptor.digest,
                     upload,
                     request,
                     :blob_put
                   ) do
              {:ok, descriptor}
            end

          close_response(response)
          result

        {:ok, %Response{} = response} ->
          error =
            status_error(
              :blob_put,
              request,
              response,
              upload.repository,
              descriptor.digest
            )

          close_response(response)
          error

        {:error, %Error{}} = error ->
          error
      end
    end
  end

  defp monolithic_body(%{kind: :binary, body: body}, _repository),
    do: {:ok, {:iodata, body}}

  defp monolithic_body(%{kind: :stream, enumerable: enumerable}, _repository),
    do: {:ok, {:stream, enumerable}}

  defp monolithic_body(%{kind: :factory, factory: factory}, _repository),
    do: {:ok, {:factory, factory}}

  defp upload_monolithic_request(upload, digest, body, size) do
    request = upload_request(upload, :put, :none)
    uri = append_digest_query(request.url, digest)

    %{
      request
      | url: uri,
        body: body,
        content_length: size,
        retry_policy: if(Request.replayable?(body), do: :idempotent, else: :never),
        headers: [{"content-type", @blob_media_type} | request.headers]
    }
  end

  defp chunked_upload(client, upload, source, config, transport_opts, options) do
    config = effective_blob_chunk_config(config, upload)

    result =
      with {:ok, enumerable} <- source_enumerable(source, upload.repository),
           {:ok, algorithm} <- source_digest_algorithm(source, upload.repository) do
        state = %{
          upload: upload,
          pending: "",
          hash: :crypto.hash_init(algorithm),
          algorithm: algorithm,
          bytes: 0
        }

        with {:ok, state} <-
               reduce_blob_source(
                 enumerable,
                 state,
                 client,
                 source,
                 config,
                 transport_opts
               ),
             {:ok, state} <-
               flush_blob_source(state, client, config, transport_opts) do
          complete_chunked_upload(
            client,
            state,
            source,
            upload.repository,
            transport_opts
          )
        else
          {:error, %Error{} = error, %Upload{} = latest_upload} ->
            {:error, error, latest_upload}
        end
      else
        {:error, %Error{} = error} ->
          {:error, error, upload}
      end

    case result do
      {:ok, %Descriptor{}} = success ->
        success

      {:error, %Error{} = error, %Upload{} = latest_upload} ->
        _ = cancel_upload(latest_upload, options)
        {:error, error}
    end
  rescue
    cause ->
      _ = cancel_upload(upload, options)

      Error.result(
        :blob_put,
        :source_error,
        "blob source failed during upload",
        reference: upload.repository,
        cause: cause
      )
  catch
    kind, cause ->
      _ = cancel_upload(upload, options)

      Error.result(
        :blob_put,
        :source_error,
        "blob source failed during upload",
        reference: upload.repository,
        cause: {kind, cause}
      )
  end

  defp effective_blob_chunk_config(
         config,
         %Upload{min_chunk_size: minimum}
       )
       when is_integer(minimum) and minimum > config.chunk_size,
       do: %{config | chunk_size: minimum}

  defp effective_blob_chunk_config(config, _upload), do: config

  defp source_enumerable(%{kind: :binary, body: body}, _repository),
    do: {:ok, [body]}

  defp source_enumerable(%{kind: :stream, enumerable: enumerable}, _repository),
    do: {:ok, enumerable}

  defp source_enumerable(%{kind: :factory, factory: factory}, repository) do
    enumerable = factory.()

    if Enumerable.impl_for(enumerable),
      do: {:ok, enumerable},
      else: invalid_blob_source(repository, :factory_not_enumerable)
  rescue
    cause -> invalid_blob_source(repository, {:factory, cause})
  catch
    kind, cause -> invalid_blob_source(repository, {:factory, {kind, cause}})
  end

  defp source_digest_algorithm(%{descriptor: %Descriptor{digest: digest}}, repository) do
    case Digest.parse(digest) do
      {:ok, algorithm, _encoded} -> {:ok, algorithm}
      {:error, reason} -> invalid_blob_source(repository, reason)
    end
  end

  defp source_digest_algorithm(_source, _repository), do: {:ok, :sha256}

  defp reduce_blob_source(enumerable, state, client, source, config, transport_opts) do
    Enum.reduce_while(enumerable, {:ok, state}, fn chunk, {:ok, state} ->
      case consume_blob_source_chunk(
             chunk,
             state,
             client,
             source,
             config,
             transport_opts
           ) do
        {:ok, next_state} ->
          {:cont, {:ok, next_state}}

        {:error, %Error{} = error, %Upload{} = latest_upload} ->
          {:halt, {:error, error, latest_upload}}

        {:error, %Error{} = error} ->
          {:halt, {:error, error, state.upload}}
      end
    end)
  end

  defp consume_blob_source_chunk(chunk, state, client, source, config, transport_opts) do
    with {:ok, body} <- enumerable_chunk(chunk, state.upload.repository),
         bytes = state.bytes + byte_size(body),
         :ok <- ensure_source_size(bytes, source, state.upload.repository),
         state = %{
           state
           | hash: :crypto.hash_update(state.hash, body),
             bytes: bytes
         } do
      send_complete_chunks(
        state.pending <> body,
        %{state | pending: ""},
        client,
        config,
        transport_opts
      )
    end
  end

  defp enumerable_chunk(chunk, repository) do
    {:ok, IO.iodata_to_binary(chunk)}
  rescue
    cause -> invalid_blob_source(repository, {:chunk, cause})
  end

  defp ensure_source_size(bytes, %{descriptor: %Descriptor{size: size}}, repository)
       when bytes > size do
    Error.result(
      :blob_put,
      :size_mismatch,
      "blob source is larger than its descriptor",
      reference: repository,
      details: %{actual: bytes, expected: size}
    )
  end

  defp ensure_source_size(_bytes, _source, _repository), do: :ok

  defp send_complete_chunks(data, state, client, config, transport_opts)
       when byte_size(data) >= config.chunk_size do
    chunk = binary_part(data, 0, config.chunk_size)
    rest = binary_part(data, config.chunk_size, byte_size(data) - config.chunk_size)

    case blob_upload_chunk(client, state.upload, chunk, transport_opts) do
      {:ok, upload} ->
        case notify_progress(config.progress, :active, nil, upload.offset) do
          :ok ->
            send_complete_chunks(
              rest,
              %{state | upload: upload},
              client,
              config,
              transport_opts
            )

          {:error, %Error{} = error} ->
            {:error, error, upload}
        end

      {:error, %Error{} = error} ->
        {:error, error, state.upload}
    end
  end

  defp send_complete_chunks(data, state, _client, _config, _transport_opts),
    do: {:ok, %{state | pending: data}}

  defp flush_blob_source(%{pending: ""} = state, _client, _config, _transport_opts),
    do: {:ok, state}

  defp flush_blob_source(state, client, config, transport_opts) do
    case blob_upload_chunk(
           client,
           state.upload,
           state.pending,
           transport_opts
         ) do
      {:ok, upload} ->
        case notify_progress(config.progress, :active, nil, upload.offset) do
          :ok -> {:ok, %{state | upload: upload, pending: ""}}
          {:error, %Error{} = error} -> {:error, error, upload}
        end

      {:error, %Error{} = error} ->
        {:error, error, state.upload}
    end
  end

  defp complete_chunked_upload(client, state, source, repository, transport_opts) do
    with {:ok, descriptor} <- complete_blob_descriptor(state, source, repository),
         {:ok, descriptor} <-
           finalize_chunked_blob(
             client,
             state.upload,
             descriptor,
             transport_opts
           ) do
      {:ok, descriptor}
    else
      {:error, %Error{} = error} -> {:error, error, state.upload}
    end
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

  defp finalize_chunked_blob(_client, %Upload{status: :complete}, descriptor, _opts),
    do: {:ok, descriptor}

  defp finalize_chunked_blob(client, upload, descriptor, transport_opts) do
    blob_upload_finalize(
      client,
      upload,
      descriptor.digest,
      [
        media_type: descriptor.media_type,
        size: descriptor.size
      ] ++ transport_opts
    )
  end

  defp finish_blob_put_progress({:ok, descriptor} = result, progress, _initial) do
    case notify_progress(progress, :finished, descriptor, descriptor.size) do
      :ok -> result
      {:error, %Error{}} = error -> error
    end
  end

  defp finish_blob_put_progress({:error, %Error{}} = error, _progress, _descriptor),
    do: error

  defp notify_progress(nil, _event, _descriptor, _current), do: :ok

  defp notify_progress(progress, event, descriptor, current) do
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

  defp validate_tag_delete_fallback(value) when is_boolean(value), do: :ok

  defp validate_tag_delete_fallback(_value) do
    Error.result(
      :tag_delete,
      :invalid_option,
      "fallback must be a boolean",
      cause: {:invalid_option, :fallback}
    )
  end

  defp require_tag(%Reference{tag: tag}) when is_binary(tag), do: :ok

  defp require_tag(reference) do
    Error.result(
      :tag_delete,
      :tag_required,
      "tag deletion requires a tagged reference",
      operation: :tag_delete,
      reference: reference
    )
  end

  defp direct_tag_delete(reference, options) do
    request =
      reference
      |> RequestBuilder.manifest(@ping_max_bytes, :delete)
      |> Map.put(:retry_policy, :idempotent)

    case write_request(
           request,
           write_options(options, [:pull, :push, :delete]),
           reference,
           :manifest,
           :tag_delete
         ) do
      {:ok, %Response{status: 202} = response} ->
        close_response(response)
        :ok

      {:ok, %Response{} = response} ->
        error = status_error(:tag_delete, request, response, reference, nil)
        close_response(response)
        error

      {:error, %Error{}} = error ->
        error
    end
  end

  defp fallback_tag_delete(client, reference, transport_opts) do
    with {:ok, current} <-
           Regc.Manifest.head(
             client,
             reference,
             [require_digest: false] ++ transport_opts
           ),
         {:ok, config_body, config_descriptor, layer_body, layer_descriptor, manifest} <-
           tag_delete_payload(reference, current.media_type),
         {:ok, _layer} <-
           Regc.Blob.put(
             client,
             reference,
             layer_body,
             [descriptor: layer_descriptor] ++ transport_opts
           ),
         {:ok, _config} <-
           Regc.Blob.put(
             client,
             reference,
             config_body,
             [descriptor: config_descriptor] ++ transport_opts
           ),
         {:ok, metadata} <-
           Regc.Manifest.put(client, reference, manifest, transport_opts),
         delete_reference = %{reference | tag: nil, digest: metadata.digest},
         :ok <- Regc.Manifest.delete(client, delete_reference, transport_opts) do
      :ok
    end
  end

  defp tag_delete_payload(reference, current_media_type) do
    created = DateTime.utc_now() |> DateTime.to_iso8601()
    layer_body = "{}"
    layer_digest = Digest.compute(layer_body)

    {manifest_media_type, config_media_type, layer_media_type} =
      if current_media_type in [
           "application/vnd.oci.image.manifest.v1+json",
           "application/vnd.oci.image.index.v1+json"
         ] do
        {
          "application/vnd.oci.image.manifest.v1+json",
          "application/vnd.oci.image.config.v1+json",
          "application/vnd.oci.image.layer.v1.tar"
        }
      else
        {
          "application/vnd.docker.distribution.manifest.v2+json",
          "application/vnd.docker.container.image.v1+json",
          "application/vnd.docker.image.rootfs.diff.tar.gzip"
        }
      end

    config_document = %{
      "architecture" => "amd64",
      "os" => "linux",
      "created" => created,
      "config" => %{
        "Labels" => %{
          "delete-tag" => reference.tag,
          "delete-date" => created
        }
      },
      "history" => [
        %{
          "created" => created,
          "created_by" => "# regc",
          "comment" => "temporary manifest used to delete a tag"
        }
      ],
      "rootfs" => %{
        "type" => "layers",
        "diff_ids" => [layer_digest]
      }
    }

    config_body = JSON.encode!(config_document)

    config_descriptor = %Descriptor{
      media_type: config_media_type,
      digest: Digest.compute(config_body),
      size: byte_size(config_body)
    }

    layer_descriptor = %Descriptor{
      media_type: layer_media_type,
      digest: layer_digest,
      size: byte_size(layer_body)
    }

    manifest = %{
      "schemaVersion" => 2,
      "mediaType" => manifest_media_type,
      "config" => descriptor_document(config_descriptor),
      "layers" => [descriptor_document(layer_descriptor)]
    }

    {:ok, config_body, config_descriptor, layer_body, layer_descriptor, manifest}
  rescue
    cause ->
      Error.result(
        :tag_delete,
        :fallback_failed,
        "temporary tag deletion manifest could not be created",
        reference: reference,
        cause: cause
      )
  end

  defp descriptor_document(descriptor) do
    %{
      "mediaType" => descriptor.media_type,
      "digest" => descriptor.digest,
      "size" => descriptor.size
    }
  end

  defp upload_from_response(response, request, repository, options, default_offset) do
    case Map.get(response.headers, "location") do
      location when is_binary(location) and location != "" ->
        with {:ok, location, endpoint, addresses} <-
               resolve_upload_location(
                 request.url,
                 location,
                 response.source_address,
                 request.resolved_addresses,
                 repository,
                 options
               ),
             {:ok, offset} <-
               upload_offset(response.headers, default_offset, repository, request),
             {:ok, min_chunk_size} <-
               upload_min_chunk_size(response.headers, repository, request) do
          {:ok,
           %Upload{
             repository: repository,
             endpoint: endpoint,
             location: location,
             resolved_addresses: addresses,
             uuid: Map.get(response.headers, "docker-upload-uuid"),
             min_chunk_size: min_chunk_size,
             offset: offset,
             metadata: Metadata.from_headers(response.headers)
           }}
        end

      _missing ->
        Error.result(
          :blob_upload_start,
          :missing_location,
          "registry did not return a blob upload location",
          operation: :blob_upload_start,
          method: request.method,
          url: request.url,
          reference: repository
        )
    end
  end

  defp mount_or_upload(target, source, descriptor, options) do
    target_scope = "repository:#{target.repository}:pull,push"
    source_scope = "repository:#{source.repository}:pull"

    request =
      target
      |> RequestBuilder.upload(
        @ping_max_bytes,
        :post,
        mount: descriptor.digest,
        from: source.repository
      )
      |> Map.put(:retry_policy, :never)
      |> Map.update!(:metadata, &Map.put(&1, :auth_scopes, [target_scope, source_scope]))

    case write_request(
           request,
           write_options(options, [:pull, :push]),
           target,
           {:blob, descriptor.digest},
           :blob_mount
         ) do
      {:ok, %Response{status: 201} = response} ->
        close_response(response)
        :mounted

      {:ok, %Response{status: 202} = response} ->
        result =
          case upload_from_response(response, request, target, options, 0) do
            {:ok, upload} -> {:upload, upload}
            {:error, %Error{}} = error -> error
          end

        close_response(response)
        result

      {:ok, %Response{} = response} ->
        error =
          status_error(
            :blob_mount,
            request,
            response,
            target,
            descriptor.digest
          )

        close_response(response)
        error

      {:error, %Error{}} = error ->
        error
    end
  end

  defp same_mount_registry(target, source) do
    if target.scheme == source.scheme and
         String.downcase(target.api_registry || target.registry) ==
           String.downcase(source.api_registry || source.registry) do
      :ok
    else
      Error.result(
        :blob_mount,
        :cross_registry_mount,
        "blob mounts require source and target repositories on the same registry",
        reference: target,
        metadata: %{source: source}
      )
    end
  end

  defp cancel_upload(upload, options) do
    request =
      upload
      |> upload_request(:delete, :none)
      |> Map.put(:retry_policy, :idempotent)

    result =
      case write_request(
             request,
             write_options(options, [:pull, :push, :delete]),
             upload.endpoint,
             {:blob, ""},
             :blob_upload_cancel
           ) do
        {:ok, %Response{status: 202} = response} ->
          close_response(response)
          :ok

        {:ok, %Response{} = response} ->
          error =
            status_error(
              :blob_upload_cancel,
              request,
              response,
              upload.repository,
              nil
            )

          close_response(response)
          error

        {:error, %Error{}} = error ->
          error
      end

    result
  end

  defp update_upload(response, request, upload, options, default_offset) do
    with {:ok, offset} <-
           upload_offset(
             response.headers,
             default_offset,
             upload.repository,
             request
           ),
         {:ok, min_chunk_size} <-
           upload_min_chunk_size(response.headers, upload.repository, request),
         {:ok, location, endpoint, addresses} <-
           updated_upload_location(
             response,
             request,
             upload,
             options
           ) do
      {:ok,
       %{
         upload
         | endpoint: endpoint,
           location: location,
           resolved_addresses: addresses,
           uuid: Map.get(response.headers, "docker-upload-uuid") || upload.uuid,
           min_chunk_size: min_chunk_size || upload.min_chunk_size,
           offset: offset,
           metadata: Metadata.from_headers(response.headers)
       }}
    end
  end

  defp updated_upload_location(response, request, upload, options) do
    case Map.get(response.headers, "location") do
      location when is_binary(location) and location != "" ->
        resolve_upload_location(
          request.url,
          location,
          response.source_address,
          request.resolved_addresses,
          upload.repository,
          options
        )

      _missing ->
        {:ok, upload.location, upload.endpoint, upload.resolved_addresses}
    end
  end

  defp resolve_upload_location(
         source_url,
         location,
         source_address,
         source_addresses,
         repository,
         options
       ) do
    with {:ok, target_uri} <- merge_upload_location(source_url, location),
         {:ok, target_url, addresses} <-
           validate_upload_target(
             source_url,
             target_uri,
             source_address,
             source_addresses,
             options
           ),
         {:ok, endpoint} <- upload_endpoint(repository, target_uri, options) do
      {:ok, target_url, endpoint, addresses}
    else
      {:error, reason} ->
        Error.result(
          :blob_upload,
          :invalid_upload_location,
          "registry returned an unsafe or invalid blob upload location",
          reference: repository,
          cause: reason,
          details: %{location: location}
        )
    end
  end

  defp merge_upload_location(source_url, location) do
    target =
      source_url
      |> URI.parse()
      |> URI.merge(location)
      |> Map.put(:fragment, nil)

    if RequestEncoder.valid_uri?(target),
      do: {:ok, target},
      else: {:error, {:invalid_upload_location, location}}
  rescue
    _cause -> {:error, {:invalid_upload_location, location}}
  end

  defp validate_upload_target(
         source_url,
         target_uri,
         source_address,
         source_addresses,
         options
       ) do
    target_url = URI.to_string(target_uri)

    if same_origin?(URI.parse(source_url), target_uri) do
      addresses =
        if valid_address?(source_address),
          do: [source_address],
          else: source_addresses

      {:ok, target_url, addresses}
    else
      deadline = Deadline.new(options.timeout)

      TargetPolicy.resolve(
        source_url,
        target_url,
        options,
        source_address,
        fn host -> Connector.resolve(host, options, nil, deadline) end
      )
    end
  end

  defp upload_endpoint(repository, uri, options) do
    authority = uri_authority(uri)

    host =
      Host.endpoint_config(options.host_configs, uri) ||
        %Host{
          name: authority,
          hostname: authority,
          tls: if(uri.scheme == "http", do: :disabled, else: :enabled)
        }

    {:ok,
     %{
       repository
       | scheme: uri.scheme,
         registry: host.name,
         api_registry: authority,
         path_prefix: "",
         host: host
     }}
  end

  defp same_origin?(left, right) do
    left.scheme == right.scheme and
      String.downcase(left.host || "") == String.downcase(right.host || "") and
      left.port == right.port
  end

  defp uri_authority(%URI{host: host, port: port, scheme: scheme}) do
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host

    if port in [nil, URI.default_port(scheme)],
      do: String.downcase(host),
      else: "#{String.downcase(host)}:#{port}"
  end

  defp valid_address?(address) when is_tuple(address),
    do: tuple_size(address) in [4, 8]

  defp valid_address?(_address), do: false

  defp upload_request(upload, method, body) do
    {body, content_length, headers} =
      case body do
        :none ->
          {:none, :unknown, []}

        {:iodata, bytes} ->
          {{:iodata, bytes}, IO.iodata_length(bytes), [{"content-type", @blob_media_type}]}
      end

    %Request{
      method: method,
      url: upload.location,
      body: body,
      content_length: content_length,
      response_mode: {:buffer, @ping_max_bytes},
      max_body_bytes: @ping_max_bytes,
      retry_policy: if(method in [:put, :delete], do: :idempotent, else: :safe),
      resolved_addresses: upload.resolved_addresses,
      metadata: upload_request_metadata(upload.endpoint),
      headers:
        headers ++
          [
            {"accept", "application/json"},
            {"accept-encoding", "identity"},
            {"user-agent", Regc.Oci.Transport.user_agent()}
          ]
    }
  end

  defp upload_chunk_request(upload, body, offset) do
    size = byte_size(body)

    request =
      upload_request(
        upload,
        :patch,
        {:iodata, body}
      )

    %{
      request
      | retry_policy: :never,
        headers: [
          {"content-range", "#{offset}-#{offset + size - 1}"}
          | request.headers
        ]
    }
  end

  defp upload_finalize_request(upload, digest) do
    request = upload_request(upload, :put, :none)

    %{
      request
      | url: append_digest_query(request.url, digest),
        content_length: 0,
        headers: [{"content-type", @blob_media_type} | request.headers],
        retry_policy: :idempotent
    }
  end

  defp append_digest_query(url, digest) do
    uri = URI.parse(url)
    digest_query = URI.encode_query(digest: digest)

    query =
      case uri.query do
        existing when is_binary(existing) and existing != "" ->
          existing <> "&" <> digest_query

        _missing ->
          digest_query
      end

    URI.to_string(%{uri | query: query})
  end

  defp upload_request_metadata(%Reference{host: %Host{} = host}),
    do: %{regc_host: host, logical_registry: host.name}

  defp upload_request_metadata(_endpoint), do: %{}

  defp upload_chunk_body(chunk, upload) do
    {:ok, IO.iodata_to_binary(chunk)}
  rescue
    cause ->
      Error.result(
        :blob_upload_chunk,
        :invalid_body,
        "blob upload chunk must be valid iodata",
        reference: upload.repository,
        cause: cause
      )
  end

  defp validate_nonempty_chunk("", upload) do
    Error.result(
      :blob_upload_chunk,
      :invalid_body,
      "blob upload chunk must not be empty",
      reference: upload.repository
    )
  end

  defp validate_nonempty_chunk(_body, _upload), do: :ok

  defp active_upload(%Upload{status: :active}, _operation), do: :ok

  defp active_upload(upload, operation) do
    Error.result(
      operation,
      :upload_not_active,
      "blob upload is not active",
      operation: operation,
      reference: upload.repository,
      metadata: %{status: upload.status}
    )
  end

  defp validate_upload_offset(offset, %Upload{offset: offset}), do: :ok

  defp validate_upload_offset(offset, upload) do
    Error.result(
      :blob_upload_chunk,
      :upload_offset_mismatch,
      "blob upload chunk offset does not match the session",
      reference: upload.repository,
      details: %{actual: offset, expected: upload.offset}
    )
  end

  defp validate_server_upload_offset(actual, actual, _upload, _request), do: :ok

  defp validate_server_upload_offset(actual, expected, upload, request) do
    Error.result(
      :blob_upload_chunk,
      :upload_offset_mismatch,
      "registry reported an unexpected blob upload offset",
      operation: :blob_upload_chunk,
      method: :patch,
      url: request.url,
      reference: upload.repository,
      details: %{actual: actual, expected: expected}
    )
  end

  defp upload_offset(headers, default, repository, request) do
    case Map.get(headers, "range") do
      nil ->
        {:ok, default}

      range ->
        case Regex.run(~r/\A(?:bytes=)?0-([0-9]+)\z/i, String.trim(range)) do
          [_, end_offset] ->
            case Integer.parse(end_offset) do
              {value, ""} -> {:ok, value + 1}
              _invalid -> invalid_upload_range(range, repository, request)
            end

          _invalid ->
            invalid_upload_range(range, repository, request)
        end
    end
  end

  defp invalid_upload_range(range, repository, request) do
    Error.result(
      :blob_upload,
      :invalid_response,
      "registry returned an invalid blob upload Range",
      method: request.method,
      url: request.url,
      reference: repository,
      details: %{range: range}
    )
  end

  defp upload_min_chunk_size(headers, repository, request) do
    case Map.get(headers, "oci-chunk-min-length") do
      nil ->
        {:ok, nil}

      value ->
        case Integer.parse(value) do
          {size, ""} when size > 0 -> {:ok, size}
          _invalid -> invalid_min_chunk_size(value, repository, request)
        end
    end
  end

  defp invalid_min_chunk_size(value, repository, request) do
    Error.result(
      :blob_upload,
      :invalid_response,
      "registry returned an invalid minimum blob chunk size",
      method: request.method,
      url: request.url,
      reference: repository,
      details: %{value: value}
    )
  end

  defp validate_upload_digest(digest, upload) do
    case Digest.parse(digest) do
      {:ok, _algorithm, _encoded} ->
        :ok

      {:error, reason} ->
        Error.result(
          :blob_upload_finalize,
          :invalid_digest,
          "blob upload digest is invalid",
          reference: upload.repository,
          digest: digest,
          cause: reason
        )
    end
  end

  defp validate_finalize_size(size, upload)
       when is_integer(size) and size >= 0 and size == upload.offset,
       do: :ok

  defp validate_finalize_size(size, upload) when is_integer(size) and size >= 0 do
    Error.result(
      :blob_upload_finalize,
      :size_mismatch,
      "blob upload size does not match the session offset",
      reference: upload.repository,
      details: %{actual: upload.offset, expected: size}
    )
  end

  defp validate_finalize_size(_size, upload) do
    Error.result(
      :blob_upload_finalize,
      :invalid_option,
      "size must be a non-negative integer",
      reference: upload.repository,
      cause: {:invalid_option, :size}
    )
  end

  defp validate_blob_media_type(media_type, upload) do
    if Descriptor.media_type_valid?(media_type) do
      :ok
    else
      Error.result(
        :blob_upload_finalize,
        :invalid_option,
        "media_type must be a valid media type",
        reference: upload.repository,
        cause: {:invalid_option, :media_type}
      )
    end
  end

  defp validate_uploaded_digest_header(response, digest, upload, request, operation) do
    case Map.get(response.headers, "docker-content-digest") do
      nil ->
        :ok

      header_digest ->
        if Digest.equal?(header_digest, digest) do
          :ok
        else
          Error.result(
            operation,
            :digest_mismatch,
            "registry returned a different digest for the uploaded blob",
            operation: operation,
            method: request.method,
            url: request.url,
            reference: upload.repository,
            digest: digest,
            details: %{actual: header_digest, expected: digest, source: :header}
          )
        end
    end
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

        404 when operation in [:blob_get, :blob_head, :blob_delete] ->
          {:blob_not_found, "blob was not found", false}

        404
        when operation in [
               :blob_upload_status,
               :blob_upload_chunk,
               :blob_upload_finalize,
               :blob_upload_cancel
             ] ->
          {:upload_not_found, "blob upload session was not found", false}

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
end
