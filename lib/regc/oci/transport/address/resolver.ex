defmodule Regc.Oci.Transport.Address.Resolver do
  @moduledoc false

  @type address :: :inet.ip4_address() | :inet.ip6_address()
  @type resolver :: (String.t(), :inet | :inet6 ->
                       {:ok, [address()]} | {:error, term()})

  @spec resolve(String.t(), resolver()) :: {:ok, [address()]} | {:error, term()}
  def resolve(host, resolver) when is_binary(host) and is_function(resolver, 2) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, address} ->
        {:ok, [address]}

      {:error, _reason} ->
        resolve_hostname(host, resolver)
    end
  end

  @spec default(String.t(), :inet | :inet6) ::
          {:ok, [address()]} | {:error, term()}
  def default(host, family), do: :inet.getaddrs(String.to_charlist(host), family)

  defp resolve_hostname(host, resolver) do
    results = Enum.map([:inet6, :inet], &resolve_family(resolver, host, &1))

    addresses =
      results
      |> Enum.flat_map(fn
        {:ok, found} -> found
        {:error, _reason} -> []
      end)
      |> Enum.uniq()

    if addresses == [] do
      {:error,
       {:dns_error,
        %{
          host: host,
          reasons:
            results
            |> Enum.flat_map(fn
              {:ok, _addresses} -> []
              {:error, reason} -> [reason]
            end)
        }}}
    else
      {:ok, addresses}
    end
  end

  defp resolve_family(resolver, host, family) do
    case resolver.(host, family) do
      {:ok, addresses} when is_list(addresses) ->
        if Enum.all?(addresses, &valid_address?(&1, family)),
          do: {:ok, addresses},
          else: {:error, {:invalid_resolver_result, addresses}}

      {:error, _reason} = error ->
        error

      other ->
        {:error, {:invalid_resolver_result, other}}
    end
  rescue
    cause -> {:error, cause}
  end

  defp valid_address?({first, second, third, fourth}, :inet) do
    Enum.all?([first, second, third, fourth], &(&1 in 0..255))
  end

  defp valid_address?(address, :inet6) when tuple_size(address) == 8 do
    address
    |> Tuple.to_list()
    |> Enum.all?(&(&1 in 0..0xFFFF))
  end

  defp valid_address?(_address, _family), do: false
end
