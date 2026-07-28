defmodule Regc.Credential.DockerConfig do
  @moduledoc """
  Loads inline credentials from a Docker-compatible `config.json`.

  The returned host-keyed map can be passed directly as
  `Regc.Client.new(credentials: credentials)`. Inline `auth`,
  `identitytoken`, and `registrytoken` entries are supported. External Docker
  credential helpers are intentionally left to a separate provider adapter.
  """

  alias Regc.Credential

  @spec load(String.t() | nil) ::
          {:ok, %{optional(String.t()) => Credential.t()}} | {:error, Regc.Error.t()}
  def load(path \\ nil) do
    path = path || default_path()

    with {:ok, body} <- read(path),
         {:ok, document} <- decode(body, path),
         {:ok, credentials} <- decode_auths(document, path) do
      {:ok, credentials}
    end
  end

  @spec load!(String.t() | nil) :: %{optional(String.t()) => Credential.t()}
  def load!(path \\ nil) do
    case load(path) do
      {:ok, credentials} -> credentials
      {:error, error} -> raise error
    end
  end

  defp default_path do
    case System.get_env("DOCKER_CONFIG") do
      directory when is_binary(directory) and directory != "" ->
        Path.join(directory, "config.json")

      _unset ->
        Path.join(System.user_home!(), ".docker/config.json")
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, body} ->
        {:ok, body}

      {:error, reason} ->
        Regc.Error.result(
          :credential_config,
          :read_failed,
          "Docker credential configuration could not be read",
          cause: reason,
          metadata: %{path: path}
        )
    end
  end

  defp decode(body, path) do
    case JSON.decode(body) do
      {:ok, document} when is_map(document) ->
        {:ok, document}

      {:ok, _other} ->
        invalid_config(path, "Docker credential configuration must be a JSON object")

      {:error, reason} ->
        invalid_config(path, "Docker credential configuration contains invalid JSON",
          cause: reason
        )
    end
  end

  defp decode_auths(%{"auths" => auths}, path) when is_map(auths) do
    Enum.reduce_while(auths, {:ok, %{}}, fn {host, entry}, {:ok, credentials} ->
      case decode_entry(host, entry) do
        {:ok, nil} ->
          {:cont, {:ok, credentials}}

        {:ok, credential} ->
          {:cont, {:ok, Map.put(credentials, normalize_host(host), credential)}}

        {:error, reason} ->
          {:halt,
           invalid_config(path, "Docker credential configuration contains an invalid auth entry",
             cause: reason,
             details: %{host: host}
           )}
      end
    end)
  end

  defp decode_auths(document, _path) when is_map(document), do: {:ok, %{}}

  defp decode_entry(host, entry) when is_binary(host) and is_map(entry) do
    with {:ok, basic} <- decode_basic(entry["auth"]),
         values <-
           %{
             username: basic && elem(basic, 0),
             password: basic && elem(basic, 1),
             refresh_token: entry["identitytoken"],
             registry_token: entry["registrytoken"]
           },
         {:ok, credential} <- Credential.normalize(values) do
      if Credential.empty?(credential), do: {:ok, nil}, else: {:ok, credential}
    end
  end

  defp decode_entry(_host, _entry), do: {:error, :invalid_auth_entry}

  defp decode_basic(nil), do: {:ok, nil}
  defp decode_basic(""), do: {:ok, nil}

  defp decode_basic(encoded) when is_binary(encoded) do
    with {:ok, decoded} <- Base.decode64(encoded),
         [username, password] <- String.split(decoded, ":", parts: 2),
         true <- username != "" and password != "" do
      {:ok, {username, password}}
    else
      _invalid -> {:error, :invalid_auth}
    end
  end

  defp decode_basic(_encoded), do: {:error, :invalid_auth}

  defp normalize_host(host) do
    normalized =
      host
      |> String.trim()
      |> String.replace(~r/\Ahttps?:\/\//i, "")
      |> String.trim_trailing("/")
      |> String.downcase()

    if normalized in ["index.docker.io/v1", "registry-1.docker.io", "docker.io"],
      do: "docker.io",
      else: normalized
  end

  defp invalid_config(path, message, opts \\ []) do
    Regc.Error.result(
      :credential_config,
      :invalid_config,
      message,
      Keyword.put(opts, :metadata, %{path: path})
    )
  end
end
