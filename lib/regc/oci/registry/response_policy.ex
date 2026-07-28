defmodule Regc.Oci.Registry.ResponsePolicy do
  @moduledoc false

  alias Regc.Oci.{Error, Reference}
  alias Regc.Oci.Registry.Subject
  alias Regc.Oci.Transport.Response

  @spec validate(Response.t() | term(), non_neg_integer() | :infinity, Reference.t(), Subject.t()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def validate(%Response{} = response, max_bytes, %Reference{} = reference, %Subject{} = subject) do
    with :ok <- expect_status(response, reference, subject),
         :ok <- bounded(response, max_bytes, reference, subject) do
      {:ok, response}
    end
  end

  def validate(_response, _max_bytes, %Reference{} = reference, %Subject{} = subject) do
    invalid_response(reference, subject)
  end

  defp expect_status(%Response{status: 200}, _reference, _subject), do: :ok

  defp expect_status(%Response{status: status}, reference, subject)
       when is_integer(status) and status in 100..599 do
    {code, message, retryable?} = status_error(status, subject)

    Subject.fetch_error(subject, code, message, reference,
      status: status,
      retryable?: retryable?
    )
  end

  defp expect_status(_response, reference, subject), do: invalid_response(reference, subject)

  defp status_error(401, _subject),
    do: {:unauthorized, "registry authentication is required", false}

  defp status_error(403, %Subject{kind: :manifest}),
    do: {:denied, "registry denied access to the manifest", false}

  defp status_error(403, %Subject{kind: :config}),
    do: {:denied, "registry denied access to the config blob", false}

  defp status_error(403, %Subject{kind: :blob}),
    do: {:denied, "registry denied access to the blob", false}

  defp status_error(404, %Subject{kind: :manifest}),
    do: {:manifest_not_found, "image manifest was not found", false}

  defp status_error(404, %Subject{kind: :config}),
    do: {:blob_not_found, "image config blob was not found", false}

  defp status_error(404, %Subject{kind: :blob}),
    do: {:blob_not_found, "blob was not found", false}

  defp status_error(status, _subject) when status in [408, 429] or status >= 500,
    do: {:registry_error, "registry returned HTTP #{status}", true}

  defp status_error(status, _subject),
    do: {:registry_error, "registry returned HTTP #{status}", false}

  defp bounded(
         %Response{body: body, headers: headers},
         max_bytes,
         reference,
         subject
       )
       when is_binary(body) and
              (max_bytes == :infinity or (is_integer(max_bytes) and max_bytes >= 0)) do
    declared_size =
      case Integer.parse(Map.get(headers, "content-length", "")) do
        {size, ""} -> size
        _other -> nil
      end

    if within_limit?(byte_size(body), max_bytes) and
         (is_nil(declared_size) or within_limit?(declared_size, max_bytes)) do
      :ok
    else
      too_large(reference, subject, "exceeds the configured #{max_bytes} byte limit")
    end
  end

  defp bounded(_response, _max_bytes, reference, subject) do
    invalid_response(reference, subject)
  end

  defp within_limit?(_size, :infinity), do: true
  defp within_limit?(size, max_bytes), do: size <= max_bytes

  defp too_large(reference, subject, suffix, details \\ nil) do
    opts = if is_nil(details), do: [], else: [details: details]

    Subject.verify_error(
      subject,
      subject.too_large_code,
      "#{subject.name} #{suffix}",
      reference,
      opts
    )
  end

  defp invalid_response(reference, subject) do
    Subject.fetch_error(
      subject,
      :transport_error,
      "transport returned an invalid response",
      reference
    )
  end
end
