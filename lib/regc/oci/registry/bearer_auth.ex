defmodule Regc.Oci.Registry.BearerAuth do
  @moduledoc false

  alias Regc.Oci.{Options, Reference}
  alias Regc.Oci.Registry.{BearerChallenge, Subject, TransportPolicy}
  alias Regc.Oci.Registry.BearerAuth.RealmPolicy
  alias Regc.Oci.Transport.{Request, Response}

  @max_token_bytes 64 * 1024

  @spec authenticate(Response.t(), Request.t(), Options.t(), Reference.t(), Subject.t()) ::
          {:ok, Response.t()} | {:error, Regc.Oci.Error.t()}
  def authenticate(
        %Response{status: 401, headers: headers} = response,
        %Request{} = request,
        %Options{} = options,
        %Reference{} = reference,
        %Subject{} = subject
      ) do
    case challenge(headers) do
      {:ok, challenge} ->
        with {:ok, token_request} <-
               token_request(challenge, response, request, options, reference, subject),
             {:ok, token_response} <-
               TransportPolicy.request(
                 token_request,
                 options,
                 reference,
                 subject,
                 body_too_large: fn details ->
                   token_too_large(reference, subject, details)
                 end
               ),
             {:ok, token} <- decode_token(token_response, reference, subject) do
          request
          |> authorize(token)
          |> TransportPolicy.request(options, reference, subject)
        end

      :error ->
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

  defp challenge(headers) when is_map(headers) do
    headers
    |> Map.get("www-authenticate")
    |> BearerChallenge.parse()
  end

  defp challenge(_headers), do: :error

  defp token_request(challenge, response, request, options, reference, subject) do
    with {:ok, uri, resolved_addresses} <-
           RealmPolicy.validate(challenge.realm, response, request, options) do
      query =
        %{"scope" => scope(reference, subject)}
        |> maybe_put("service", challenge.service)
        |> URI.encode_query()

      uri = %{uri | query: append_query(uri.query, query)}

      {:ok,
       %Request{
         method: :get,
         url: URI.to_string(uri),
         max_body_bytes: @max_token_bytes,
         resolved_addresses: resolved_addresses,
         headers: [
           {"accept", "application/json"},
           {"accept-encoding", "identity"},
           {"user-agent", Regc.Oci.Transport.user_agent()}
         ]
       }}
    else
      {:error, :unsafe_realm} ->
        authentication_error(reference, subject, "registry returned an unsafe bearer realm")

      {:error, {:transport, cause}} ->
        Subject.fetch_error(
          subject,
          :transport_error,
          "registry authentication request failed",
          reference,
          cause: cause,
          retryable?: Regc.Oci.Transport.retryable_error?(cause)
        )
    end
  end

  defp maybe_put(parameters, _name, nil), do: parameters
  defp maybe_put(parameters, name, value), do: Map.put(parameters, name, value)

  defp append_query(nil, query), do: query
  defp append_query("", query), do: query
  defp append_query(existing, query), do: "#{existing}&#{query}"

  defp scope(_reference, %Subject{kind: :catalog}), do: "registry:catalog:*"
  defp scope(reference, _subject), do: "repository:#{reference.repository}:pull"

  defp decode_token(%Response{status: 200, body: body}, reference, subject)
       when byte_size(body) > @max_token_bytes do
    authentication_error(
      reference,
      subject,
      "registry token response exceeds the configured byte limit",
      details: %{actual: byte_size(body), limit: @max_token_bytes}
    )
  end

  defp decode_token(%Response{status: 200, body: body}, reference, subject) do
    case JSON.decode(body) do
      {:ok, document} when is_map(document) ->
        token =
          Enum.find(
            [document["token"], document["access_token"]],
            &valid_token?/1
          )

        if is_binary(token),
          do: {:ok, token},
          else: authentication_error(reference, subject, "registry returned an invalid token")

      {:ok, _document} ->
        authentication_error(reference, subject, "registry returned an invalid token")

      {:error, cause} ->
        authentication_error(
          reference,
          subject,
          "registry returned an invalid token response",
          cause: cause
        )
    end
  end

  defp decode_token(%Response{status: status}, reference, subject)
       when is_integer(status) and status in 100..599 do
    authentication_error(reference, subject, "registry authentication failed", status: status)
  end

  defp decode_token(_response, reference, subject) do
    authentication_error(reference, subject, "registry returned an invalid token response")
  end

  defp authorize(request, token) do
    %{request | headers: [{"authorization", "Bearer #{token}"} | request.headers]}
  end

  defp valid_token?(token) when is_binary(token) do
    Regex.match?(~r/\A[A-Za-z0-9\-._~+\/]+=*\z/, token)
  end

  defp valid_token?(_token), do: false

  defp token_too_large(reference, subject, details) do
    authentication_error(
      reference,
      subject,
      "registry token response exceeds the configured byte limit",
      details: details
    )
  end

  defp authentication_error(reference, subject, message, opts \\ []) do
    Subject.fetch_error(subject, :unauthorized, message, reference, opts)
  end
end
