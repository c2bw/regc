defmodule Regc.OCILayout.Reference do
  @moduledoc """
  Parser and formatter for local OCI image-layout references.

  References use `ocidir://<path>:<tag>` or
  `ocidir://<path>@<digest>`. A missing selector defaults to `latest`.
  Windows drive letters are preserved when separating a trailing tag.
  """

  alias Regc.Oci.{Digest, Reference}

  @prefix "ocidir://"
  @tag ~r/\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\z/

  @spec parse(String.t() | Reference.t()) ::
          {:ok, Reference.t()} | {:error, Regc.Error.t()}
  def parse(%Reference{scheme: "ocidir"} = reference), do: validate_reference(reference)

  def parse(input) when is_binary(input) do
    if String.starts_with?(input, @prefix) do
      input
      |> String.replace_prefix(@prefix, "")
      |> decode_path(input)
    else
      invalid_reference(input, :invalid_scheme)
    end
  end

  def parse(input), do: invalid_reference(input, :invalid_reference)

  @spec format(Path.t(), String.t() | {:digest, String.t()}) :: String.t()
  def format(path, {:digest, digest}) when is_binary(path) and is_binary(digest),
    do: @prefix <> encode_path(path) <> "@" <> digest

  def format(path, tag) when is_binary(path) and is_binary(tag),
    do: @prefix <> encode_path(path) <> ":" <> tag

  @spec path(Reference.t()) :: Path.t()
  def path(%Reference{scheme: "ocidir", registry: path}), do: path

  @spec tag(Reference.t(), String.t()) :: Reference.t()
  def tag(%Reference{scheme: "ocidir"} = reference, tag) when is_binary(tag) do
    %{reference | tag: tag, digest: nil}
  end

  defp decode_path(raw, original) do
    case last_separator(raw, "@") do
      index when is_integer(index) ->
        encoded_path = binary_part(raw, 0, index)
        digest = binary_part(raw, index + 1, byte_size(raw) - index - 1)

        with {:ok, path} <- decode_path_value(encoded_path, original),
             {:ok, _algorithm, _encoded} <- Digest.parse(digest) do
          build(path, nil, digest, original)
        else
          {:error, %Regc.Error{}} = error -> error
          {:error, reason} -> invalid_reference(original, reason)
        end

      nil ->
        split_tag(raw, original)
    end
  rescue
    _cause -> invalid_reference(original, :invalid_encoding)
  end

  defp split_tag(value, original) do
    slash = max_index(last_separator(value, "/"), last_separator(value, "\\"))
    colon = last_separator(value, ":")

    {encoded_path, tag} =
      if is_integer(colon) and colon > slash and not drive_colon?(value, colon) do
        {
          binary_part(value, 0, colon),
          binary_part(value, colon + 1, byte_size(value) - colon - 1)
        }
      else
        {value, "latest"}
      end

    with {:ok, path} <- decode_path_value(encoded_path, original),
         :ok <- valid_tag(tag, original) do
      build(path, tag, nil, original)
    end
  end

  defp decode_path_value(encoded, original) do
    path = encoded |> URI.decode() |> normalize_windows_uri_path()

    if String.contains?(path, <<0>>) do
      invalid_reference(original, :invalid_path)
    else
      case valid_path(path, original) do
        :ok -> {:ok, path}
        {:error, %Regc.Error{}} = failure -> failure
      end
    end
  end

  defp build(path, tag, digest, original) do
    path = Path.expand(path)

    {:ok,
     %Reference{
       scheme: "ocidir",
       registry: path,
       repository: "",
       tag: tag,
       digest: digest,
       original: original
     }}
  end

  defp validate_reference(%Reference{registry: path, tag: tag, digest: digest} = reference) do
    cond do
      not is_binary(path) or path == "" ->
        invalid_reference(reference, :invalid_path)

      is_binary(digest) ->
        case Digest.parse(digest) do
          {:ok, _algorithm, _encoded} ->
            {:ok, %{reference | registry: Path.expand(path), tag: nil}}

          {:error, reason} ->
            invalid_reference(reference, reason)
        end

      is_binary(tag) and Regex.match?(@tag, tag) ->
        {:ok, %{reference | registry: Path.expand(path), digest: nil}}

      true ->
        invalid_reference(reference, :selector_required)
    end
  end

  defp valid_path(path, original) do
    if is_binary(path) and String.trim(path) != "",
      do: :ok,
      else: invalid_reference(original, :invalid_path)
  end

  defp valid_tag(tag, original) do
    if is_binary(tag) and Regex.match?(@tag, tag),
      do: :ok,
      else: invalid_reference(original, :invalid_tag)
  end

  defp drive_colon?(value, 1) do
    case value do
      <<letter, ?:, separator, _rest::binary>>
      when letter in ?A..?Z or letter in ?a..?z ->
        separator in [?/, ?\\]

      _other ->
        false
    end
  end

  defp drive_colon?(_value, _index), do: false

  defp last_separator(value, separator) do
    case :binary.matches(value, separator) do
      [] -> nil
      matches -> matches |> List.last() |> elem(0)
    end
  end

  defp max_index(nil, nil), do: -1
  defp max_index(left, nil), do: left
  defp max_index(nil, right), do: right
  defp max_index(left, right), do: max(left, right)

  defp normalize_windows_uri_path(<<?/, letter, ?:, separator, rest::binary>>)
       when letter in ?A..?Z or letter in ?a..?z do
    if separator in [?/, ?\\],
      do: <<letter, ?:, separator, rest::binary>>,
      else: <<?/, letter, ?:, separator, rest::binary>>
  end

  defp normalize_windows_uri_path(path), do: path

  defp encode_path(path),
    do: path |> normalize_slashes() |> URI.encode(&URI.char_unreserved?/1)

  defp normalize_slashes(path), do: String.replace(path, "\\", "/")

  defp invalid_reference(reference, cause) do
    Regc.Error.result(
      :ocidir_reference,
      :invalid_reference,
      "OCI layout reference is invalid",
      reference: reference,
      cause: cause
    )
  end
end
