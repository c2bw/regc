defmodule Regc.Oci.Registry.BasicAuth do
  @moduledoc false

  alias Regc.{Credential, Host}
  alias Regc.Oci.{Options, Reference}
  alias Regc.Oci.Registry.{Auth, Subject, TransportPolicy}
  alias Regc.Oci.Transport.{Request, Response}
  alias Regc.Registry.AuthCache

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
          encoded = Base.encode64(username <> ":" <> password)

          key =
            AuthCache.key(
              request,
              reference,
              credential(username, password),
              options.auth_actions
            )

          if request_has_basic?(request, encoded) do
            AuthCache.delete(options.client_state, key)
            {:ok, response}
          else
            with :ok <- replayable(request, response, reference, subject) do
              close_response(response)

              AuthCache.put(options.client_state, key, %{scheme: :basic})

              result =
                request
                |> Auth.authorize("Basic " <> encoded)
                |> TransportPolicy.request(options, reference, subject)

              if match?({:ok, %Response{status: 401}}, result),
                do: AuthCache.delete(options.client_state, key)

              result
            end
          end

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

  defp replayable(%Request{} = request, response, reference, subject) do
    if Request.replayable?(request) do
      :ok
    else
      close_response(response)

      Subject.fetch_error(
        subject,
        :non_replayable_body,
        "authentication challenge requires replaying a one-shot request body",
        reference,
        cause: :non_replayable_body
      )
    end
  end

  defp request_has_basic?(request, encoded) do
    Enum.any?(request.headers, fn {name, value} ->
      String.downcase(to_string(name)) == "authorization" and
        value == "Basic " <> encoded
    end)
  end

  defp credential(username, password),
    do: %Credential{username: username, password: password}
end
