defmodule Regc.Oci.Transport.Reader do
  @moduledoc """
  An incremental transport response body.

  Readers are single-consumer resources. They can be consumed with `read/2`,
  enumerated directly, or converted to a stream with `stream/2`. Enumeration
  always closes the reader when it finishes or halts early.
  """

  use GenServer

  alias Regc.Oci.Transport.Http.{
    Deadline,
    HeadReader,
    Socket,
    Stream,
    Syntax
  }

  @default_chunk_bytes 64 * 1024

  @enforce_keys [:pid, :deadline]
  defstruct [:pid, :deadline]

  @type deadline :: integer() | :infinity
  @type t :: %__MODULE__{pid: pid() | nil, deadline: deadline()}
  @type read_result :: {:ok, binary()} | :eof | {:error, term()}

  defmodule Error do
    @moduledoc false
    defexception [:reason, message: "transport stream failed"]

    @impl Exception
    def exception(opts) do
      reason = Keyword.fetch!(opts, :reason)
      %__MODULE__{reason: reason, message: "transport stream failed: #{inspect(reason)}"}
    end
  end

  @doc false
  @spec open(Socket.t(), map(), deadline(), (Socket.t() -> :ok) | nil) ::
          {:ok, t(), :close | :transferred} | {:error, term()}
  def open(socket, headers, deadline, release \\ nil) do
    with {:ok, framing} <- framing(headers) do
      case framing do
        {:length, 0} ->
          disposition =
            if is_function(release, 1) do
              release_socket(socket, release)
              :transferred
            else
              :close
            end

          {:ok, %__MODULE__{pid: nil, deadline: deadline}, disposition}

        framing ->
          start_reader(socket, framing, deadline, release)
      end
    end
  end

  @doc """
  Reads up to `max_bytes` from the response.
  """
  @spec read(t(), pos_integer()) :: read_result()
  def read(reader, max_bytes \\ @default_chunk_bytes)

  def read(%__MODULE__{pid: nil}, max_bytes) when is_integer(max_bytes) and max_bytes > 0,
    do: :eof

  def read(%__MODULE__{pid: pid} = reader, max_bytes)
      when is_pid(pid) and is_integer(max_bytes) and max_bytes > 0 do
    GenServer.call(pid, {:read, max_bytes}, :infinity)
  catch
    :exit, {:noproc, _details} -> closed_result(reader)
    :exit, {:normal, _details} -> closed_result(reader)
    :exit, reason -> {:error, {:reader_exit, reason}}
  end

  def read(%__MODULE__{}, _max_bytes), do: {:error, {:invalid_option, :max_bytes}}

  @doc """
  Returns a lazy stream of response chunks.
  """
  @spec stream(t(), pos_integer()) :: Enumerable.t()
  def stream(%__MODULE__{} = reader, chunk_bytes \\ @default_chunk_bytes)
      when is_integer(chunk_bytes) and chunk_bytes > 0 do
    Elixir.Stream.resource(
      fn -> reader end,
      fn reader ->
        case read(reader, chunk_bytes) do
          {:ok, chunk} -> {[chunk], reader}
          :eof -> {:halt, reader}
          {:error, reason} -> raise Error, reason: reason
        end
      end,
      &close/1
    )
  end

  @doc """
  Closes the reader. Closing an already closed or empty reader is harmless.
  """
  @spec close(t()) :: :ok
  def close(%__MODULE__{pid: nil}), do: :ok

  def close(%__MODULE__{pid: pid}) when is_pid(pid) do
    GenServer.call(pid, :close, :infinity)
  catch
    :exit, _reason -> :ok
  end

  @impl GenServer
  def init({socket, framing, deadline, release}) do
    deadline_timer = deadline_timer(deadline)

    {:ok,
     %{
       socket: socket,
       socket_open?: true,
       framing: framing,
       release: release,
       deadline: deadline,
       deadline_timer: deadline_timer,
       consumer: nil,
       consumer_monitor: nil,
       active?: false,
       status: :open,
       pending: ""
     }}
  end

  @impl GenServer
  def handle_call(:activate, _from, %{status: :open} = state) do
    {:reply, :ok, %{state | active?: true}}
  end

  def handle_call(:activate, _from, state) do
    {:reply, {:error, status_reason(state.status)}, state}
  end

  def handle_call({:read, _max_bytes}, _from, %{status: :eof} = state),
    do: {:reply, :eof, state}

  def handle_call({:read, _max_bytes}, _from, %{status: {:error, reason}} = state),
    do: {:reply, {:error, reason}, state}

  def handle_call({:read, _max_bytes}, _from, %{active?: false} = state),
    do: {:reply, {:error, :reader_not_active}, state}

  def handle_call({:read, max_bytes}, {consumer, _tag}, state) do
    with {:ok, state} <- bind_consumer(state, consumer) do
      case read_socket(state, max_bytes) do
        {:ok, chunk, state} ->
          {:reply, {:ok, chunk}, state}

        {:eof, state} ->
          state = finish_socket(%{state | status: :eof})
          {:reply, :eof, state}

        {:error, reason, state} ->
          reason = normalize_error(reason, state.deadline)
          state = close_socket(%{state | status: {:error, reason}})
          {:reply, {:error, reason}, state}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:close, _from, state) do
    {:stop, :normal, :ok, close_socket(state)}
  end

  @impl GenServer
  def handle_info(:deadline_exceeded, state),
    do: {:stop, :normal, close_socket(state)}

  def handle_info(
        {:DOWN, monitor, :process, _pid, _reason},
        %{consumer_monitor: monitor} = state
      ) do
    {:stop, :normal, close_socket(state)}
  end

  @impl GenServer
  def terminate(_reason, state) do
    _state = close_socket(state)
    :ok
  end

  defp start_reader(socket, framing, deadline, release) do
    case GenServer.start(__MODULE__, {socket, framing, deadline, release}) do
      {:ok, pid} ->
        case activate_reader(socket, pid) do
          :ok ->
            {:ok, %__MODULE__{pid: pid, deadline: deadline}, :transferred}

          {:error, _reason} = error ->
            if Process.alive?(pid), do: GenServer.stop(pid, :normal)
            error
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp activate_reader(socket, pid) do
    with :ok <- transfer_socket(socket, pid),
         :ok <- GenServer.call(pid, :activate, :infinity) do
      :ok
    end
  catch
    :exit, reason -> {:error, {:reader_start, reason}}
  end

  defp transfer_socket(socket, pid) do
    case Socket.controlling_process(socket, pid) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp framing(headers) do
    transfer_encoding = Map.get(headers, "transfer-encoding")
    content_length = Syntax.parse_content_length(headers)

    cond do
      not is_nil(transfer_encoding) and content_length != :none ->
        {:error, :invalid_body_framing}

      content_length == :invalid ->
        {:error, :invalid_body_framing}

      Syntax.chunked?(transfer_encoding) ->
        {:ok, {:chunked, 0}}

      is_nil(transfer_encoding) and match?({:ok, _size}, content_length) ->
        {:ok, size} = content_length
        {:ok, {:length, size}}

      is_nil(transfer_encoding) and content_length == :none ->
        {:ok, :close_delimited}

      true ->
        {:error, :unsupported_transfer_encoding}
    end
  end

  defp read_socket(%{pending: pending} = state, max_bytes) when pending != "" do
    {chunk, rest} = take_binary(pending, max_bytes)
    {:ok, chunk, %{state | pending: rest}}
  end

  defp read_socket(%{framing: {:length, 0}} = state, _max_bytes), do: {:eof, state}

  defp read_socket(%{framing: {:length, remaining}} = state, max_bytes) do
    amount = min(remaining, max_bytes)

    with :ok <- Socket.setopts(state.socket, packet: :raw),
         {:ok, chunk} <- Stream.recv(state.socket, amount, state.deadline) do
      remaining = remaining - byte_size(chunk)
      state = %{state | framing: {:length, remaining}}

      state =
        if remaining == 0,
          do: finish_socket(%{state | status: :eof}),
          else: state

      {:ok, chunk, state}
    else
      {:error, :closed} -> {:error, :closed, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp read_socket(%{framing: :close_delimited} = state, max_bytes) do
    with :ok <- Socket.setopts(state.socket, packet: :raw) do
      case Stream.recv(state.socket, 0, state.deadline) do
        {:ok, chunk} ->
          {selected, pending} = take_binary(chunk, max_bytes)
          {:ok, selected, %{state | pending: pending}}

        {:error, :closed} ->
          {:eof, state}

        {:error, reason} ->
          {:error, reason, state}
      end
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp read_socket(%{framing: {:chunked, 0}} = state, max_bytes) do
    with :ok <- Socket.setopts(state.socket, packet: :line),
         {:ok, line} <- Stream.recv(state.socket, 0, state.deadline),
         {:ok, chunk_size} <- Syntax.parse_chunk_size(line) do
      if chunk_size == 0 do
        case HeadReader.read_headers(state.socket, %{}, 0, state.deadline) do
          {:ok, _trailers, _size} -> {:eof, state}
          {:error, reason} -> {:error, reason, state}
        end
      else
        read_socket(%{state | framing: {:chunked, chunk_size}}, max_bytes)
      end
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp read_socket(%{framing: {:chunked, remaining}} = state, max_bytes) do
    amount = min(remaining, max_bytes)

    with :ok <- Socket.setopts(state.socket, packet: :raw),
         {:ok, chunk} <- Stream.recv(state.socket, amount, state.deadline),
         next_remaining = remaining - byte_size(chunk),
         :ok <- consume_chunk_terminator(state.socket, next_remaining, state.deadline) do
      {:ok, chunk, %{state | framing: {:chunked, next_remaining}}}
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp consume_chunk_terminator(_socket, remaining, _deadline) when remaining > 0, do: :ok

  defp consume_chunk_terminator(socket, 0, deadline) do
    case Stream.recv(socket, 2, deadline) do
      {:ok, "\r\n"} -> :ok
      {:ok, _invalid} -> {:error, :invalid_chunk_terminator}
      {:error, reason} -> {:error, reason}
    end
  end

  defp take_binary(binary, max_bytes) when byte_size(binary) <= max_bytes, do: {binary, ""}

  defp take_binary(binary, max_bytes) do
    {
      binary_part(binary, 0, max_bytes),
      binary_part(binary, max_bytes, byte_size(binary) - max_bytes)
    }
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
  defp bind_consumer(_state, _consumer), do: {:error, :reader_in_use}

  defp close_socket(%{socket_open?: false} = state), do: state

  defp close_socket(state) do
    _ = Socket.close(state.socket)
    %{state | socket_open?: false}
  end

  defp finish_socket(%{socket_open?: false} = state), do: state

  defp finish_socket(%{release: release} = state) when is_function(release, 1) do
    release_socket(state.socket, release)
    %{state | socket_open?: false}
  end

  defp finish_socket(state), do: close_socket(state)

  defp release_socket(socket, release) do
    case release.(socket) do
      :ok -> :ok
      _other -> Socket.close(socket)
    end
  rescue
    _cause -> Socket.close(socket)
  catch
    _kind, _cause -> Socket.close(socket)
  end

  defp deadline_timer(:infinity), do: nil

  defp deadline_timer(deadline) do
    Process.send_after(self(), :deadline_exceeded, Deadline.remaining(deadline))
  end

  defp status_reason({:error, reason}), do: reason
  defp status_reason(status), do: status

  defp closed_result(%__MODULE__{deadline: :infinity}), do: {:error, :closed}

  defp closed_result(%__MODULE__{deadline: deadline}) do
    if Deadline.remaining(deadline) == 0,
      do: {:error, :deadline_exceeded},
      else: {:error, :closed}
  end

  defp normalize_error(:timeout, :infinity), do: :timeout

  defp normalize_error(:timeout, deadline) do
    if Deadline.remaining(deadline) == 0, do: :deadline_exceeded, else: :timeout
  end

  defp normalize_error(reason, _deadline), do: reason
end

defimpl Enumerable, for: Regc.Oci.Transport.Reader do
  def reduce(reader, acc, fun) do
    reader
    |> Regc.Oci.Transport.Reader.stream()
    |> Enumerable.reduce(acc, fun)
  end

  def count(_reader), do: {:error, __MODULE__}
  def member?(_reader, _value), do: {:error, __MODULE__}
  def slice(_reader), do: {:error, __MODULE__}
end
