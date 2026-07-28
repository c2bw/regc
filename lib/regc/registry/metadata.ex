defmodule Regc.Registry.Metadata do
  @moduledoc """
  Structured metadata shared by registry responses.
  """

  defstruct headers: %{}, warnings: [], rate_limit: %{}

  @type t :: %__MODULE__{
          headers: map(),
          warnings: [String.t()],
          rate_limit: map()
        }

  @spec from_headers(map()) :: t()
  def from_headers(headers) when is_map(headers) do
    %__MODULE__{
      headers: headers,
      warnings: warnings(headers),
      rate_limit: rate_limit(headers)
    }
  end

  defp warnings(headers) do
    case Map.get(headers, "warning") do
      nil -> []
      warning -> [warning]
    end
  end

  defp rate_limit(headers) do
    %{}
    |> put_rate(:limit, Map.get(headers, "ratelimit-limit"))
    |> put_rate(:remaining, Map.get(headers, "ratelimit-remaining"))
    |> maybe_put(:source, Map.get(headers, "docker-ratelimit-source"))
  end

  defp put_rate(metadata, _key, nil), do: metadata

  defp put_rate(metadata, key, value) do
    case Regex.run(~r/\A\s*([0-9]+)(?:\s*;\s*w=([0-9]+))?/, value) do
      [_, amount, window] ->
        metadata
        |> Map.put(key, String.to_integer(amount))
        |> Map.put(:window_seconds, String.to_integer(window))

      [_, amount] ->
        Map.put(metadata, key, String.to_integer(amount))

      _other ->
        Map.put(metadata, key, value)
    end
  end

  defp maybe_put(metadata, _key, nil), do: metadata
  defp maybe_put(metadata, key, value), do: Map.put(metadata, key, value)
end
