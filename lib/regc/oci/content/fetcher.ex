defmodule Regc.Oci.Content.Fetcher do
  @moduledoc false

  alias Regc.Oci.{Content, Descriptor, Error, Options, Reference}
  alias Regc.Oci.Registry.{Fetch, Subject}
  alias Regc.Oci.Transport.{Request, Response}

  @spec fetch(
          Reference.t(),
          Descriptor.t() | nil,
          term(),
          Options.t(),
          Subject.input(),
          Request.t()
        ) :: {:ok, Response.t()} | {:error, Error.t()}
  def fetch(
        %Reference{} = reference,
        %Descriptor{data: data} = descriptor,
        max_bytes,
        %Options{},
        subject,
        %Request{}
      )
      when is_binary(data) do
    subject = Subject.new(subject)

    case Content.decode_inline_source(data, descriptor, max_bytes) do
      {:ok, body} ->
        {:ok, %Response{status: 200, headers: %{}, body: body}}

      {:error, reason} ->
        inline_error(reason, reference, subject, max_bytes)
    end
  end

  def fetch(
        %Reference{} = reference,
        expected,
        _max_bytes,
        %Options{} = options,
        subject,
        %Request{} = request
      )
      when is_nil(expected) or is_struct(expected, Descriptor) do
    Fetch.request(request, options, reference, subject)
  end

  defp inline_error(:invalid_data, reference, subject, _max_bytes) do
    Subject.verify_error(
      subject,
      subject.invalid_content_code,
      "inline #{subject.name} data is not valid Base64",
      reference
    )
  end

  defp inline_error({:data_too_large, details}, reference, subject, max_bytes) do
    Subject.verify_error(
      subject,
      subject.too_large_code,
      too_large_message(subject, max_bytes),
      reference,
      details: details
    )
  end

  defp inline_error(:invalid_data_limit, reference, subject, _max_bytes) do
    option = subject.limit_option

    Subject.fetch_error(
      subject,
      :invalid_option,
      Options.error_message(option),
      reference,
      cause: {:invalid_option, option}
    )
  end

  defp too_large_message(%Subject{kind: :manifest}, max_bytes),
    do: "manifest exceeds the configured #{max_bytes} byte limit"

  defp too_large_message(%Subject{kind: :config}, _max_bytes),
    do: "config exceeds the configured byte limit"
end
