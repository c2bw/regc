defmodule Regc.Oci.Registry.BearerAuth do
  @moduledoc false

  alias Regc.{Credential, Host}
  alias Regc.Oci.{Options, Reference}
  alias Regc.Oci.Registry.{Auth, BearerChallenge, Subject, TransportPolicy}
  alias Regc.Oci.Registry.BearerAuth.RealmPolicy
  alias Regc.Oci.Transport.{Request, Response}
  alias Regc.Registry.{AuthCache, TokenCache}

  @max_token_bytes 64 * 1024
  @min_token_life_seconds 60
  @token_expiry_buffer_ms 5_000
  @client_id "regc"
  @action_order [:pull, :push, :delete]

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
        with :ok <- replayable(request, response, reference, subject),
             {:ok, credential} <- credential(options, reference, subject),
             {:ok, context} <-
               context(
                 challenge,
                 credential,
                 response,
                 request,
                 options,
                 reference,
                 subject
               ) do
          close_response(response)
          authenticate_context(context, request, options, reference, subject)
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

  defp authenticate_context(context, request, options, reference, subject) do
    case TokenCache.get(options.client_state, context.cache_key) do
      {:ok, token} ->
        if request_has_bearer?(request, token.token) do
          TokenCache.delete(options.client_state, context.cache_key)
          AuthCache.delete(options.client_state, context.preauth_key)

          with {:ok, fresh} <-
                 request_token(context, token.refresh_token, options, reference, subject) do
            request_with_token(fresh, false, context, request, options, reference, subject)
          end
        else
          request_with_token(token, true, context, request, options, reference, subject)
        end

      {:stale, token} ->
        with {:ok, fresh} <-
               request_token(context, token.refresh_token, options, reference, subject) do
          request_with_token(fresh, false, context, request, options, reference, subject)
        end

      :miss ->
        with {:ok, token} <- request_token(context, nil, options, reference, subject) do
          request_with_token(token, false, context, request, options, reference, subject)
        end
    end
  end

  defp request_with_token(
         token,
         cached?,
         context,
         request,
         options,
         reference,
         subject
       ) do
    AuthCache.put(options.client_state, context.preauth_key, %{
      scheme: :bearer,
      token_key: context.cache_key
    })

    result =
      request
      |> Auth.authorize("Bearer " <> token.token)
      |> TransportPolicy.request(options, reference, subject)

    case {cached?, result} do
      {true, {:ok, %Response{status: 401} = response}} ->
        close_response(response)
        TokenCache.delete(options.client_state, context.cache_key)
        AuthCache.delete(options.client_state, context.preauth_key)

        with {:ok, fresh} <-
               request_token(context, token.refresh_token, options, reference, subject) do
          AuthCache.put(options.client_state, context.preauth_key, %{
            scheme: :bearer,
            token_key: context.cache_key
          })

          request
          |> Auth.authorize("Bearer " <> fresh.token)
          |> TransportPolicy.request(options, reference, subject)
        end

      {_cached, {:ok, %Response{status: 401}} = unauthorized} ->
        TokenCache.delete(options.client_state, context.cache_key)
        AuthCache.delete(options.client_state, context.preauth_key)
        unauthorized

      _other ->
        result
    end
  end

  defp request_has_bearer?(request, token) do
    Enum.any?(request.headers, fn {name, value} ->
      String.downcase(to_string(name)) == "authorization" and
        value == "Bearer " <> token
    end)
  end

  defp request_token(context, stale_refresh_token, options, reference, subject) do
    refresh_token = stale_refresh_token || context.credential.refresh_token

    result =
      if is_binary(refresh_token) do
        context
        |> post_token_request(refresh_token)
        |> exchange_token(context, options, reference, subject)
      else
        context
        |> get_token_request()
        |> exchange_token(context, options, reference, subject)
      end

    case result do
      {:error, %Regc.Oci.Error{status: 401}}
      when is_binary(context.credential.username) and is_binary(context.credential.password) ->
        context
        |> get_token_request()
        |> exchange_token(context, options, reference, subject)

      other ->
        other
    end
  end

  defp exchange_token(request, context, options, reference, subject) do
    with {:ok, response} <-
           TransportPolicy.request(
             request,
             options,
             reference,
             subject,
             body_too_large: fn details ->
               token_too_large(reference, subject, details)
             end
           ),
         {:ok, token} <- decode_token(response, reference, subject) do
      TokenCache.put(options.client_state, context.cache_key, token)
      {:ok, token}
    end
  end

  defp context(challenge, credential, response, request, options, reference, subject) do
    with {:ok, uri, resolved_addresses} <-
           RealmPolicy.validate(challenge.realm, response, request, options) do
      scopes = scopes(request, reference, subject, options.auth_actions)

      {:ok,
       %{
         cache_key:
           TokenCache.key(
             URI.to_string(uri),
             challenge.service,
             credential,
             scopes
           ),
         preauth_key:
           AuthCache.key(
             request,
             reference,
             credential,
             options.auth_actions
           ),
         challenge: challenge,
         credential: credential,
         host_config: Host.endpoint_config(options.host_configs, uri),
         resolved_addresses: resolved_addresses,
         scopes: scopes,
         uri: uri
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

  defp get_token_request(context) do
    parameters =
      [
        {"client_id", @client_id},
        {"service", context.challenge.service},
        {"account", context.credential.username}
      ] ++ Enum.map(context.scopes, &{"scope", &1})

    query =
      parameters
      |> Enum.reject(fn {_name, value} -> is_nil(value) or value == "" end)
      |> URI.encode_query()

    uri = %{context.uri | query: append_query(context.uri.query, query)}

    headers =
      token_headers()
      |> maybe_basic_header(context.credential)

    %Request{
      method: :get,
      url: URI.to_string(uri),
      max_body_bytes: @max_token_bytes,
      response_mode: {:buffer, @max_token_bytes},
      resolved_addresses: context.resolved_addresses,
      metadata: token_request_metadata(context),
      headers: headers
    }
  end

  defp post_token_request(context, refresh_token) do
    parameters =
      [
        {"client_id", @client_id},
        {"service", context.challenge.service},
        {"scope", Enum.join(context.scopes, " ")},
        {"grant_type", "refresh_token"},
        {"refresh_token", refresh_token}
      ]
      |> Enum.reject(fn {_name, value} -> is_nil(value) or value == "" end)

    body = URI.encode_query(parameters)

    %Request{
      method: :post,
      url: URI.to_string(context.uri),
      body: {:iodata, body},
      content_length: byte_size(body),
      retry_policy: :never,
      max_body_bytes: @max_token_bytes,
      response_mode: {:buffer, @max_token_bytes},
      resolved_addresses: context.resolved_addresses,
      metadata: token_request_metadata(context),
      headers: [
        {"content-type", "application/x-www-form-urlencoded; charset=utf-8"}
        | token_headers()
      ]
    }
  end

  defp token_headers do
    [
      {"accept", "application/json"},
      {"accept-encoding", "identity"},
      {"user-agent", Regc.Oci.Transport.user_agent()}
    ]
  end

  defp maybe_basic_header(headers, %Credential{username: username, password: password})
       when is_binary(username) and is_binary(password) do
    [{"authorization", "Basic " <> Base.encode64(username <> ":" <> password)} | headers]
  end

  defp maybe_basic_header(headers, _credential), do: headers

  defp token_request_metadata(%{host_config: %Host{} = host}),
    do: %{regc_host: host, logical_registry: host.name}

  defp token_request_metadata(_context), do: %{}

  defp credential(options, reference, subject) do
    case Credential.fetch(options.credentials, Host.credential_name(reference)) do
      {:ok, %Credential{} = credential} ->
        {:ok, credential}

      :none ->
        {:ok, %Credential{}}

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

  defp challenge(headers) when is_map(headers) do
    headers
    |> Map.get("www-authenticate")
    |> BearerChallenge.parse()
  end

  defp challenge(_headers), do: :error

  defp scopes(_request, _reference, %Subject{kind: :catalog}, _actions),
    do: ["registry:catalog:*"]

  defp scopes(%Request{metadata: %{auth_scopes: scopes}}, _reference, _subject, _actions)
       when is_list(scopes) and scopes != [] do
    scopes
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp scopes(_request, reference, _subject, actions) do
    normalized_actions =
      @action_order
      |> Enum.filter(&(&1 in actions))
      |> Enum.map_join(",", &Atom.to_string/1)

    ["repository:#{reference.repository}:#{normalized_actions}"]
  end

  defp decode_token(%Response{status: 200, body: body} = response, reference, subject)
       when is_binary(body) and byte_size(body) > @max_token_bytes do
    close_response(response)

    authentication_error(
      reference,
      subject,
      "registry token response exceeds the configured byte limit",
      details: %{actual: byte_size(body), limit: @max_token_bytes}
    )
  end

  defp decode_token(%Response{status: 200, body: body} = response, reference, subject)
       when is_binary(body) do
    result =
      case JSON.decode(body) do
        {:ok, document} when is_map(document) ->
          decode_token_document(document, reference, subject)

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

    close_response(response)
    result
  end

  defp decode_token(%Response{status: status} = response, reference, subject)
       when is_integer(status) and status in 100..599 do
    close_response(response)
    authentication_error(reference, subject, "registry authentication failed", status: status)
  end

  defp decode_token(response, reference, subject) do
    close_response(response)
    authentication_error(reference, subject, "registry returned an invalid token response")
  end

  defp decode_token_document(document, reference, subject) do
    token = Enum.find([document["access_token"], document["token"]], &valid_token?/1)

    if is_binary(token) do
      expires_in =
        case document["expires_in"] do
          seconds when is_integer(seconds) and seconds >= 0 ->
            max(seconds, @min_token_life_seconds)

          _missing_or_invalid ->
            @min_token_life_seconds
        end

      refresh_token =
        case document["refresh_token"] do
          value when is_binary(value) ->
            if valid_token?(value), do: value

          _missing ->
            nil
        end

      {:ok,
       %{
         token: token,
         refresh_token: refresh_token,
         scope: document["scope"],
         expires_at:
           System.monotonic_time(:millisecond) + expires_in * 1_000 -
             @token_expiry_buffer_ms
       }}
    else
      authentication_error(reference, subject, "registry returned an invalid token")
    end
  end

  defp valid_token?(token) when is_binary(token) do
    Regex.match?(~r/\A[A-Za-z0-9\-._~+\/]+=*\z/, token)
  end

  defp valid_token?(_token), do: false

  defp append_query(nil, query), do: query
  defp append_query("", query), do: query
  defp append_query(existing, query), do: "#{existing}&#{query}"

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
end
