defmodule Regc.Oci.Transport.Http.Syntax do
  @moduledoc false

  @chunk_size_line ~r/\A([0-9A-Fa-f]+)(?:[ \t]*;[ \t]*[!#$%&'*+\-.^_`|~0-9A-Za-z]+(?:[ \t]*=[ \t]*(?:[!#$%&'*+\-.^_`|~0-9A-Za-z]+|"(?:[\t !\x23-\x5B\x5D-\x7E\x80-\xFF]|\\[\t \x21-\x7E\x80-\xFF])*"))?)*\z/

  @spec parse_status(binary()) :: {:ok, 100..599} | {:error, :invalid_status_line}
  def parse_status(line) do
    case parse_status_line(line) do
      {:ok, _version, status} -> {:ok, status}
      {:error, :invalid_status_line} = error -> error
    end
  end

  @spec parse_status_line(binary()) ::
          {:ok, :http_1_0 | :http_1_1, 100..599}
          | {:error, :invalid_status_line}
  def parse_status_line(line) do
    line = trim_line(line)

    case Regex.run(~r/\AHTTP\/(1\.[01]) ([0-9]{3})(?:[ \t](.*))?\z/, line) do
      [_, version, status] ->
        parse_status_code(version, status)

      [_, version, status, reason] ->
        if valid_header_value?(reason),
          do: parse_status_code(version, status),
          else: {:error, :invalid_status_line}

      nil ->
        {:error, :invalid_status_line}
    end
  end

  @spec parse_header(binary()) ::
          {:ok, binary(), binary()} | {:error, :invalid_response_header}
  def parse_header(line) do
    line = trim_line(line)

    case :binary.split(line, ":") do
      [name, value] when name != "" ->
        if valid_header_name?(name) and valid_header_value?(value) do
          {:ok, String.downcase(name), trim_optional_whitespace(value)}
        else
          {:error, :invalid_response_header}
        end

      _other ->
        {:error, :invalid_response_header}
    end
  end

  @spec parse_content_length(map()) :: :none | :invalid | {:ok, non_neg_integer()}
  def parse_content_length(headers) do
    case Map.fetch(headers, "content-length") do
      :error ->
        :none

      {:ok, value} ->
        if Regex.match?(~r/\A[0-9]+\z/, value) do
          case Integer.parse(value) do
            {size, ""} -> {:ok, size}
            _other -> :invalid
          end
        else
          :invalid
        end
    end
  end

  @spec chunked?(binary() | nil) :: boolean()
  def chunked?(nil), do: false

  def chunked?(value) do
    value
    |> String.split(",")
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Kernel.==(["chunked"])
  end

  @spec parse_chunk_size(binary()) :: {:ok, non_neg_integer()} | {:error, :invalid_chunk_size}
  def parse_chunk_size(line) do
    case Regex.run(@chunk_size_line, trim_line(line)) do
      [_, size] ->
        case Integer.parse(size, 16) do
          {number, ""} -> {:ok, number}
          _other -> {:error, :invalid_chunk_size}
        end

      nil ->
        {:error, :invalid_chunk_size}
    end
  end

  defp parse_status_code(version, status) do
    case Integer.parse(status) do
      {number, ""} when number in 100..599 ->
        {:ok, normalize_version(version), number}

      _other ->
        {:error, :invalid_status_line}
    end
  end

  defp normalize_version("1.0"), do: :http_1_0
  defp normalize_version("1.1"), do: :http_1_1

  defp valid_header_name?(name),
    do: Regex.match?(~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/, name)

  defp valid_header_value?(value) do
    value
    |> :binary.bin_to_list()
    |> Enum.all?(fn byte ->
      byte == 0x09 or (byte >= 0x20 and byte != 0x7F)
    end)
  end

  defp trim_optional_whitespace(value) do
    value
    |> trim_leading_optional_whitespace()
    |> trim_trailing_optional_whitespace()
  end

  defp trim_leading_optional_whitespace(<<byte, rest::binary>>)
       when byte in [0x09, 0x20],
       do: trim_leading_optional_whitespace(rest)

  defp trim_leading_optional_whitespace(value), do: value
  defp trim_trailing_optional_whitespace(""), do: ""

  defp trim_trailing_optional_whitespace(value) do
    if :binary.last(value) in [0x09, 0x20] do
      value
      |> binary_part(0, byte_size(value) - 1)
      |> trim_trailing_optional_whitespace()
    else
      value
    end
  end

  defp trim_line(line) do
    line
    |> String.trim_trailing("\n")
    |> String.trim_trailing("\r")
  end
end
