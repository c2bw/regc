defmodule Regc.Oci.Registry.TransportPolicy do
  @moduledoc false

  alias Regc.Oci.{Error, Options, Reference}
  alias Regc.Oci.Registry.{ResponsePolicy, Retry, Subject}
  alias Regc.Oci.Transport.{Failure, Request, Response}
  alias Regc.Registry.Limiter

  @spec request(Request.t(), Options.t(), Reference.t(), Subject.t()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  @spec request(Request.t(), Options.t(), Reference.t(), Subject.t(), keyword()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def request(
        %Request{} = request,
        %Options{} = options,
        %Reference{} = reference,
        %Subject{} = subject,
        policy_options \\ []
      ) do
    case Limiter.run(request, options, &Retry.request(request, &1)) do
      {:ok, %Response{} = response} ->
        {:ok, response}

      {:error, %Failure{kind: :transport, cause: %Error{} = error}} ->
        {:error, error}

      {:error, %Failure{kind: :body_too_large, details: details}} ->
        case Keyword.get(policy_options, :body_too_large) do
          handler when is_function(handler, 1) -> handler.(details)
          _other -> too_large(reference, subject, details)
        end

      {:error, %Failure{kind: :invalid_option, cause: {:invalid_option, option} = cause}} ->
        Subject.fetch_error(
          subject,
          :invalid_option,
          Options.error_message(option),
          reference,
          cause: cause
        )

      {:error, %Failure{kind: :invalid_response}} ->
        ResponsePolicy.validate(:invalid, :infinity, reference, subject)

      {:error, %Failure{kind: :invalid_result, cause: other}} ->
        transport_error(
          "transport returned an invalid result",
          other,
          false,
          reference,
          subject
        )

      {:error, %Failure{} = failure} ->
        transport_error(
          subject.request_failed_message,
          failure.cause,
          failure.retryable?,
          reference,
          subject
        )
    end
  end

  defp too_large(reference, subject, details) do
    Subject.verify_error(
      subject,
      subject.too_large_code,
      "#{subject.name} exceeds the configured byte limit",
      reference,
      details: details
    )
  end

  defp transport_error(message, cause, retryable?, reference, subject) do
    Subject.fetch_error(
      subject,
      :transport_error,
      message,
      reference,
      cause: cause,
      retryable?: retryable?
    )
  end
end
