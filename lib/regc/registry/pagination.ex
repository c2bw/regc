defmodule Regc.Registry.Pagination do
  @moduledoc false

  alias Regc.Oci.Transport.Http.{Origin, RequestEncoder}

  @spec next_url(map(), String.t(), MapSet.t(String.t())) ::
          {:ok, String.t() | nil} | {:error, Regc.Error.t()}
  def next_url(headers, request_url, visited) do
    case Map.get(headers, "link") do
      nil -> {:ok, nil}
      link -> parse_link_values(link, request_url, visited)
    end
  end

  @doc false
  @spec canonical_url(String.t()) :: {:ok, String.t()} | {:error, Regc.Error.t()}
  def canonical_url(url) when is_binary(url) do
    uri = URI.parse(url)

    if RequestEncoder.valid_uri?(uri) do
      {:ok,
       uri
       |> Map.put(:scheme, String.downcase(uri.scheme))
       |> Map.put(:host, String.downcase(uri.host))
       |> Map.put(:authority, nil)
       |> Map.put(:fragment, nil)
       |> normalize_path()
       |> URI.to_string()}
    else
      pagination_error(:invalid_pagination_link, "pagination URL is invalid")
    end
  rescue
    _cause -> pagination_error(:invalid_pagination_link, "pagination URL is invalid")
  end

  defp parse_link_values(link, request_url, visited) do
    with {:ok, values} <- normalize_link_values(link),
         {:ok, entries} <- split_entries(values),
         {:ok, targets} <- next_targets(entries) do
      case targets do
        [] ->
          {:ok, nil}

        [target] ->
          validate_target(target, request_url, visited)

        _multiple ->
          pagination_error(:invalid_pagination_link, "response contains multiple next links")
      end
    end
  end

  defp normalize_link_values(link) when is_binary(link), do: {:ok, [link]}

  defp normalize_link_values(links) when is_list(links) do
    if Enum.all?(links, &is_binary/1),
      do: {:ok, links},
      else: pagination_error(:invalid_pagination_link, "response contains an invalid Link header")
  end

  defp normalize_link_values(_link),
    do: pagination_error(:invalid_pagination_link, "response contains an invalid Link header")

  defp split_entries(values) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, entries} ->
      case split_link_value(value) do
        {:ok, parsed} -> {:cont, {:ok, entries ++ parsed}}
        {:error, %Regc.Error{}} = error -> {:halt, error}
      end
    end)
  end

  defp split_link_value(value) do
    value
    |> :binary.bin_to_list()
    |> split_link_bytes([], [], false, false)
  end

  defp split_link_bytes([], current, entries, false, false), do: add_entry(current, entries)

  defp split_link_bytes([], _current, _entries, _in_angle, _in_quote),
    do: pagination_error(:invalid_pagination_link, "response contains a malformed Link header")

  defp split_link_bytes([?\\, escaped | rest], current, entries, in_angle, true) do
    split_link_bytes(rest, [escaped, ?\\ | current], entries, in_angle, true)
  end

  defp split_link_bytes([?" | rest], current, entries, in_angle, in_quote) do
    split_link_bytes(rest, [?" | current], entries, in_angle, not in_quote)
  end

  defp split_link_bytes([?< | rest], current, entries, false, false) do
    split_link_bytes(rest, [?< | current], entries, true, false)
  end

  defp split_link_bytes([?> | rest], current, entries, true, false) do
    split_link_bytes(rest, [?> | current], entries, false, false)
  end

  defp split_link_bytes([?, | rest], current, entries, false, false) do
    with {:ok, entries} <- add_entry(current, entries) do
      split_link_bytes(rest, [], entries, false, false)
    end
  end

  defp split_link_bytes([byte | rest], current, entries, in_angle, in_quote) do
    split_link_bytes(rest, [byte | current], entries, in_angle, in_quote)
  end

  defp add_entry(current, entries) do
    entry = current |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()

    if entry == "",
      do: pagination_error(:invalid_pagination_link, "response contains a malformed Link header"),
      else: {:ok, entries ++ [entry]}
  end

  defp next_targets(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, targets} ->
      case parse_entry(entry) do
        {:ok, target, relations} ->
          if "next" in relations,
            do: {:cont, {:ok, targets ++ [target]}},
            else: {:cont, {:ok, targets}}

        {:error, %Regc.Error{}} = error ->
          {:halt, error}
      end
    end)
  end

  defp parse_entry(entry) do
    case Regex.run(~r/\A<([^>]*)>(.*)\z/s, entry) do
      [_, target, parameters] when target != "" ->
        with {:ok, relations} <- relations(parameters) do
          {:ok, target, relations}
        end

      _other ->
        pagination_error(:invalid_pagination_link, "response contains a malformed Link header")
    end
  end

  defp relations(parameters) do
    parameters
    |> String.split(";", trim: true)
    |> Enum.reduce_while({:ok, []}, fn parameter, {:ok, relations} ->
      parameter = String.trim(parameter)

      case String.split(parameter, "=", parts: 2) do
        [name, value] ->
          if String.downcase(String.trim(name)) == "rel" do
            case relation_values(String.trim(value)) do
              {:ok, values} -> {:cont, {:ok, relations ++ values}}
              {:error, %Regc.Error{}} = error -> {:halt, error}
            end
          else
            {:cont, {:ok, relations}}
          end

        [_name] ->
          {:cont, {:ok, relations}}
      end
    end)
  end

  defp relation_values("\"" <> value) do
    if String.ends_with?(value, "\"") and byte_size(value) >= 1 do
      value
      |> binary_part(0, byte_size(value) - 1)
      |> relation_tokens()
    else
      pagination_error(:invalid_pagination_link, "response contains a malformed Link header")
    end
  end

  defp relation_values(value), do: relation_tokens(value)

  defp relation_tokens(value) do
    tokens =
      value
      |> String.split(~r/\s+/, trim: true)
      |> Enum.map(&String.downcase/1)

    if tokens == [],
      do: pagination_error(:invalid_pagination_link, "response contains a malformed Link header"),
      else: {:ok, tokens}
  end

  defp validate_target(target, request_url, visited) do
    next =
      request_url
      |> URI.parse()
      |> URI.merge(target)
      |> Map.put(:fragment, nil)

    next_url = URI.to_string(next)

    cond do
      not RequestEncoder.valid_uri?(next) ->
        pagination_error(:invalid_pagination_link, "response contains an invalid next link")

      not Origin.same?(request_url, next_url) ->
        pagination_error(:pagination_origin_changed, "pagination link changes registry origin")

      true ->
        with {:ok, canonical} <- canonical_url(next_url) do
          if MapSet.member?(visited, canonical),
            do: pagination_error(:pagination_loop, "pagination link forms a loop"),
            else: {:ok, next_url}
        end
    end
  rescue
    _cause ->
      pagination_error(:invalid_pagination_link, "response contains an invalid next link")
  end

  defp normalize_path(%URI{path: path} = uri) when path in [nil, ""],
    do: %{uri | path: "/"}

  defp normalize_path(uri), do: uri

  defp pagination_error(code, message) do
    Regc.Error.result(:pagination, code, message)
  end
end
