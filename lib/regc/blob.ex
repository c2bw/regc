defmodule Regc.Blob do
  @moduledoc """
  Generic registry blob operations.

  Blob bodies are returned as incrementally verified `Regc.Blob.Reader`
  resources and are never forced into one binary by this API.
  """

  alias Regc.Client

  @copy_options [:mount, :progress]

  @spec get(
          Client.t(),
          String.t() | Regc.Oci.Reference.t(),
          Regc.Oci.Descriptor.t() | map(),
          keyword()
        ) :: {:ok, Regc.Blob.Reader.t()} | {:error, Regc.Error.t()}
  def get(%Client{} = client, repository, descriptor, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(repository)) do
      backend.blob_get(client, repository, descriptor, opts)
    end
  end

  @spec head(
          Client.t(),
          String.t() | Regc.Oci.Reference.t(),
          Regc.Oci.Descriptor.t() | map(),
          keyword()
        ) :: {:ok, Regc.Blob.Metadata.t()} | {:error, Regc.Error.t()}
  def head(%Client{} = client, repository, descriptor, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(repository)) do
      backend.blob_head(client, repository, descriptor, opts)
    end
  end

  @doc """
  Uploads a blob with monolithic or resumable chunked transfer.

  Binary and `{:iodata, data}` sources are replayable. One-shot enumerables
  should be wrapped as `{:stream, enumerable}`; replayable producers use
  `{:factory, fun}`. Pass a known descriptor with `:descriptor`, or let Regc
  compute a SHA-256 descriptor during upload.
  """
  @spec put(
          Client.t(),
          String.t() | Regc.Oci.Reference.t(),
          binary()
          | {:iodata, iodata()}
          | {:stream, Enumerable.t()}
          | {:factory, (-> Enumerable.t())},
          keyword()
        ) :: {:ok, Regc.Oci.Descriptor.t()} | {:error, Regc.Error.t()}
  def put(%Client{} = client, repository, source, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(repository)) do
      backend.blob_put(client, repository, source, opts)
    end
  end

  @doc """
  Attempts a server-side cross-repository mount.
  """
  @spec mount(
          Client.t(),
          String.t() | Regc.Oci.Reference.t(),
          String.t() | Regc.Oci.Reference.t(),
          Regc.Oci.Descriptor.t() | map(),
          keyword()
        ) :: :ok | {:error, Regc.Error.t()}
  def mount(
        %Client{} = client,
        target_repository,
        source_repository,
        descriptor,
        opts \\ []
      ) do
    with {:ok, backend} <- Client.backend(client, scheme(target_repository)) do
      backend.blob_mount(
        client,
        target_repository,
        source_repository,
        descriptor,
        opts
      )
    end
  end

  @doc """
  Deletes a blob by digest.
  """
  @spec delete(
          Client.t(),
          String.t() | Regc.Oci.Reference.t(),
          Regc.Oci.Descriptor.t() | map(),
          keyword()
        ) :: :ok | {:error, Regc.Error.t()}
  def delete(%Client{} = client, repository, descriptor, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, scheme(repository)) do
      backend.blob_delete(client, repository, descriptor, opts)
    end
  end

  @doc """
  Copies a verified blob between repositories or configured backends.

  The target is checked first. For compatible backends, Regc attempts a
  server-side mount before streaming the source into the target. The source
  reader is always closed, and the target upload is finalized only after the
  source digest and size have been verified.

  The optional `:progress` callback receives the regular blob upload events,
  plus a `:skipped` event when the target already contains the blob and a
  `:mounted` event after a server-side copy.
  """
  @spec copy(
          Client.t(),
          String.t() | Regc.Oci.Reference.t(),
          String.t() | Regc.Oci.Reference.t(),
          Regc.Oci.Descriptor.t() | map(),
          keyword()
        ) :: :ok | {:error, Regc.Error.t()}
  def copy(client, source_repository, target_repository, descriptor, opts \\ [])

  def copy(
        %Client{} = client,
        source_repository,
        target_repository,
        descriptor,
        opts
      )
      when is_list(opts) do
    if Keyword.keyword?(opts) do
      {copy_opts, operation_opts} = Keyword.split(opts, @copy_options)
      mount? = Keyword.get(copy_opts, :mount, true)
      progress = Keyword.get(copy_opts, :progress)

      with :ok <- validate_copy_options(mount?, progress),
           {:ok, source_backend} <- Client.backend(client, scheme(source_repository)),
           {:ok, target_backend} <- Client.backend(client, scheme(target_repository)) do
        case target_backend.blob_head(
               client,
               target_repository,
               descriptor,
               operation_opts
             ) do
          {:ok, _metadata} ->
            notify_copy_progress(progress, :skipped, descriptor, target_repository)

          {:error, %Regc.Error{code: :blob_not_found}} ->
            copy_missing_blob(
              client,
              source_backend,
              target_backend,
              source_repository,
              target_repository,
              descriptor,
              mount?,
              progress,
              operation_opts
            )

          {:error, %Regc.Error{}} = failure ->
            failure
        end
      end
    else
      invalid_copy_option_list()
    end
  end

  def copy(
        %Client{},
        _source_repository,
        _target_repository,
        _descriptor,
        _opts
      ) do
    invalid_copy_option_list()
  end

  defp invalid_copy_option_list do
    Regc.Error.result(
      :blob_copy,
      :invalid_option,
      "blob copy options must be a keyword list"
    )
  end

  defp copy_missing_blob(
         client,
         source_backend,
         target_backend,
         source_repository,
         target_repository,
         descriptor,
         mount?,
         progress,
         operation_opts
       ) do
    if mount? and source_backend == target_backend do
      case target_backend.blob_mount(
             client,
             target_repository,
             source_repository,
             descriptor,
             operation_opts
           ) do
        :ok ->
          notify_copy_progress(progress, :mounted, descriptor, target_repository)

        {:error, %Regc.Error{}} ->
          transfer_blob(
            client,
            source_backend,
            target_backend,
            source_repository,
            target_repository,
            descriptor,
            progress,
            operation_opts
          )
      end
    else
      transfer_blob(
        client,
        source_backend,
        target_backend,
        source_repository,
        target_repository,
        descriptor,
        progress,
        operation_opts
      )
    end
  end

  defp transfer_blob(
         client,
         source_backend,
         target_backend,
         source_repository,
         target_repository,
         descriptor,
         progress,
         operation_opts
       ) do
    case source_backend.blob_get(
           client,
           source_repository,
           descriptor,
           operation_opts
         ) do
      {:ok, %Regc.Blob.Reader{} = reader} ->
        try do
          case target_backend.blob_put(
                 client,
                 target_repository,
                 {:stream, reader},
                 [
                   descriptor: descriptor,
                   mount: false,
                   progress: progress
                 ] ++ operation_opts
               ) do
            {:ok, _descriptor} -> :ok
            {:error, %Regc.Error{}} = error -> error
          end
        after
          Regc.Blob.Reader.close(reader)
        end

      {:error, %Regc.Error{}} = error ->
        error
    end
  end

  defp validate_copy_options(mount?, progress)
       when is_boolean(mount?) and (is_nil(progress) or is_function(progress, 1)),
       do: :ok

  defp validate_copy_options(_mount?, _progress) do
    Regc.Error.result(
      :blob_copy,
      :invalid_option,
      "mount must be boolean and progress must be an arity-one function"
    )
  end

  defp notify_copy_progress(nil, _event, _descriptor, _target), do: :ok

  defp notify_copy_progress(progress, event, descriptor, target) do
    progress.(%{
      operation: :blob_copy,
      event: event,
      digest: descriptor_digest(descriptor),
      target: target
    })

    :ok
  rescue
    cause ->
      Regc.Error.result(
        :blob_copy,
        :progress_callback_failed,
        "blob copy progress callback failed",
        cause: cause
      )
  catch
    kind, cause ->
      Regc.Error.result(
        :blob_copy,
        :progress_callback_failed,
        "blob copy progress callback failed",
        cause: {kind, cause}
      )
  end

  defp descriptor_digest(%Regc.Oci.Descriptor{digest: digest}), do: digest
  defp descriptor_digest(%{"digest" => digest}), do: digest
  defp descriptor_digest(%{digest: digest}), do: digest
  defp descriptor_digest(_descriptor), do: nil

  defp scheme(%Regc.Oci.Reference{scheme: scheme}), do: scheme

  defp scheme(repository) when is_binary(repository) do
    case URI.parse(repository) do
      %URI{scheme: scheme} when is_binary(scheme) and scheme != "" -> scheme
      _uri -> "reg"
    end
  end
end
