defmodule Regc.OCILayout.Store do
  @moduledoc false

  alias Regc.Error
  alias Regc.Oci.{Descriptor, Digest}

  @layout_version "1.0.0"
  @index_media_type "application/vnd.oci.image.index.v1+json"
  @max_index_bytes 16 * 1024 * 1024

  @spec ensure(Path.t()) :: :ok | {:error, Error.t()}
  def ensure(root) when is_binary(root) do
    result =
      if File.exists?(index_path(root)) do
        ensure_layout(root)
      else
        with_index_lock(root, fn -> ensure_layout(root) end)
      end

    with {:ok, _index} <- result, do: :ok
  end

  defp ensure_layout(root) do
    with :ok <- mkdir(root),
         :ok <- mkdir(Path.join(root, "blobs")),
         :ok <- ensure_layout_marker(root) do
      ensure_index(root)
    end
  end

  @spec open(Path.t()) :: :ok | {:error, Error.t()}
  def open(root) when is_binary(root) do
    with {:ok, _index} <- open_index(root), do: :ok
  end

  @spec open_index(Path.t()) :: {:ok, map()} | {:error, Error.t()}
  def open_index(root) do
    with {:ok, marker} <- read_json(layout_path(root), @max_index_bytes, :layout),
         true <- marker["imageLayoutVersion"] == @layout_version do
      read_index(root)
    else
      false ->
        error(
          :layout,
          :unsupported_layout_version,
          "OCI layout version is not supported",
          root
        )

      {:error, %Error{}} = failure ->
        failure
    end
  end

  @spec read_index(Path.t()) :: {:ok, map()} | {:error, Error.t()}
  def read_index(root) do
    with {:ok, index} <- read_json(index_path(root), @max_index_bytes, :index),
         :ok <- validate_index(index, root) do
      {:ok, index}
    end
  end

  @spec update_index(Path.t(), (map() -> {:ok, map(), term()} | {:error, Error.t()})) ::
          {:ok, term()} | {:error, Error.t()}
  def update_index(root, update) when is_function(update, 1) do
    with_index_lock(root, fn ->
      with {:ok, index} <- ensure_layout(root),
           {:ok, updated, result} <- update.(index),
           :ok <- write_index(root, updated) do
        {:ok, result}
      end
    end)
  end

  defp with_index_lock(root, fun) do
    lock = {{__MODULE__, Path.expand(root)}, self()}

    case :global.trans(lock, fun) do
      :aborted ->
        error(
          :index,
          :layout_lock_failed,
          "OCI layout index lock could not be acquired",
          root
        )

      {:aborted, reason} ->
        error(
          :index,
          :layout_lock_failed,
          "OCI layout index lock could not be acquired",
          root,
          cause: reason
        )

      result ->
        result
    end
  rescue
    cause ->
      error(
        :index,
        :invalid_index,
        "OCI layout index could not be updated",
        root,
        cause: cause
      )
  catch
    kind, cause ->
      error(
        :index,
        :invalid_index,
        "OCI layout index could not be updated",
        root,
        cause: {kind, cause}
      )
  end

  @spec blob_path(Path.t(), String.t()) :: {:ok, Path.t()} | {:error, Error.t()}
  def blob_path(root, digest) do
    case Digest.parse(digest) do
      {:ok, algorithm, encoded} ->
        {:ok, Path.join([root, "blobs", Atom.to_string(algorithm), encoded])}

      {:error, reason} ->
        error(
          :blob,
          :invalid_digest,
          "OCI layout blob digest is invalid",
          root,
          digest: digest,
          cause: reason
        )
    end
  end

  @spec stat_blob(Path.t(), String.t()) ::
          {:ok, File.Stat.t(), Path.t()} | {:error, Error.t()}
  def stat_blob(root, digest) do
    with {:ok, path} <- blob_path(root, digest) do
      case File.stat(path) do
        {:ok, %File.Stat{type: :regular} = stat} ->
          {:ok, stat, path}

        {:ok, _other} ->
          error(
            :blob,
            :blob_not_found,
            "OCI layout blob is not a regular file",
            root,
            digest: digest
          )

        {:error, :enoent} ->
          error(
            :blob,
            :blob_not_found,
            "OCI layout blob was not found",
            root,
            digest: digest
          )

        {:error, reason} ->
          error(
            :blob,
            :file_error,
            "OCI layout blob could not be inspected",
            root,
            digest: digest,
            cause: reason
          )
      end
    end
  end

  @spec read_blob(Path.t(), String.t(), non_neg_integer() | :infinity) ::
          {:ok, binary(), Path.t()} | {:error, Error.t()}
  def read_blob(root, digest, max_bytes) do
    with {:ok, stat, path} <- stat_blob(root, digest),
         :ok <- within_limit(stat.size, max_bytes, root, digest),
         {:ok, body} <- file_read(path, root, digest) do
      {:ok, body, path}
    end
  end

  @spec temp_path(Path.t(), String.t()) :: Path.t()
  def temp_path(root, prefix) do
    unique = System.unique_integer([:positive, :monotonic])
    Path.join([root, "blobs", ".#{prefix}-#{unique}.tmp"])
  end

  @spec commit_blob(Path.t(), String.t(), Path.t()) :: :ok | {:error, Error.t()}
  def commit_blob(root, digest, temp_path) do
    with {:ok, target} <- blob_path(root, digest),
         :ok <- mkdir(Path.dirname(target)) do
      case File.rename(temp_path, target) do
        :ok ->
          :ok

        {:error, :eexist} ->
          _ = File.rm(temp_path)
          :ok

        {:error, :eacces} ->
          if File.regular?(target) do
            _ = File.rm(temp_path)
            :ok
          else
            file_error(:blob, "OCI layout blob could not be committed", root, :eacces)
          end

        {:error, reason} ->
          file_error(:blob, "OCI layout blob could not be committed", root, reason)
      end
    end
  end

  @spec delete_blob(Path.t(), String.t()) :: :ok | {:error, Error.t()}
  def delete_blob(root, digest) do
    with {:ok, path} <- blob_path(root, digest) do
      case File.rm(path) do
        :ok ->
          :ok

        {:error, :enoent} ->
          :ok

        {:error, reason} ->
          file_error(:blob, "OCI layout blob could not be deleted", root, reason)
      end
    end
  end

  defp ensure_layout_marker(root) do
    path = layout_path(root)

    if File.exists?(path) do
      with {:ok, marker} <- read_json(path, @max_index_bytes, :layout) do
        if marker["imageLayoutVersion"] == @layout_version,
          do: :ok,
          else:
            error(
              :layout,
              :unsupported_layout_version,
              "OCI layout version is not supported",
              root
            )
      end
    else
      atomic_write(path, JSON.encode!(%{"imageLayoutVersion" => @layout_version}))
    end
  end

  defp ensure_index(root) do
    path = index_path(root)

    if File.exists?(path) do
      read_index(root)
    else
      index = %{"schemaVersion" => 2, "mediaType" => @index_media_type, "manifests" => []}
      with :ok <- write_index(root, index), do: {:ok, index}
    end
  end

  defp write_index(root, index) do
    body = JSON.encode!(index)

    if byte_size(body) <= @max_index_bytes do
      atomic_write(index_path(root), body)
    else
      error(:index, :response_too_large, "OCI layout metadata exceeds its byte limit", root,
        details: %{actual: byte_size(body), limit: @max_index_bytes}
      )
    end
  end

  defp validate_index(%{"schemaVersion" => 2, "manifests" => manifests} = index, root)
       when is_list(manifests) do
    if Map.get(index, "mediaType", @index_media_type) == @index_media_type do
      Enum.reduce_while(manifests, :ok, fn entry, :ok ->
        case Descriptor.from_map(entry) do
          {:ok, _descriptor} ->
            {:cont, :ok}

          {:error, reason} ->
            {:halt,
             error(:index, :invalid_index, "OCI layout index descriptor is invalid", root,
               cause: reason
             )}
        end
      end)
    else
      invalid_index(root)
    end
  end

  defp validate_index(_index, root), do: invalid_index(root)

  defp invalid_index(root) do
    error(
      :index,
      :invalid_index,
      "OCI layout index.json is invalid",
      root
    )
  end

  defp read_json(path, max_bytes, kind) do
    root = Path.dirname(path)

    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size <= max_bytes ->
        with {:ok, body} <- File.read(path),
             {:ok, document} <- JSON.decode(body),
             true <- is_map(document) do
          {:ok, document}
        else
          false -> invalid_json(kind, root, :not_an_object)
          {:error, reason} -> invalid_json(kind, root, reason)
        end

      {:ok, %File.Stat{size: size}} when size > max_bytes ->
        error(
          kind,
          :response_too_large,
          "OCI layout metadata exceeds its byte limit",
          root,
          details: %{actual: size, limit: max_bytes}
        )

      {:ok, _other} ->
        file_error(kind, "OCI layout metadata is not a regular file", root, :invalid_type)

      {:error, reason} ->
        file_error(kind, "OCI layout metadata could not be read", root, reason)
    end
  end

  defp invalid_json(kind, root, reason) do
    error(
      kind,
      :invalid_json,
      "OCI layout metadata contains invalid JSON",
      root,
      cause: reason
    )
  end

  defp atomic_write(path, body) do
    unique = System.unique_integer([:positive, :monotonic])
    temp = path <> ".tmp-#{unique}"

    result =
      with :ok <- mkdir(Path.dirname(path)),
           :ok <- File.write(temp, body, [:binary, :sync]),
           :ok <- replace_file(temp, path) do
        :ok
      end

    if result != :ok, do: File.rm(temp)

    case result do
      :ok ->
        :ok

      {:error, reason} ->
        file_error(:layout, "OCI layout metadata could not be written", path, reason)
    end
  end

  defp replace_file(temp, path) do
    case File.rename(temp, path) do
      :ok ->
        :ok

      {:error, reason} when reason in [:eexist, :eacces] ->
        with :ok <- File.rm(path),
             :ok <- File.rename(temp, path) do
          :ok
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp mkdir(path) do
    case File.mkdir_p(path) do
      :ok ->
        :ok

      {:error, reason} ->
        file_error(:layout, "OCI layout directory could not be created", path, reason)
    end
  end

  defp file_read(path, root, digest) do
    case File.read(path) do
      {:ok, body} ->
        {:ok, body}

      {:error, reason} ->
        error(
          :blob,
          :file_error,
          "OCI layout blob could not be read",
          root,
          digest: digest,
          cause: reason
        )
    end
  end

  defp within_limit(_size, :infinity, _root, _digest), do: :ok
  defp within_limit(size, limit, _root, _digest) when size <= limit, do: :ok

  defp within_limit(size, limit, root, digest) do
    error(
      :blob,
      :response_too_large,
      "OCI layout blob exceeds its byte limit",
      root,
      digest: digest,
      details: %{actual: size, limit: limit}
    )
  end

  defp layout_path(root), do: Path.join(root, "oci-layout")
  defp index_path(root), do: Path.join(root, "index.json")

  defp file_error(stage, message, reference, reason),
    do: error(stage, :file_error, message, reference, cause: reason)

  defp error(stage, code, message, reference, opts \\ []) do
    Error.result(
      :"ocidir_#{stage}",
      code,
      message,
      Keyword.put(opts, :reference, reference)
    )
  end
end
