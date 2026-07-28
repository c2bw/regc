defmodule Regc.Client do
  @moduledoc """
  Reusable registry client configuration.

  A client is immutable configuration plus references to optional shared state.
  It can be reused concurrently; network requests are not serialized through a
  single client process.
  """

  alias Regc.Client.State
  alias Regc.Oci.Options

  @client_options [:hosts, :credentials, :backends]
  @default_backends %{
    "reg" => Regc.Backend.Registry,
    "ocidir" => Regc.Backend.OCILayout
  }

  @enforce_keys [:options, :backends]
  defstruct options: nil,
            hosts: %{},
            host_configs: %{},
            credentials: nil,
            backends: @default_backends,
            state: nil

  @type t :: %__MODULE__{
          options: Options.t(),
          hosts: map(),
          host_configs: %{optional(String.t()) => Regc.Host.t()},
          credentials: term(),
          backends: %{required(String.t()) => module()},
          state: term()
        }

  @doc """
  Creates a client.

  Invalid client configuration raises `ArgumentError`; registry and protocol
  failures from operations remain tagged tuple errors.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) when is_list(opts) do
    case build(opts) do
      {:ok, client} -> client
      {:error, %Regc.Error{} = error} -> raise ArgumentError, error.message
    end
  end

  @doc false
  @spec build(keyword()) :: {:ok, t()} | {:error, Regc.Error.t()}
  def build(opts) when is_list(opts) do
    with true <- Keyword.keyword?(opts),
         {client_options, transport_options} = Keyword.split(opts, @client_options),
         {:ok, options} <- parse_options(transport_options),
         {:ok, hosts, host_configs} <-
           normalize_hosts(Keyword.get(client_options, :hosts, %{})),
         credentials = Keyword.get(client_options, :credentials),
         :ok <- validate_credentials(credentials),
         {:ok, backends} <-
           normalize_backends(Keyword.get(client_options, :backends, %{})),
         {:ok, state} <- State.start() do
      {:ok,
       %__MODULE__{
         options: options,
         hosts: hosts,
         host_configs: host_configs,
         credentials: credentials,
         backends: Map.merge(@default_backends, backends),
         state: state
       }}
    else
      false -> configuration_error("client options must be a keyword list")
      {:error, %Regc.Error{} = error} -> {:error, error}
    end
  end

  def build(_opts), do: configuration_error("client options must be a keyword list")

  @doc false
  @spec options(t(), keyword()) :: {:ok, Options.t()} | {:error, Regc.Error.t()}
  def options(%__MODULE__{} = client, overrides \\ []) when is_list(overrides) do
    merged =
      client.options
      |> Map.from_struct()
      |> Enum.to_list()
      |> Keyword.merge(overrides)
      |> put_client_context(client)

    parse_options(merged)
  end

  @doc false
  @spec option_keyword(t(), keyword()) :: keyword()
  def option_keyword(%__MODULE__{} = client, overrides \\ []) do
    client.options
    |> Map.from_struct()
    |> Enum.to_list()
    |> Keyword.merge(overrides)
    |> put_client_context(client)
  end

  @doc false
  @spec backend(t(), String.t()) :: {:ok, module()} | {:error, Regc.Error.t()}
  def backend(%__MODULE__{} = client, scheme) when scheme in ["http", "https", "reg"] do
    fetch_backend(client, "reg")
  end

  def backend(%__MODULE__{} = client, scheme) when is_binary(scheme) do
    fetch_backend(client, scheme)
  end

  @doc """
  Releases client-managed state. It is safe to call more than once.
  """
  @spec close(t()) :: :ok
  def close(%__MODULE__{state: state}) when is_pid(state), do: State.close(state)
  def close(%__MODULE__{}), do: :ok

  defp parse_options(options) do
    case Options.parse(options) do
      {:ok, parsed} ->
        {:ok, parsed}

      {:error, {:invalid_option, option} = cause} ->
        Regc.Error.result(
          :client,
          :invalid_option,
          Options.error_message(option),
          cause: cause
        )
    end
  end

  defp normalize_hosts(hosts) when is_map(hosts) do
    case Regc.Host.normalize_all(hosts) do
      {:ok, configs} ->
        {:ok, hosts, configs}

      {:error, reason} ->
        configuration_error("hosts contain an invalid entry: #{inspect(reason)}")
    end
  end

  defp normalize_hosts(hosts) when is_list(hosts) do
    if Keyword.keyword?(hosts),
      do: normalize_hosts(Map.new(hosts)),
      else: configuration_error("hosts must be a map or keyword list")
  end

  defp normalize_hosts(_hosts), do: configuration_error("hosts must be a map or keyword list")

  defp validate_credentials(credentials) do
    if Regc.Credential.provider_valid?(credentials),
      do: :ok,
      else: configuration_error("credentials provider is invalid")
  end

  defp normalize_backends(backends) when is_map(backends) do
    if Enum.all?(backends, fn {scheme, backend} ->
         is_binary(scheme) and is_atom(backend)
       end) do
      {:ok, backends}
    else
      configuration_error("backends must map scheme strings to modules")
    end
  end

  defp normalize_backends(backends) when is_list(backends) do
    if Keyword.keyword?(backends) do
      backends
      |> Map.new(fn {scheme, backend} -> {to_string(scheme), backend} end)
      |> normalize_backends()
    else
      configuration_error("backends must be a map or keyword list")
    end
  end

  defp normalize_backends(_backends),
    do: configuration_error("backends must be a map or keyword list")

  defp fetch_backend(client, scheme) do
    case Map.fetch(client.backends, scheme) do
      {:ok, backend} ->
        {:ok, backend}

      :error ->
        Regc.Error.result(
          :backend,
          :backend_unsupported,
          "no backend is configured for #{scheme}",
          metadata: %{scheme: scheme}
        )
    end
  end

  defp configuration_error(message) do
    Regc.Error.result(:client, :invalid_option, message)
  end

  defp put_client_context(options, client) do
    options
    |> Keyword.put(:credentials, client.credentials)
    |> Keyword.put(:client_state, client.state)
    |> Keyword.put(:hosts, client.hosts)
    |> Keyword.put(:host_configs, client.host_configs)
  end
end
