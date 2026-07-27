defmodule Regc.Oci.Manifest.Verifier do
  @moduledoc false

  alias Regc.Oci.{Descriptor, Digest, Error, Reference}
  alias Regc.Oci.Transport.Response

  @spec verify(Response.t(), Reference.t(), Descriptor.t() | nil) ::
          :ok | {:error, Error.t()}
  def verify(
        %Response{body: body, headers: headers},
        %Reference{} = reference,
        expected
      ) do
    actual_digest = Digest.compute(body)

    checks = [
      {:requested, reference.digest},
      {:header, Map.get(headers, "docker-content-digest")},
      {:parent, expected && expected.digest}
    ]

    with :ok <- verify_digests(checks, actual_digest, reference),
         :ok <- verify_size(expected, byte_size(body), reference) do
      :ok
    end
  end

  defp verify_digests(checks, actual, reference) do
    case Enum.find(checks, fn {_source, expected} ->
           is_binary(expected) and not Digest.equal?(expected, actual)
         end) do
      nil ->
        :ok

      {source, expected} ->
        error(
          :digest_mismatch,
          "manifest digest does not match #{source}",
          reference,
          digest: expected,
          details: %{actual: actual, source: source}
        )
    end
  end

  defp verify_size(nil, _actual, _reference), do: :ok
  defp verify_size(%Descriptor{size: size}, size, _reference), do: :ok

  defp verify_size(%Descriptor{size: expected}, actual, reference) do
    error(
      :size_mismatch,
      "manifest size does not match its parent descriptor",
      reference,
      details: %{expected: expected, actual: actual}
    )
  end

  defp error(code, message, reference, opts) do
    Error.result(
      :manifest_verify,
      code,
      message,
      Keyword.put(opts, :reference, reference)
    )
  end
end
