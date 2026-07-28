defmodule Regc.Blob.Reader do
  @moduledoc """
  Incrementally verified blob content.

  Digest and size verification completes when `read/2` returns `:eof`.
  Enumeration closes the underlying transport on completion or early halt.
  """

  use GenServer

  alias Regc.Oci.{Descriptor, Digest}
  alias Regc.Oci.Transport.Reader, as: TransportReader

  @default_chunk_bytes 64 * 1024

  @enforce_keys [:pid, :metadata]
  defstruct [:pid, :metadata]

  @type t :: %__MODULE__{pid: pid(), metadata: Regc.Blob.Metadata.t()}
  @type read_result :: {:ok, binary()} | :eof | {:error, Regc.Error.t()}

  defmodule Error do
    @moduledoc false
    defexception [:error, message: "blob stream verification failed"]

    @impl Exception
    def exception(opts) do
      error = Keyword.fetch!(opts, :error)
      %__MODULE__{error: error, message: error.message}
    end
  end

  @doc false
  @spec open(
          TransportReader.t() | binary() | {:file, Path.t()},
          Descriptor.t(),
          Regc.Blob.Metadata.t()
        ) ::
          {:ok, t()} | {:error, Regc.Error.t()}
  def open(source, %Descriptor{} = descriptor, %Regc.Blob.Metadata{} = metadata) do
    expected_digests =
      [
        {:descriptor, descriptor.digest},
        {:response, metadata.digest}
      ]
      |> Enum.uniq_by(fn {_source, digest} -> digest end)

    with {:ok, algorithms} <- parse_digests(expected_digests),
         {:ok, prepared_source} <- prepare_source(source, descriptor),
         {:ok, pid} <-
           start_reader(
             prepared_source,
             descriptor,
             expected_digests,
             algorithms
           ) do
      {:ok, %__MODULE__{pid: pid, metadata: metadata}}
    end
  end

  @doc """
  Reads up to `max_bytes`. Verification errors are returned as structured
  `Regc.Error` values.
  """
  @spec read(t(), pos_integer()) :: read_result()
  def read(reader, max_bytes \\ @default_chunk_bytes)

  def read(%__MODULE__{pid: pid}, max_bytes)
      when is_pid(pid) and is_integer(max_bytes) and max_bytes > 0 do
    GenServer.call(pid, {:read, max_bytes}, :infinity)
  catch
    :exit, _reason ->
      Regc.Error.result(
        :blob_verify,
        :stream_closed,
        "blob reader is closed"
      )
  end

  def read(%__MODULE__{}, _max_bytes) do
    Regc.Error.result(
      :blob_verify,
      :invalid_option,
      "max_bytes must be a positive integer"
    )
  end

  @doc """
  Returns a lazy stream of verified blob chunks.
  """
  @spec stream(t(), pos_integer()) :: Enumerable.t()
  def stream(%__MODULE__{} = reader, chunk_bytes \\ @default_chunk_bytes)
      when is_integer(chunk_bytes) and chunk_bytes > 0 do
    Stream.resource(
      fn -> reader end,
      fn reader ->
        case read(reader, chunk_bytes) do
          {:ok, chunk} -> {[chunk], reader}
          :eof -> {:halt, reader}
          {:error, %Regc.Error{} = error} -> raise Error, error: error
        end
      end,
      &close/1
    )
  end

  @doc """
  Closes the blob and its underlying transport reader.
  """
  @spec close(t()) :: :ok
  def close(%__MODULE__{pid: pid}) do
    GenServer.call(pid, :close, :infinity)
  catch
    :exit, _reason -> :ok
  end

  @impl GenServer
  def init({{:file_path, path}, descriptor, expected_digests, algorithms}) do
    case File.open(path, [:read, :binary, :raw]) do
      {:ok, file} ->
        init({{:file_io, file}, descriptor, expected_digests, algorithms})

      {:error, reason} ->
        {:stop, {:file_open_failed, reason}}
    end
  end

  def init({source, descriptor, expected_digests, algorithms}) do
    {:ok,
     %{
       source: source,
       descriptor: descriptor,
       expected_digests: expected_digests,
       hashes: Map.new(algorithms, &{&1, :crypto.hash_init(&1)}),
       bytes: 0,
       status: :open,
       consumer: nil,
       consumer_monitor: nil
     }}
  end

  @impl GenServer
  def handle_call({:read, _max_bytes}, _from, %{status: :eof} = state),
    do: {:reply, :eof, state}

  def handle_call({:read, _max_bytes}, _from, %{status: {:error, error}} = state),
    do: {:reply, {:error, error}, state}

  def handle_call({:read, max_bytes}, {consumer, _tag}, state) do
    with {:ok, state} <- bind_consumer(state, consumer) do
      case source_read(state.source, max_bytes) do
        {:ok, chunk, source} ->
          bytes = state.bytes + byte_size(chunk)

          if bytes > state.descriptor.size do
            error = size_error(state.descriptor, bytes)
            state = close_source(%{state | source: source, status: {:error, error}})
            {:reply, {:error, error}, state}
          else
            {:reply, {:ok, chunk},
             %{
               state
               | source: source,
                 bytes: bytes,
                 hashes:
                   Map.new(state.hashes, fn {algorithm, hash} ->
                     {algorithm, :crypto.hash_update(hash, chunk)}
                   end)
             }}
          end

        :eof ->
          case verify(state) do
            :ok ->
              state = close_source(%{state | status: :eof})
              {:reply, :eof, state}

            {:error, %Regc.Error{} = error} ->
              state = close_source(%{state | status: {:error, error}})
              {:reply, {:error, error}, state}
          end

        {:error, reason} ->
          error = source_error(state.descriptor, reason)
          state = close_source(%{state | status: {:error, error}})
          {:reply, {:error, error}, state}
      end
    else
      {:error, error} -> {:reply, {:error, error}, state}
    end
  end

  def handle_call(:close, _from, state) do
    {:stop, :normal, :ok, close_source(state)}
  end

  @impl GenServer
  def handle_info(
        {:DOWN, monitor, :process, _pid, _reason},
        %{consumer_monitor: monitor} = state
      ) do
    {:stop, :normal, close_source(state)}
  end

  @impl GenServer
  def terminate(_reason, state) do
    _ = close_source(state)
    :ok
  end

  defp source_read({:binary, bytes, offset}, max_bytes) do
    remaining = byte_size(bytes) - offset

    if remaining == 0 do
      :eof
    else
      size = min(remaining, max_bytes)
      {:ok, binary_part(bytes, offset, size), {:binary, bytes, offset + size}}
    end
  end

  defp source_read({:transport, reader}, max_bytes) do
    case TransportReader.read(reader, max_bytes) do
      {:ok, chunk} -> {:ok, chunk, {:transport, reader}}
      :eof -> :eof
      {:error, reason} -> {:error, reason}
    end
  end

  defp source_read({:file_io, file}, max_bytes) do
    case IO.binread(file, max_bytes) do
      data when is_binary(data) -> {:ok, data, {:file_io, file}}
      :eof -> :eof
      {:error, reason} -> {:error, {:file, reason}}
    end
  end

  defp verify(state) do
    actual_digests =
      Map.new(state.hashes, fn {algorithm, hash} ->
        {algorithm, Digest.format(algorithm, :crypto.hash_final(hash))}
      end)

    cond do
      state.bytes != state.descriptor.size ->
        {:error, size_error(state.descriptor, state.bytes)}

      mismatch = digest_mismatch(state.expected_digests, actual_digests) ->
        {source, expected, actual} = mismatch

        Regc.Error.result(
          :blob_verify,
          :digest_mismatch,
          "blob digest does not match #{source}",
          digest: expected,
          details: %{actual: actual, expected: expected, source: source}
        )

      true ->
        :ok
    end
  end

  defp bind_consumer(%{consumer: nil} = state, consumer) do
    {:ok,
     %{
       state
       | consumer: consumer,
         consumer_monitor: Process.monitor(consumer)
     }}
  end

  defp bind_consumer(%{consumer: consumer} = state, consumer), do: {:ok, state}

  defp bind_consumer(state, _consumer) do
    {:error,
     Regc.Error.new(
       :blob_verify,
       :reader_in_use,
       "blob reader already has a consumer",
       digest: state.descriptor.digest
     )}
  end

  defp close_source(%{source: {:transport, reader}} = state) do
    _ = TransportReader.close(reader)
    %{state | source: :closed}
  end

  defp close_source(%{source: {:file_io, file}} = state) do
    _ = File.close(file)
    %{state | source: :closed}
  end

  defp close_source(state), do: state

  defp size_error(descriptor, actual) do
    Regc.Error.new(
      :blob_verify,
      :size_mismatch,
      "blob size does not match its descriptor",
      digest: descriptor.digest,
      details: %{actual: actual, expected: descriptor.size}
    )
  end

  defp source_error(descriptor, reason) do
    Regc.Error.new(
      :blob_fetch,
      source_error_code(reason),
      "blob stream failed",
      digest: descriptor.digest,
      cause: reason,
      retryable?: reason in [:timeout, :closed]
    )
  end

  defp source_error_code(:deadline_exceeded), do: :deadline_exceeded
  defp source_error_code(_reason), do: :transport_error

  defp prepare_source(source, _descriptor) when is_binary(source),
    do: {:ok, {:binary, source, 0}}

  defp prepare_source(%TransportReader{} = reader, _descriptor),
    do: {:ok, {:transport, reader}}

  defp prepare_source({:file, path}, _descriptor) when is_binary(path),
    do: {:ok, {:file_path, path}}

  defp prepare_source(_source, descriptor) do
    Regc.Error.result(
      :blob_fetch,
      :invalid_body,
      "blob reader source is invalid",
      digest: descriptor.digest
    )
  end

  defp start_reader(source, descriptor, expected_digests, algorithms) do
    case GenServer.start(
           __MODULE__,
           {source, descriptor, expected_digests, algorithms}
         ) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, {:file_open_failed, reason}} ->
        Regc.Error.result(
          :blob_fetch,
          :file_error,
          "blob file could not be opened",
          digest: descriptor.digest,
          cause: reason
        )

      {:error, reason} ->
        close_prepared_source(source)

        Regc.Error.result(
          :blob_fetch,
          :reader_start_failed,
          "blob reader could not be started",
          digest: descriptor.digest,
          cause: reason
        )
    end
  end

  defp close_prepared_source({:transport, reader}), do: TransportReader.close(reader)
  defp close_prepared_source({:file_io, file}), do: File.close(file)
  defp close_prepared_source(_source), do: :ok

  defp digest_mismatch(expected_digests, actual_digests) do
    Enum.find_value(expected_digests, fn {source, expected} ->
      with {:ok, algorithm, _encoded} <- Digest.parse(expected),
           actual when is_binary(actual) <- Map.get(actual_digests, algorithm),
           false <- Digest.equal?(expected, actual) do
        {source, expected, actual}
      else
        _match_or_invalid -> nil
      end
    end)
  end

  defp parse_digests(expected_digests) do
    Enum.reduce_while(expected_digests, {:ok, []}, fn {source, digest}, {:ok, algorithms} ->
      case Digest.parse(digest) do
        {:ok, algorithm, _encoded} ->
          {:cont, {:ok, Enum.uniq([algorithm | algorithms])}}

        {:error, reason} ->
          {:halt,
           Regc.Error.result(
             :blob_verify,
             :invalid_digest,
             "blob #{source} digest is invalid",
             digest: digest,
             cause: reason
           )}
      end
    end)
  end
end

defimpl Enumerable, for: Regc.Blob.Reader do
  def reduce(reader, acc, fun) do
    reader
    |> Regc.Blob.Reader.stream()
    |> Enumerable.reduce(acc, fun)
  end

  def count(_reader), do: {:error, __MODULE__}
  def member?(_reader, _value), do: {:error, __MODULE__}
  def slice(_reader), do: {:error, __MODULE__}
end
