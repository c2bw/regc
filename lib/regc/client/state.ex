defmodule Regc.Client.State do
  @moduledoc false

  use GenServer

  alias Regc.Oci.Transport.Http.Socket

  @connection_idle_timeout 30_000

  @spec start() :: GenServer.on_start()
  def start, do: GenServer.start(__MODULE__, :ok)

  @spec token_get(pid(), term()) :: {:ok, map()} | {:stale, map()} | :miss
  def token_get(pid, key), do: call(pid, {:token_get, key}, :miss)

  @spec token_put(pid(), term(), map()) :: :ok
  def token_put(pid, key, token), do: call(pid, {:token_put, key, token}, :ok)

  @spec token_delete(pid(), term()) :: :ok
  def token_delete(pid, key), do: call(pid, {:token_delete, key}, :ok)

  @spec auth_get(pid(), term()) :: {:ok, map()} | :miss
  def auth_get(pid, key), do: call(pid, {:auth_get, key}, :miss)

  @spec auth_put(pid(), term(), map()) :: :ok
  def auth_put(pid, key, value), do: call(pid, {:auth_put, key, value}, :ok)

  @spec auth_delete(pid(), term()) :: :ok
  def auth_delete(pid, key), do: call(pid, {:auth_delete, key}, :ok)

  @spec checkout(pid(), term(), pos_integer(), number(), timeout()) ::
          {:ok, reference()} | {:error, :deadline_exceeded}
  def checkout(pid, key, concurrency, rate, timeout) do
    lease = make_ref()
    call_timeout = if timeout == :infinity, do: :infinity, else: max(timeout, 1)

    try do
      GenServer.call(
        pid,
        {:checkout, key, concurrency, rate, lease, self()},
        call_timeout
      )
    catch
      :exit, {:timeout, _call} ->
        GenServer.cast(pid, {:cancel, lease})
        {:error, :deadline_exceeded}

      :exit, _reason ->
        {:error, :deadline_exceeded}
    end
  end

  @spec release(pid(), reference()) :: :ok
  def release(pid, lease) when is_pid(pid) and is_reference(lease) do
    GenServer.cast(pid, {:release, lease})
  end

  @spec connection_checkout(pid(), term(), [term()], pid()) ::
          {:ok, Socket.t(), term()} | :miss
  def connection_checkout(pid, key, addresses, owner)
      when is_pid(pid) and is_list(addresses) and is_pid(owner) do
    call(pid, {:connection_checkout, key, addresses, owner}, :miss)
  end

  @spec connection_checkin(pid(), term(), Socket.t(), term(), pos_integer()) :: :ok
  def connection_checkin(pid, key, socket, address, max_idle)
      when is_pid(pid) and is_integer(max_idle) and max_idle > 0 do
    case Socket.controlling_process(socket, pid) do
      :ok ->
        call(pid, {:connection_checkin, key, socket, address, max_idle}, :ok)

      {:error, _reason} ->
        Socket.close(socket)
        :ok
    end
  catch
    _kind, _reason ->
      Socket.close(socket)
      :ok
  end

  @spec close(pid()) :: :ok
  def close(pid) when is_pid(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal), else: :ok
  catch
    :exit, _reason -> :ok
  end

  @impl GenServer
  def init(:ok),
    do:
      {:ok,
       %{
         tokens: %{},
         auth: %{},
         limiters: %{},
         leases: %{},
         monitors: %{},
         connections: %{}
       }}

  @impl GenServer
  def handle_call({:token_get, key}, _from, state) do
    now = System.monotonic_time(:millisecond)

    result =
      case Map.fetch(state.tokens, key) do
        {:ok, %{expires_at: expires_at} = token}
        when is_integer(expires_at) and expires_at > now ->
          {:ok, token}

        {:ok, token} ->
          {:stale, token}

        :error ->
          :miss
      end

    {:reply, result, state}
  end

  def handle_call({:token_put, key, token}, _from, state) do
    {:reply, :ok, put_in(state, [:tokens, key], token)}
  end

  def handle_call({:token_delete, key}, _from, state) do
    {:reply, :ok, update_in(state.tokens, &Map.delete(&1, key))}
  end

  def handle_call({:auth_get, key}, _from, state) do
    result =
      case Map.fetch(state.auth, key) do
        {:ok, value} -> {:ok, value}
        :error -> :miss
      end

    {:reply, result, state}
  end

  def handle_call({:auth_put, key, value}, _from, state) do
    {:reply, :ok, put_in(state, [:auth, key], value)}
  end

  def handle_call({:auth_delete, key}, _from, state) do
    {:reply, :ok, update_in(state.auth, &Map.delete(&1, key))}
  end

  def handle_call({:connection_checkout, key, addresses, owner}, _from, state) do
    {result, state} = checkout_connection(state, key, addresses, owner)
    {:reply, result, state}
  end

  def handle_call(
        {:connection_checkin, key, socket, address, max_idle},
        _from,
        state
      ) do
    connections = Map.get(state.connections, key, [])

    if length(connections) >= max_idle do
      Socket.close(socket)
      {:reply, :ok, state}
    else
      id = make_ref()
      timer = Process.send_after(self(), {:expire_connection, key, id}, @connection_idle_timeout)
      entry = %{id: id, socket: socket, address: address, timer: timer}

      {:reply, :ok, put_in(state, [:connections, key], [entry | connections])}
    end
  end

  def handle_call(
        {:checkout, key, concurrency, rate, lease, owner},
        from,
        state
      ) do
    monitor = Process.monitor(owner)
    interval = if rate > 0, do: ceil(1_000 / rate), else: 0

    limiter =
      state.limiters
      |> Map.get(key, new_limiter(concurrency, interval))
      |> Map.put(:max, concurrency)
      |> Map.put(:interval, interval)
      |> Map.update!(:queue, &:queue.in({lease, from, monitor}, &1))

    state =
      state
      |> put_in([:limiters, key], limiter)
      |> put_in([:monitors, monitor], lease)
      |> dispatch(key)

    {:noreply, state}
  end

  @impl GenServer
  def handle_cast({:release, lease}, state),
    do: {:noreply, release_lease(state, lease)}

  def handle_cast({:cancel, lease}, state),
    do: {:noreply, cancel_lease(state, lease)}

  @impl GenServer
  def handle_info({:dispatch, key}, state) do
    state =
      case Map.fetch(state.limiters, key) do
        {:ok, limiter} ->
          state
          |> put_in([:limiters, key], %{limiter | timer: nil})
          |> dispatch(key)

        :error ->
          state
      end

    {:noreply, state}
  end

  def handle_info({:expire_connection, key, id}, state) do
    {expired, state} = pop_connection(state, key, &(&1.id == id))
    if expired, do: Socket.close(expired.socket)
    {:noreply, state}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Map.fetch(state.monitors, monitor) do
      {:ok, lease} -> {:noreply, cancel_lease(state, lease, false)}
      :error -> {:noreply, state}
    end
  end

  @impl GenServer
  def terminate(_reason, state) do
    state.connections
    |> Map.values()
    |> List.flatten()
    |> Enum.each(fn entry ->
      cancel_timer(entry.timer)
      Socket.close(entry.socket)
    end)

    :ok
  end

  defp new_limiter(concurrency, interval) do
    %{
      active: 0,
      max: concurrency,
      interval: interval,
      next_at: System.monotonic_time(:millisecond),
      queue: :queue.new(),
      timer: nil
    }
  end

  defp dispatch(state, key) do
    limiter = Map.fetch!(state.limiters, key)
    now = System.monotonic_time(:millisecond)

    cond do
      limiter.active >= limiter.max or :queue.is_empty(limiter.queue) ->
        state

      now < limiter.next_at ->
        schedule_dispatch(state, key, limiter.next_at - now)

      true ->
        {{:value, {lease, from, monitor}}, queue} = :queue.out(limiter.queue)
        GenServer.reply(from, {:ok, lease})

        limiter = %{
          limiter
          | active: limiter.active + 1,
            next_at: now + limiter.interval,
            queue: queue
        }

        state =
          state
          |> put_in([:limiters, key], limiter)
          |> put_in([:leases, lease], %{key: key, monitor: monitor})

        if limiter.interval == 0,
          do: dispatch(state, key),
          else: schedule_dispatch(state, key, limiter.interval)
    end
  end

  defp schedule_dispatch(state, key, delay) do
    limiter = Map.fetch!(state.limiters, key)

    if is_reference(limiter.timer) do
      state
    else
      timer = Process.send_after(self(), {:dispatch, key}, max(delay, 0))
      put_in(state, [:limiters, key, :timer], timer)
    end
  end

  defp release_lease(state, lease) do
    case Map.pop(state.leases, lease) do
      {nil, _leases} ->
        state

      {%{key: key, monitor: monitor}, leases} ->
        Process.demonitor(monitor, [:flush])
        limiter = Map.fetch!(state.limiters, key)

        state
        |> Map.put(:leases, leases)
        |> update_in([:monitors], &Map.delete(&1, monitor))
        |> put_in([:limiters, key], %{limiter | active: max(limiter.active - 1, 0)})
        |> dispatch(key)
    end
  end

  defp cancel_lease(state, lease, demonitor? \\ true) do
    case Map.fetch(state.leases, lease) do
      {:ok, _active} ->
        release_lease(state, lease)

      :error ->
        cancel_queued(state, lease, demonitor?)
    end
  end

  defp cancel_queued(state, lease, demonitor?) do
    Enum.reduce_while(state.limiters, state, fn {key, limiter}, state ->
      case Enum.find(:queue.to_list(limiter.queue), fn {queued, _from, _monitor} ->
             queued == lease
           end) do
        nil ->
          {:cont, state}

        {_lease, _from, monitor} ->
          if demonitor?, do: Process.demonitor(monitor, [:flush])

          queue =
            limiter.queue
            |> :queue.to_list()
            |> Enum.reject(fn {queued, _from, _monitor} -> queued == lease end)
            |> :queue.from_list()

          state =
            state
            |> update_in([:monitors], &Map.delete(&1, monitor))
            |> put_in([:limiters, key], %{limiter | queue: queue})
            |> dispatch(key)

          {:halt, state}
      end
    end)
  end

  defp checkout_connection(state, key, addresses, owner) do
    case pop_connection(state, key, &(&1.address in addresses)) do
      {nil, state} ->
        {:miss, state}

      {entry, state} ->
        cancel_timer(entry.timer)

        if connection_open?(entry.socket) and
             Socket.setopts(entry.socket, active: false, packet: :line) == :ok and
             Socket.controlling_process(entry.socket, owner) == :ok do
          {{:ok, entry.socket, entry.address}, state}
        else
          Socket.close(entry.socket)
          checkout_connection(state, key, addresses, owner)
        end
    end
  end

  defp pop_connection(state, key, predicate) do
    connections = Map.get(state.connections, key, [])

    case Enum.split_while(connections, &(not predicate.(&1))) do
      {_before, []} ->
        {nil, state}

      {before, [entry | after_entries]} ->
        remaining = before ++ after_entries

        connections =
          if remaining == [],
            do: Map.delete(state.connections, key),
            else: Map.put(state.connections, key, remaining)

        {entry, %{state | connections: connections}}
    end
  end

  defp connection_open?(socket) do
    case Socket.recv(socket, 0, 0) do
      {:error, :timeout} -> true
      _closed_or_unexpected_data -> false
    end
  catch
    _kind, _reason -> false
  end

  defp cancel_timer(timer) when is_reference(timer) do
    _ = Process.cancel_timer(timer)
    :ok
  end

  defp cancel_timer(_timer), do: :ok

  defp call(pid, message, fallback) when is_pid(pid) do
    GenServer.call(pid, message)
  catch
    :exit, _reason -> fallback
  end
end
