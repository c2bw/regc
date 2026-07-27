defmodule Regc.Oci.Transport.Address do
  @moduledoc """
  IP address types and utilities used by custom resolvers and transports.
  """

  alias Regc.Oci.Transport.Address.{Resolver, Scope}

  @type address :: :inet.ip4_address() | :inet.ip6_address()
  @type resolver :: (String.t(), :inet | :inet6 ->
                       {:ok, [address()]} | {:error, term()})

  @doc false
  @spec resolve(String.t(), resolver()) :: {:ok, [address()]} | {:error, term()}
  def resolve(host, resolver \\ &Resolver.default/2)
  def resolve(host, resolver), do: Resolver.resolve(host, resolver)

  @doc false
  @spec scope([address()]) :: :private | :public
  def scope(addresses), do: Scope.classify(addresses)

  @doc false
  @spec public_to_private?([address()], [address()]) :: boolean()
  defdelegate public_to_private?(source_addresses, target_addresses), to: Scope
end
