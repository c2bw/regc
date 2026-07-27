defmodule Regc.Oci.Transport.Http.Origin do
  @moduledoc false

  @sensitive_headers ["authorization", "proxy-authorization", "cookie"]

  @spec redirect_headers([{term(), term()}], String.t(), String.t()) ::
          [{term(), term()}]
  def redirect_headers(headers, source_url, target_url) do
    if same?(source_url, target_url) do
      headers
    else
      Enum.reject(headers, fn {name, _value} ->
        String.downcase(to_string(name)) in @sensitive_headers
      end)
    end
  end

  @spec same?(String.t(), String.t()) :: boolean()
  def same?(left_url, right_url) do
    left = URI.parse(left_url)
    right = URI.parse(right_url)

    {left.scheme, String.downcase(left.host || ""), effective_port(left)} ==
      {right.scheme, String.downcase(right.host || ""), effective_port(right)}
  end

  defp effective_port(%URI{port: port}) when is_integer(port), do: port
  defp effective_port(%URI{scheme: "https"}), do: 443
  defp effective_port(%URI{scheme: "http"}), do: 80
end
