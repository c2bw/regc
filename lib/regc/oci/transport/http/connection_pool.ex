defmodule Regc.Oci.Transport.Http.ConnectionPool do
  @moduledoc false

  alias Regc.Client.State
  alias Regc.Host
  alias Regc.Oci.Options
  alias Regc.Oci.Transport.Request
  alias Regc.Oci.Transport.Http.Socket

  @default_max_idle 3

  @spec enabled?(Options.t()) :: boolean()
  def enabled?(%Options{client_state: state}),
    do: is_pid(state) and Process.alive?(state)

  @spec key(URI.t(), Request.t()) :: term()
  def key(%URI{} = uri, %Request{} = request) do
    {
      uri.scheme,
      String.downcase(uri.host),
      uri.port,
      tls_identity(Map.get(request.metadata, :regc_host))
    }
  end

  @spec checkout(Options.t(), term(), [term()]) ::
          {:ok, Socket.t(), term()} | :miss
  def checkout(%Options{client_state: state} = options, key, addresses) do
    if enabled?(options),
      do: State.connection_checkout(state, key, addresses, self()),
      else: :miss
  end

  @spec checkin(Options.t(), term(), Socket.t(), term(), Request.t()) :: :ok
  def checkin(
        %Options{client_state: state} = options,
        key,
        socket,
        address,
        request
      ) do
    if enabled?(options) do
      State.connection_checkin(state, key, socket, address, max_idle(request))
    else
      Socket.close(socket)
    end
  end

  defp max_idle(%Request{metadata: %{regc_host: %Host{} = host}}),
    do: host.request_concurrency

  defp max_idle(%Request{}), do: @default_max_idle

  defp tls_identity(%Host{} = host) do
    {
      host.tls,
      host.ca_certfile,
      host.client_certfile,
      host.client_keyfile
    }
  end

  defp tls_identity(_host), do: nil
end
