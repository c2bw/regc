defmodule Regc.Registry.Limiter do
  @moduledoc false

  alias Regc.Client.State
  alias Regc.Host
  alias Regc.Oci.Options
  alias Regc.Oci.Transport.{Failure, Request}

  @spec run(Request.t(), Options.t(), (Options.t() -> term())) :: term()
  def run(
        %Request{metadata: %{regc_host: %Host{} = host}} = request,
        %Options{client_state: state} = options,
        fun
      )
      when is_pid(state) and is_function(fun, 1) do
    started_at = System.monotonic_time(:millisecond)
    key = limiter_key(request, host)

    case State.checkout(
           state,
           key,
           host.request_concurrency,
           host.request_rate,
           options.timeout
         ) do
      {:ok, lease} ->
        try do
          case remaining_options(options, started_at) do
            {:ok, limited_options} -> fun.(limited_options)
            {:error, reason} -> {:error, Failure.from_transport(reason)}
          end
        after
          State.release(state, lease)
        end

      {:error, reason} ->
        {:error, Failure.from_transport(reason)}
    end
  end

  def run(%Request{}, %Options{} = options, fun) when is_function(fun, 1),
    do: fun.(options)

  defp limiter_key(request, host) do
    case URI.parse(request.url) do
      %URI{scheme: scheme, host: hostname, port: port}
      when is_binary(scheme) and is_binary(hostname) ->
        {String.downcase(scheme), String.downcase(hostname), port}

      _invalid ->
        host.name
    end
  end

  defp remaining_options(%Options{timeout: :infinity} = options, _started_at),
    do: {:ok, options}

  defp remaining_options(%Options{timeout: timeout} = options, started_at) do
    elapsed = max(System.monotonic_time(:millisecond) - started_at, 0)
    remaining = max(timeout - elapsed, 0)

    if remaining == 0,
      do: {:error, :deadline_exceeded},
      else: {:ok, %{options | timeout: remaining}}
  end
end
