defmodule Regc.Oci.Transport.Http.Connector do
  @moduledoc false

  alias Regc.Oci.Options
  alias Regc.Oci.Transport.Address
  alias Regc.Oci.Transport.Http.{Deadline, Socket}

  @type socket :: {:tcp, port()} | {:ssl, :ssl.sslsocket()}

  @spec resolve(
          String.t(),
          Options.t(),
          [Address.address()] | nil,
          integer() | :infinity
        ) :: {:ok, [Address.address()]} | {:error, term()}
  def resolve(_host, %Options{}, addresses, _deadline)
      when is_list(addresses) and addresses != [],
      do: {:ok, addresses}

  def resolve(host, %Options{resolver: resolver}, nil, deadline) do
    resolver = resolver || (&default_resolver/2)

    run_with_timeout(
      fn -> Address.resolve(host, resolver) end,
      Deadline.remaining(deadline)
    )
  end

  @spec open(URI.t(), [Address.address()], Options.t(), integer() | :infinity) ::
          {:ok, socket(), Address.address()} | {:error, term()}
  def open(uri, addresses, %Options{connect_timeout: connect_timeout}, deadline) do
    Enum.reduce_while(addresses, {:error, :econnrefused}, fn address, _last_error ->
      remaining = Deadline.remaining(deadline)

      if deadline != :infinity and remaining == 0 do
        {:halt, {:error, :timeout}}
      else
        case connect(uri, address, Deadline.cap(connect_timeout, remaining)) do
          {:ok, socket} -> {:halt, {:ok, socket, address}}
          {:error, reason} -> {:cont, {:error, reason}}
        end
      end
    end)
  end

  @spec send(socket(), iodata(), integer() | :infinity) :: :ok | {:error, term()}
  def send(socket, data, :infinity), do: Socket.send(socket, data)

  def send(socket, data, deadline) do
    case Deadline.remaining(deadline) do
      0 ->
        {:error, :timeout}

      timeout ->
        with :ok <- Socket.setopts(socket, send_timeout: timeout) do
          Socket.send(socket, data)
        end
    end
  end

  defp run_with_timeout(fun, :infinity), do: run_safely(fun)

  defp run_with_timeout(fun, timeout) do
    task = Task.async(fn -> run_safely(fun) end)

    case Task.yield(task, timeout) do
      {:ok, result} ->
        result

      {:exit, reason} ->
        {:error, reason}

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, :timeout}
    end
  end

  defp run_safely(fun) do
    fun.()
  rescue
    cause -> {:error, cause}
  catch
    kind, cause -> {:error, {kind, cause}}
  end

  defp connect(%URI{scheme: "http", port: port}, address, timeout) do
    options =
      [:binary, active: false, packet: :line, packet_size: Socket.max_header_bytes()] ++
        address_family_option(address)

    case :gen_tcp.connect(address, port, options, timeout) do
      {:ok, socket} -> {:ok, {:tcp, socket}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp connect(%URI{scheme: "https", host: host, port: port}, address, timeout) do
    options =
      [
        :binary,
        active: false,
        packet: :line,
        packet_size: Socket.max_header_bytes(),
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        server_name_indication: String.to_charlist(host),
        customize_hostname_check: [
          match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
        ]
      ] ++ address_family_option(address)

    case :ssl.connect(address, port, options, timeout) do
      {:ok, socket} -> {:ok, {:ssl, socket}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp address_family_option(address) when tuple_size(address) == 8, do: [:inet6]
  defp address_family_option(_address), do: [:inet]

  defp default_resolver(host, family),
    do: :inet.getaddrs(String.to_charlist(host), family)
end
