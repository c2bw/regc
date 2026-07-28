defmodule Regc.Oci.Registry.Auth do
  @moduledoc false

  alias Regc.{Credential, Host}
  alias Regc.Oci.{Options, Reference}
  alias Regc.Oci.Registry.{BasicAuth, BearerAuth, BearerChallenge, Subject}
  alias Regc.Oci.Transport.{Request, Response}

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

      {:ok, %Credential{}} ->
        {:ok, request}

      :none ->
        {:ok, request}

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
end
