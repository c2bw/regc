defmodule Regc.Oci.Transport.Http.Socket do
  @moduledoc false

  @max_header_bytes 64 * 1024

  @type t :: {:tcp, port()} | {:ssl, :ssl.sslsocket()}

  @spec max_header_bytes() :: pos_integer()
  def max_header_bytes, do: @max_header_bytes

  @spec send(t(), iodata()) :: :ok | {:error, term()}
  def send({:tcp, socket}, data), do: :gen_tcp.send(socket, data)
  def send({:ssl, socket}, data), do: :ssl.send(socket, data)

  @spec recv(t(), non_neg_integer(), timeout()) :: {:ok, binary()} | {:error, term()}
  def recv({:tcp, socket}, length, timeout), do: :gen_tcp.recv(socket, length, timeout)
  def recv({:ssl, socket}, length, timeout), do: :ssl.recv(socket, length, timeout)

  @spec setopts(t(), list()) :: :ok | {:error, term()}
  def setopts({:tcp, socket}, options), do: :inet.setopts(socket, options)
  def setopts({:ssl, socket}, options), do: :ssl.setopts(socket, options)

  @spec close(t()) :: :ok
  def close({:tcp, socket}), do: :gen_tcp.close(socket)
  def close({:ssl, socket}), do: :ssl.close(socket)

  @spec controlling_process(t(), pid()) :: :ok | {:error, term()}
  def controlling_process({:tcp, socket}, pid), do: :gen_tcp.controlling_process(socket, pid)
  def controlling_process({:ssl, socket}, pid), do: :ssl.controlling_process(socket, pid)
end
