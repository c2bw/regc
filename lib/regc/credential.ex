defmodule Regc.Credential do
  @moduledoc """
  Registry credentials used by Basic and Bearer authentication.

  Credential providers may be a credential, a host-keyed map, a one-argument
  function, a module exporting `fetch/1`, or `{module, state}` where the module
  exports `fetch/2`. Provider callbacks may return a credential directly,
  `{:ok, credential}`, `:none`, or `{:error, reason}`.
  """

  @enforce_keys []
  defstruct [:username, :password, :refresh_token, :registry_token]

  @type t :: %__MODULE__{
          username: String.t() | nil,
          password: String.t() | nil,
          refresh_token: String.t() | nil,
          registry_token: String.t() | nil
        }

  @type input ::
          t()
          | keyword()
          | map()
          | {:basic, String.t(), String.t()}
          | {:identity_token, String.t()}
          | {:refresh_token, String.t()}
          | {:bearer, String.t()}

  @type provider ::
          nil
          | input()
          | %{optional(String.t()) => input()}
          | (String.t() -> term())
          | module()
          | {module(), term()}

  @doc """
  Builds and validates one credential.
  """
  @spec new(keyword() | map()) :: t()
  def new(values \\ []) do
    case normalize(values) do
      {:ok, credential} -> credential
      {:error, reason} -> raise ArgumentError, "invalid registry credential: #{inspect(reason)}"
    end
  end

  @doc false
  @spec normalize(term()) :: {:ok, t()} | {:error, term()}
  def normalize(%__MODULE__{} = credential), do: validate(credential)

  def normalize({:basic, username, password}) do
    validate(%__MODULE__{username: username, password: password})
  end

  def normalize({kind, token}) when kind in [:identity_token, :refresh_token] do
    validate(%__MODULE__{refresh_token: token})
  end

  def normalize({:bearer, token}) do
    validate(%__MODULE__{registry_token: token})
  end

  def normalize(values) when is_list(values) do
    if Keyword.keyword?(values),
      do: values |> Map.new() |> normalize(),
      else: {:error, :invalid_credential}
  end

  def normalize(values) when is_map(values) do
    if credential_map?(values) do
      validate(%__MODULE__{
        username: value(values, :username, "username") || value(values, :user, "user"),
        password: value(values, :password, "password") || value(values, :pass, "pass"),
        refresh_token:
          value(values, :refresh_token, "refresh_token") ||
            value(values, :identity_token, "identity_token"),
        registry_token: value(values, :registry_token, "registry_token")
      })
    else
      {:error, :invalid_credential}
    end
  end

  def normalize(_credential), do: {:error, :invalid_credential}

  @doc false
  @spec provider_valid?(term()) :: boolean()
  def provider_valid?(nil), do: true
  def provider_valid?(provider) when is_function(provider, 1), do: true

  def provider_valid?({kind, _token} = provider)
      when kind in [:identity_token, :refresh_token, :bearer],
      do: match?({:ok, %__MODULE__{}}, normalize(provider))

  def provider_valid?({module, _state}) when is_atom(module),
    do: function_exported?(module, :fetch, 2)

  def provider_valid?(module) when is_atom(module),
    do: function_exported?(module, :fetch, 1)

  def provider_valid?(provider) when is_map(provider) do
    match?({:ok, %__MODULE__{}}, normalize(provider)) or
      Enum.all?(provider, fn
        {host, credential} when is_binary(host) ->
          match?({:ok, %__MODULE__{}}, normalize(credential))

        _entry ->
          false
      end)
  end

  def provider_valid?(provider),
    do: match?({:ok, %__MODULE__{}}, normalize(provider))

  @doc false
  @spec fetch(provider(), String.t()) ::
          {:ok, t()} | :none | {:error, term()}
  def fetch(nil, _host), do: :none

  def fetch(provider, host) when is_function(provider, 1) do
    invoke(fn -> provider.(host) end)
  end

  def fetch({kind, _token} = credential, _host)
      when kind in [:identity_token, :refresh_token, :bearer],
      do: normalize(credential)

  def fetch({module, state}, host) when is_atom(module) do
    invoke(fn -> module.fetch(host, state) end)
  end

  def fetch(module, host) when is_atom(module) do
    invoke(fn -> module.fetch(host) end)
  end

  def fetch(provider, host) when is_map(provider) do
    if credential_map?(provider) do
      normalize(provider)
    else
      provider
      |> fetch_host_entry(host)
      |> case do
        {:ok, credential} -> normalize(credential)
        :error -> :none
      end
    end
  end

  def fetch(provider, _host), do: normalize(provider)

  @doc false
  @spec identity(t()) :: String.t()
  def identity(%__MODULE__{} = credential) do
    credential
    |> Map.from_struct()
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  @doc false
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{} = credential) do
    Enum.all?(
      [
        credential.username,
        credential.password,
        credential.refresh_token,
        credential.registry_token
      ],
      &is_nil/1
    )
  end

  defp validate(%__MODULE__{} = credential) do
    cond do
      not optional_string?(credential.username) ->
        {:error, :invalid_username}

      not optional_string?(credential.password) ->
        {:error, :invalid_password}

      not optional_token?(credential.refresh_token) ->
        {:error, :invalid_refresh_token}

      not optional_token?(credential.registry_token) ->
        {:error, :invalid_registry_token}

      present?(credential.username) != present?(credential.password) ->
        {:error, :incomplete_basic_credential}

      true ->
        {:ok, normalize_empty(credential)}
    end
  end

  defp invoke(fun) do
    fun.()
    |> case do
      {:ok, credential} -> normalize(credential)
      {:error, _reason} = error -> error
      :none -> :none
      nil -> :none
      credential -> normalize(credential)
    end
  rescue
    cause -> {:error, {:credential_provider, cause}}
  catch
    kind, cause -> {:error, {:credential_provider, {kind, cause}}}
  end

  defp fetch_host_entry(provider, host) do
    candidates =
      if String.downcase(host) in ["docker.io", "index.docker.io", "registry-1.docker.io"] do
        [host, String.downcase(host), "docker.io", "https://index.docker.io/v1/"]
      else
        [host, String.downcase(host)]
      end

    Enum.find_value(candidates, :error, fn candidate ->
      case Map.fetch(provider, candidate) do
        {:ok, credential} -> {:ok, credential}
        :error -> false
      end
    end)
  end

  defp credential_map?(map) do
    keys = Map.keys(map)

    Enum.any?(keys, fn key ->
      key in [
        :username,
        "username",
        :user,
        "user",
        :password,
        "password",
        :pass,
        "pass",
        :refresh_token,
        "refresh_token",
        :identity_token,
        "identity_token",
        :registry_token,
        "registry_token"
      ]
    end) or map_size(map) == 0
  end

  defp value(map, atom_key, string_key),
    do: Map.get(map, atom_key, Map.get(map, string_key))

  defp optional_string?(nil), do: true
  defp optional_string?(value), do: is_binary(value) and value != ""

  defp optional_token?(nil), do: true

  defp optional_token?(value) when is_binary(value) and value != "" do
    not String.contains?(value, ["\r", "\n", <<0>>])
  end

  defp optional_token?(_value), do: false

  defp present?(value), do: is_binary(value) and value != ""

  defp normalize_empty(credential) do
    %{
      credential
      | username: blank_to_nil(credential.username),
        password: blank_to_nil(credential.password),
        refresh_token: blank_to_nil(credential.refresh_token),
        registry_token: blank_to_nil(credential.registry_token)
    }
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value
end
