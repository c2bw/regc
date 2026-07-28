defmodule Regc.Registry.AuthCache do
  @moduledoc false

  alias Regc.Client.State
  alias Regc.Credential
  alias Regc.Oci.Reference
  alias Regc.Oci.Transport.Request

  @action_order [:pull, :push, :delete]

  @spec key(Request.t(), Reference.t(), Credential.t(), [atom()]) :: term()
  def key(%Request{} = request, %Reference{} = reference, %Credential{} = credential, actions) do
    {
      origin(request.url),
      reference.repository,
      Credential.identity(credential),
      Enum.filter(@action_order, &(&1 in actions)),
      request
      |> Map.get(:metadata, %{})
      |> Map.get(:auth_scopes, [])
      |> Enum.sort()
    }
  end

  @spec get(pid() | nil, term()) :: {:ok, map()} | :miss
  def get(state, key) when is_pid(state), do: State.auth_get(state, key)
  def get(_state, _key), do: :miss

  @spec put(pid() | nil, term(), map()) :: :ok
  def put(state, key, value) when is_pid(state), do: State.auth_put(state, key, value)
  def put(_state, _key, _value), do: :ok

  @spec delete(pid() | nil, term()) :: :ok
  def delete(state, key) when is_pid(state), do: State.auth_delete(state, key)
  def delete(_state, _key), do: :ok

  defp origin(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port}
      when is_binary(scheme) and is_binary(host) ->
        {String.downcase(scheme), String.downcase(host), port}

      _invalid ->
        url
    end
  end
end
