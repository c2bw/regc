defmodule Regc.Oci.Registry.Authority do
  @moduledoc false

  @hostname_label ~r/\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\z/
  @ipv6_registry ~r/\A\[([0-9A-Fa-f:.]+)\](?::([0-9]+))?\z/

  @type t :: %{
          required(:host) => String.t(),
          required(:port) => String.t() | nil,
          required(:kind) => :hostname | :ipv6
        }

  @spec parse(String.t()) :: {:ok, t()} | {:error, :invalid_authority}
  def parse(registry) when is_binary(registry) do
    case split(registry) do
      {:ok, host, port, :hostname} ->
        with :ok <- validate_hostname(host),
             :ok <- validate_port(port) do
          {:ok, %{host: host, port: port, kind: :hostname}}
        end

      {:ok, host, port, :ipv6} ->
        with {:ok, _address} <- :inet.parse_ipv6_address(String.to_charlist(host)),
             :ok <- validate_port(port) do
          {:ok, %{host: host, port: port, kind: :ipv6}}
        else
          _error -> {:error, :invalid_authority}
        end

      :error ->
        {:error, :invalid_authority}
    end
  end

  def parse(_registry), do: {:error, :invalid_authority}

  @spec validate(term()) :: :ok | {:error, :invalid_authority}
  def validate(registry) do
    case parse(registry) do
      {:ok, _authority} -> :ok
      {:error, :invalid_authority} = error -> error
    end
  end

  @spec local?(term()) :: boolean()
  def local?(host) when is_binary(host) do
    host = String.downcase(host)

    host in ["localhost", "127.0.0.1", "::1", "[::1]"] or
      String.starts_with?(host, ["localhost:", "127.0.0.1:", "[::1]:"])
  end

  def local?(_host), do: false

  defp split(""), do: :error

  defp split(registry) do
    case Regex.run(@ipv6_registry, registry) do
      [_, host] ->
        {:ok, host, nil, :ipv6}

      [_, host, port] ->
        {:ok, host, port, :ipv6}

      nil ->
        case String.split(registry, ":", parts: 2) do
          [host] when host != "" -> {:ok, host, nil, :hostname}
          [host, port] when host != "" and port != "" -> {:ok, host, port, :hostname}
          _other -> :error
        end
    end
  end

  defp validate_hostname(host) when byte_size(host) <= 253 do
    labels = String.split(host, ".")

    cond do
      Enum.any?(labels, &(&1 == "")) ->
        {:error, :invalid_authority}

      numeric_hostname?(host) ->
        case :inet.parse_ipv4_address(String.to_charlist(host)) do
          {:ok, _address} -> :ok
          {:error, _reason} -> {:error, :invalid_authority}
        end

      Enum.all?(labels, &Regex.match?(@hostname_label, &1)) ->
        :ok

      true ->
        {:error, :invalid_authority}
    end
  end

  defp validate_hostname(_host), do: {:error, :invalid_authority}

  defp numeric_hostname?(host), do: Regex.match?(~r/\A[0-9.]+\z/, host)

  defp validate_port(nil), do: :ok

  defp validate_port(port) do
    case Integer.parse(port) do
      {number, ""} when number in 1..65_535 -> :ok
      _other -> {:error, :invalid_authority}
    end
  end
end
