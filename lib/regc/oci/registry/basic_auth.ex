defmodule Regc.Oci.Registry.BasicAuth do
  @moduledoc false

  alias Regc.{Credential, Host}
  alias Regc.Oci.{Options, Reference}
  alias Regc.Oci.Registry.{Auth, Subject, TransportPolicy}
  alias Regc.Oci.Transport.{Request, Response}

  @basic_challenge ~r/(?:\A|,)[\t ]*Basic(?:[\t ]|\z)/i

  @spec authenticate(Response.t(), Request.t(), Options.t(), Reference.t(), Subject.t()) ::
          {:ok, Response.t()} | {:error, Regc.Oci.Error.t()}
  def authenticate(
        %Response{status: 401, headers: headers} = response,
        %Request{} = request,
        %Options{} = options,
        %Reference{} = reference,
        %Subject{} = subject
      ) do
    if basic_challenge?(headers) do
      case Credential.fetch(options.credentials, Host.credential_name(reference)) do
        {:ok, %Credential{username: username, password: password}}
        when is_binary(username) and is_binary(password) ->
          close_response(response)

          encoded = Base.encode64(username <> ":" <> password)

          request
          |> Auth.authorize("Basic " <> encoded)
          |> TransportPolicy.request(options, reference, subject)

        {:ok, %Credential{}} ->
          {:ok, response}

        :none ->
          {:ok, response}

        {:error, reason} ->
          close_response(response)

          Subject.fetch_error(
            subject,
            :unauthorized,
            "registry credential lookup failed",
            reference,
            cause: reason
          )
      end
    else
      {:ok, response}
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

  defp basic_challenge?(headers) when is_map(headers) do
    case Map.get(headers, "www-authenticate") do
      value when is_binary(value) -> Regex.match?(@basic_challenge, value)
      _missing -> false
    end
  end

  defp close_response(%Response{close: close}) when is_function(close, 0) do
    _ = close.()
    :ok
  end

  defp close_response(_response), do: :ok
end
