defmodule Regc.Registry.TokenCache do
  @moduledoc false

  alias Regc.Client.State
  alias Regc.Credential

  @spec key(String.t(), String.t() | nil, Credential.t(), [String.t()]) :: term()
  def key(realm, service, %Credential{} = credential, scopes) do
    {
      normalize_realm(realm),
      service || "",
      credential.username || "",
      Credential.identity(credential),
      scopes |> Enum.uniq() |> Enum.sort()
    }
  end

  @spec get(pid() | nil, term()) :: {:ok, map()} | {:stale, map()} | :miss
  def get(nil, _key), do: :miss
  def get(pid, key) when is_pid(pid), do: State.token_get(pid, key)

  @spec put(pid() | nil, term(), map()) :: :ok
  def put(nil, _key, _token), do: :ok
  def put(pid, key, token) when is_pid(pid), do: State.token_put(pid, key, token)

  @spec delete(pid() | nil, term()) :: :ok
  def delete(nil, _key), do: :ok
  def delete(pid, key) when is_pid(pid), do: State.token_delete(pid, key)

  defp normalize_realm(realm) do
    case URI.new(realm) do
      {:ok, uri} ->
        uri
        |> Map.update!(:scheme, &String.downcase/1)
        |> Map.update!(:host, &String.downcase/1)
        |> normalize_port()
        |> URI.to_string()

      {:error, _reason} ->
        realm
    end
  end

  defp normalize_port(%URI{scheme: "https", port: 443} = uri), do: %{uri | port: nil}
  defp normalize_port(%URI{scheme: "http", port: 80} = uri), do: %{uri | port: nil}
  defp normalize_port(uri), do: uri
end
