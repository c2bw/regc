defmodule Regc.Oci.Registry.BearerChallenge do
  @moduledoc false

  @token ~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/
  @parameter ~r/\A([!#$%&'*+\-.^_`|~0-9A-Za-z]+)[ \t]*=[ \t]*(.*)\z/s
  @bearer ~r/\ABearer(?:[ \t]+(.*))?\z/is

  @type t :: %{
          required(:realm) => String.t(),
          required(:service) => String.t() | nil,
          required(:scope) => String.t() | nil
        }

  @spec parse(term()) :: {:ok, t()} | :error
  def parse(value) when is_binary(value) do
    with {:ok, items} <- split_items(value) do
      find_bearer(items)
    end
  end

  def parse(_value), do: :error

  defp find_bearer(items) do
    items
    |> Enum.with_index()
    |> Enum.reduce_while(:error, fn {item, index}, :error ->
      case bearer_parameters(item, Enum.drop(items, index + 1)) do
        {:ok, parameters} ->
          case Map.get(parameters, "realm") do
            realm when is_binary(realm) and realm != "" ->
              {:halt,
               {:ok,
                %{
                  realm: realm,
                  service: Map.get(parameters, "service"),
                  scope: Map.get(parameters, "scope")
                }}}

            _other ->
              {:cont, :error}
          end

        :error ->
          {:cont, :error}
      end
    end)
  end

  defp bearer_parameters(item, following) do
    case Regex.run(@bearer, item) do
      [_, first_parameter] ->
        following_parameters = Enum.take_while(following, &parameter?/1)
        parse_parameters([first_parameter | following_parameters])

      _other ->
        :error
    end
  end

  defp parse_parameters(parameters) do
    Enum.reduce_while(parameters, {:ok, %{}}, fn parameter, {:ok, parsed} ->
      with {:ok, name, value} <- parse_parameter(parameter),
           false <- Map.has_key?(parsed, name) do
        {:cont, {:ok, Map.put(parsed, name, value)}}
      else
        _other -> {:halt, :error}
      end
    end)
  end

  defp parameter?(value), do: match?({:ok, _name, _value}, parse_parameter(value))

  defp parse_parameter(parameter) do
    case Regex.run(@parameter, trim_ows(parameter)) do
      [_, name, encoded_value] ->
        with {:ok, value} <- decode_value(encoded_value) do
          {:ok, String.downcase(name), value}
        end

      _other ->
        :error
    end
  end

  defp decode_value("\"" <> rest), do: decode_quoted(rest, [])

  defp decode_value(value) do
    if Regex.match?(@token, value), do: {:ok, value}, else: :error
  end

  defp decode_quoted(<<"\"", trailing::binary>>, decoded) do
    if trim_ows(trailing) == "",
      do: {:ok, decoded |> Enum.reverse() |> IO.iodata_to_binary()},
      else: :error
  end

  defp decode_quoted(<<"\\", byte, rest::binary>>, decoded)
       when byte == 0x09 or byte == 0x20 or byte in 0x21..0x7E or byte >= 0x80,
       do: decode_quoted(rest, [byte | decoded])

  defp decode_quoted(<<byte, rest::binary>>, decoded)
       when byte == 0x09 or byte == 0x20 or byte == 0x21 or byte in 0x23..0x5B or
              byte in 0x5D..0x7E or byte >= 0x80,
       do: decode_quoted(rest, [byte | decoded])

  defp decode_quoted(_rest, _decoded), do: :error

  defp split_items(value), do: split_items(value, false, false, [], [])

  defp split_items(<<>>, false, false, current, items) do
    with {:ok, item} <- item(current) do
      {:ok, Enum.reverse([item | items])}
    end
  end

  defp split_items(<<>>, _quoted, _escaped, _current, _items), do: :error

  defp split_items(<<byte, rest::binary>>, quoted, true, current, items) do
    split_items(rest, quoted, false, [byte | current], items)
  end

  defp split_items(<<"\\", rest::binary>>, true, false, current, items) do
    split_items(rest, true, true, [?\\ | current], items)
  end

  defp split_items(<<"\"", rest::binary>>, quoted, false, current, items) do
    split_items(rest, not quoted, false, [?" | current], items)
  end

  defp split_items(<<",", rest::binary>>, false, false, current, items) do
    with {:ok, item} <- item(current) do
      split_items(rest, false, false, [], [item | items])
    end
  end

  defp split_items(<<byte, rest::binary>>, quoted, false, current, items) do
    split_items(rest, quoted, false, [byte | current], items)
  end

  defp item(current) do
    item = current |> Enum.reverse() |> IO.iodata_to_binary() |> trim_ows()

    if item == "", do: :error, else: {:ok, item}
  end

  defp trim_ows(value) do
    value
    |> trim_leading_ows()
    |> trim_trailing_ows()
  end

  defp trim_leading_ows(<<byte, rest::binary>>) when byte in [0x09, 0x20],
    do: trim_leading_ows(rest)

  defp trim_leading_ows(value), do: value
  defp trim_trailing_ows(""), do: ""

  defp trim_trailing_ows(value) do
    if :binary.last(value) in [0x09, 0x20] do
      value
      |> binary_part(0, byte_size(value) - 1)
      |> trim_trailing_ows()
    else
      value
    end
  end
end
