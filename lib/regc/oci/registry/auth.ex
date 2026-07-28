defmodule Regc.Oci.Registry.Auth do
  @moduledoc false

  alias Regc.{Credential, Host}
  alias Regc.Oci.{Options, Reference}
  alias Regc.Oci.Registry.{BasicAuth, BearerAuth, BearerChallenge, Subject}
  alias Regc.Oci.Transport.{Request, Response}
  alias Regc.Registry.{AuthCache, TokenCache}

  @spec prepare(Request.t(), Options.t(), Reference.t(), Subject.t()) ::
          {:ok, Request.t()} | {:error, Regc.Oci.Error.t()}
  def prepare(
        %Request{} = request,
        %Options{} = options,
        %Reference{} = reference,
        %Subject{} = subject
      ) do
    case Credential.fetch(options.credentials, Host.credential_name(reference)) do
      {:ok, %Credential{registry_token: token}} when is_binary(token) ->
        {:ok, authorize(request, "Bearer " <> token)}

      {:ok, %Credential{} = credential} ->
        {:ok, prepare_cached(request, options, reference, credential)}

      :none ->
        {:ok, prepare_cached(request, options, reference, %Credential{})}

      {:error, reason} ->
        Subject.fetch_error(
          subject,
          :unauthorized,
          "registry credential lookup failed",
          reference,
          cause: reason
        )
    end
  end

  @spec authenticate(Response.t(), Request.t(), Options.t(), Reference.t(), Subject.t()) ::
          {:ok, Response.t()} | {:error, Regc.Oci.Error.t()}
  def authenticate(
        %Response{status: 401, headers: headers} = response,
        %Request{} = request,
        %Options{} = options,
        %Reference{} = reference,
        %Subject{} = subject
      ) do
    case headers |> Map.get("www-authenticate") |> BearerChallenge.parse() do
      {:ok, _challenge} ->
        BearerAuth.authenticate(response, request, options, reference, subject)

      :error ->
        BasicAuth.authenticate(response, request, options, reference, subject)
    end
  end

  def authenticate(
        %Response{} = response,
        %Request{},
        %Options{},
        %Reference{},
        %Subject{}
      ),
      do: {:ok, response}

  @doc false
  @spec authorize(Request.t(), String.t()) :: Request.t()
  def authorize(%Request{} = request, value) do
    headers =
      request.headers
      |> Enum.reject(fn {name, _value} -> String.downcase(to_string(name)) == "authorization" end)

    %{request | headers: [{"authorization", value} | headers]}
  end

  defp prepare_cached(request, options, reference, credential) do
    key = AuthCache.key(request, reference, credential, options.auth_actions)

    case AuthCache.get(options.client_state, key) do
      {:ok, %{scheme: :bearer, token_key: token_key}} ->
        case TokenCache.get(options.client_state, token_key) do
          {:ok, token} ->
            authorize(request, "Bearer " <> token.token)

          _stale_or_missing ->
            AuthCache.delete(options.client_state, key)
            request
        end

      {:ok, %{scheme: :basic}} ->
        basic_authorize(request, credential, options, key)

      :miss ->
        request
    end
  end

  defp basic_authorize(
         request,
         %Credential{username: username, password: password},
         _options,
         _key
       )
       when is_binary(username) and is_binary(password) do
    authorize(request, "Basic " <> Base.encode64(username <> ":" <> password))
  end

  defp basic_authorize(request, _credential, options, key) do
    AuthCache.delete(options.client_state, key)
    request
  end
end
