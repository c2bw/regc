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
    checks = [
      {:requested, reference.digest},
      {:header, Map.get(headers, "docker-content-digest")},
      {:parent, expected && expected.digest}
    ]

    with :ok <- verify_digests(checks, body, reference),
         :ok <- verify_size(expected, byte_size(body), reference) do
      :ok
    end
  end

  defp verify_digests(checks, body, reference) do
    Enum.reduce_while(checks, :ok, fn
      {_source, nil}, :ok ->
        {:cont, :ok}

      {source, expected}, :ok when is_binary(expected) ->
        case Digest.compute_for(body, expected) do
          {:ok, actual} ->
            if Digest.equal?(expected, actual) do
              {:cont, :ok}
            else
              {:halt,
               error(
                 :digest_mismatch,
                 "manifest digest does not match #{source}",
                 reference,
                 digest: expected,
                 details: %{actual: actual, source: source}
               )}
            end

          {:error, reason} ->
            {:halt,
             error(
               :invalid_digest,
               "manifest #{source} digest is invalid",
               reference,
               digest: expected,
               cause: reason,
               details: %{source: source}
             )}
        end
    end)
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
