defmodule Regc.Oci.Transport.Http.Stream do
  @moduledoc false

  alias Regc.Oci.Transport.Http.{Deadline, Socket}

  @spec recv(Socket.t(), non_neg_integer(), Deadline.t()) ::
          {:ok, binary()} | {:error, term()}
  def recv(socket, length, :infinity) do
    Socket.recv(socket, length, :infinity)
  end

  def recv(socket, length, deadline) do
    case Deadline.remaining(deadline) do
      0 -> {:error, :timeout}
      timeout -> Socket.recv(socket, length, timeout)
    end
  end
end
