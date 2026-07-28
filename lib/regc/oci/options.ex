defmodule Regc.Oci.Options do
  @moduledoc """
  Normalized options passed to custom registry transports.

  Public `Regc` functions accept these options as a keyword list. A transport
  module implementing `Regc.Oci.Transport` receives this struct after the
  values have been validated and defaults have been applied.
  """

  @max_timeout 0xFFFF_FFFF
  @option_schema [
    allow_insecure: %{
      default: false,
      rule: :boolean,
      context: :reference,
      message: "allow_insecure must be a boolean"
    },
    max_manifest_bytes: %{
      default: 4 * 1024 * 1024,
      rule: :non_negative,
      context: :resolution,
      message: "max_manifest_bytes must be a non-negative integer"
    },
    max_config_bytes: %{
      default: 4 * 1024 * 1024,
      rule: :non_negative,
      context: :resolution,
      message: "max_config_bytes must be a non-negative integer"
    },
    max_index_depth: %{
      default: 8,
      rule: :non_negative,
      context: :resolution,
      message: "max_index_depth must be a non-negative integer"
    },
    max_index_manifests: %{
      default: 64,
      rule: :non_negative,
      context: :resolution,
      message: "max_index_manifests must be a non-negative integer"
    },
    timeout: %{
      default: 15_000,
      rule: :timeout,
      context: :fetch,
      message: "timeout is invalid"
    },
    connect_timeout: %{
      default: 5_000,
      rule: :timeout,
      context: :fetch,
      message: "connect_timeout is invalid"
    },
    max_redirects: %{
      default: 5,
      rule: :non_negative,
      context: :fetch,
      message: "max_redirects must be a non-negative integer"
    },
    max_retries: %{
      default: 2,
      rule: :non_negative,
      context: :fetch,
      message: "max_retries must be a non-negative integer"
    },
    retry_backoff: %{
      default: 100,
      rule: :non_negative,
      context: :fetch,
      message: "retry_backoff must be a non-negative integer"
    },
    retry_max_delay: %{
      default: 5_000,
      rule: :non_negative,
      context: :fetch,
      message: "retry_max_delay must be a non-negative integer"
    },
    resolver: %{
      default: nil,
      rule: :resolver,
      context: :fetch,
      message: "resolver is invalid"
    },
    transport: %{
      default: nil,
      rule: :transport,
      context: :fetch,
      message: "transport is invalid"
    },
    transport_options: %{
      default: [],
      rule: :keyword,
      context: :fetch,
      message: "transport_options must be a keyword list"
    },
    credentials: %{
      default: nil,
      rule: :credentials,
      context: :fetch,
      message: "credentials provider is invalid"
    },
    client_state: %{
      default: nil,
      rule: :client_state,
      context: :fetch,
      message: "client state is invalid"
    },
    hosts: %{
      default: %{},
      rule: :map,
      context: :fetch,
      message: "hosts must be a map"
    },
    host_configs: %{
      default: %{},
      rule: :map,
      context: :fetch,
      message: "host_configs must be a map"
    },
    auth_actions: %{
      default: [:pull],
      rule: :auth_actions,
      context: :fetch,
      message: "auth_actions must contain pull, push, or delete"
    }
  ]
  @option_metadata Map.new(@option_schema)
  @option_names Keyword.keys(@option_schema)
  @known_options [:platform | @option_names]
  @option_fields Enum.map(@option_schema, fn {name, metadata} ->
                   {name, metadata.default}
                 end)

  defstruct [platform: nil] ++ @option_fields

  @type t :: %__MODULE__{
          allow_insecure: boolean(),
          auth_actions: [:pull | :push | :delete],
          client_state: pid() | nil,
          connect_timeout: option_timeout(),
          credentials: Regc.Credential.provider(),
          host_configs: %{optional(String.t()) => Regc.Host.t()},
          hosts: map(),
          max_config_bytes: non_neg_integer(),
          max_index_depth: non_neg_integer(),
          max_index_manifests: non_neg_integer(),
          max_manifest_bytes: non_neg_integer(),
          max_redirects: non_neg_integer(),
          max_retries: non_neg_integer(),
          platform: term(),
          resolver: function() | nil,
          retry_backoff: non_neg_integer(),
          retry_max_delay: non_neg_integer(),
          timeout: option_timeout(),
          transport: function() | module() | nil,
          transport_options: keyword()
        }

  @type option_timeout :: non_neg_integer() | :infinity

  @spec parse(keyword() | t()) :: {:ok, t()} | {:error, {:invalid_option, atom()}}
  def parse(%__MODULE__{} = options), do: validate(options)

  def parse(opts) when is_list(opts) do
    with true <- Keyword.keyword?(opts),
         :ok <- validate_known_options(opts),
         :ok <- validate_keyword_options(opts) do
      {:ok, from_keyword(opts)}
    else
      false -> {:error, {:invalid_option, :options}}
      {:error, {:invalid_option, _name}} = error -> error
    end
  end

  def parse(_opts), do: {:error, {:invalid_option, :options}}

  @spec validate(t()) :: {:ok, t()} | {:error, {:invalid_option, atom()}}
  def validate(%__MODULE__{} = options) do
    with :ok <- validate_effective_options(options) do
      {:ok, options}
    end
  end

  @doc false
  @spec error_message(atom()) :: String.t()
  def error_message(:options), do: "options must be a keyword list"

  def error_message(name) do
    case Map.fetch(@option_metadata, name) do
      {:ok, metadata} -> metadata.message
      :error -> "#{name} is invalid"
    end
  end

  @doc false
  @spec error_context(atom()) :: :reference | :resolution | :fetch
  def error_context(:options), do: :reference

  def error_context(name) do
    case Map.fetch(@option_metadata, name) do
      {:ok, metadata} -> metadata.context
      :error -> :fetch
    end
  end

  defp from_keyword(opts) do
    fields =
      Enum.reduce(@option_fields, %{platform: Keyword.get(opts, :platform)}, fn
        {name, default}, fields ->
          Map.put(fields, name, Keyword.get(opts, name, default))
      end)

    struct!(__MODULE__, fields)
  end

  defp validate_known_options(opts) do
    case Enum.find(Keyword.keys(opts), &(&1 not in @known_options)) do
      nil -> :ok
      name -> {:error, {:invalid_option, name}}
    end
  end

  defp validate_keyword_options(opts) do
    validate_schema(fn name, metadata ->
      case Keyword.fetch(opts, name) do
        {:ok, configured} ->
          validate_value(configured, metadata.rule, name, :configured)

        :error ->
          validate_value(metadata.default, metadata.rule, name, :effective)
      end
    end)
  end

  defp validate_effective_options(options) do
    validate_schema(fn name, metadata ->
      validate_value(Map.fetch!(options, name), metadata.rule, name, :effective)
    end)
  end

  defp validate_schema(validator) do
    Enum.reduce_while(@option_schema, :ok, fn {name, metadata}, :ok ->
      case validator.(name, metadata) do
        :ok -> {:cont, :ok}
        {:error, {:invalid_option, ^name}} = error -> {:halt, error}
      end
    end)
  end

  defp validate_value(value, :boolean, _name, _source) when is_boolean(value), do: :ok

  defp validate_value(value, :non_negative, _name, _source)
       when is_integer(value) and value >= 0,
       do: :ok

  defp validate_value(:infinity, :timeout, _name, _source), do: :ok

  defp validate_value(value, :timeout, _name, _source)
       when is_integer(value) and value in 0..@max_timeout,
       do: :ok

  defp validate_value(nil, :resolver, _name, _source), do: :ok
  defp validate_value(resolver, :resolver, _name, _source) when is_function(resolver, 2), do: :ok

  defp validate_value(nil, :transport, _name, _source), do: :ok

  defp validate_value(transport, :transport, _name, _source)
       when is_function(transport, 1) or is_atom(transport),
       do: :ok

  defp validate_value(value, :keyword, name, _source) when is_list(value) do
    if Keyword.keyword?(value), do: :ok, else: {:error, {:invalid_option, name}}
  end

  defp validate_value(value, :credentials, _name, _source) do
    if Regc.Credential.provider_valid?(value),
      do: :ok,
      else: {:error, {:invalid_option, :credentials}}
  end

  defp validate_value(nil, :client_state, _name, _source), do: :ok
  defp validate_value(value, :client_state, _name, _source) when is_pid(value), do: :ok
  defp validate_value(value, :map, _name, _source) when is_map(value), do: :ok

  defp validate_value(value, :auth_actions, _name, _source) when is_list(value) do
    if value != [] and Enum.all?(value, &(&1 in [:pull, :push, :delete])),
      do: :ok,
      else: {:error, {:invalid_option, :auth_actions}}
  end

  defp validate_value(_value, _rule, name, _source), do: {:error, {:invalid_option, name}}
end
