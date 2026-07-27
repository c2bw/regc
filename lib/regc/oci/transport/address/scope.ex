defmodule Regc.Oci.Transport.Address.Scope do
  @moduledoc false

  @type address :: :inet.ip4_address() | :inet.ip6_address()

  @spec classify([address()]) :: :private | :public
  def classify(addresses) when is_list(addresses) do
    if addresses != [] and Enum.all?(addresses, &globally_routable?/1),
      do: :public,
      else: :private
  end

  @spec public_to_private?([address()], [address()]) :: boolean()
  def public_to_private?(source_addresses, target_addresses) do
    classify(source_addresses) == :public and classify(target_addresses) == :private
  end

  defp globally_routable?({first, second, third, fourth})
       when first in 0..255 and second in 0..255 and third in 0..255 and
              fourth in 0..255 do
    not special_ipv4?(first, second, third)
  end

  defp globally_routable?({0, 0, 0, 0, 0, 0xFFFF, high, low})
       when high in 0..0xFFFF and low in 0..0xFFFF do
    globally_routable_embedded_ipv4?(high, low)
  end

  defp globally_routable?({0x0064, 0xFF9B, 0, 0, 0, 0, high, low})
       when high in 0..0xFFFF and low in 0..0xFFFF do
    globally_routable_embedded_ipv4?(high, low)
  end

  defp globally_routable?(address) when tuple_size(address) == 8 do
    case Tuple.to_list(address) do
      [first, second, third | _rest] = segments ->
        Enum.all?(segments, &(&1 in 0..0xFFFF)) and
          first in 0x2000..0x3FFF and
          not special_ipv6?(first, second, third)
    end
  end

  defp globally_routable?(_address), do: false

  defp globally_routable_embedded_ipv4?(high, low) do
    globally_routable?({
      Bitwise.bsr(high, 8),
      Bitwise.band(high, 0xFF),
      Bitwise.bsr(low, 8),
      Bitwise.band(low, 0xFF)
    })
  end

  defp special_ipv4?(first, second, third) do
    first in [0, 10, 127] or
      (first == 100 and second in 64..127) or
      (first == 169 and second == 254) or
      (first == 172 and second in 16..31) or
      (first == 192 and second == 0 and third in [0, 2]) or
      (first == 192 and second == 88 and third == 99) or
      (first == 192 and second == 168) or
      (first == 198 and second in [18, 19]) or
      (first == 198 and second == 51 and third == 100) or
      (first == 203 and second == 0 and third == 113) or
      first >= 224
  end

  defp special_ipv6?(first, second, third) do
    (first == 0x2001 and second == 0) or
      (first == 0x2001 and second == 2 and third == 0) or
      (first == 0x2001 and second in 0x10..0x2F) or
      (first == 0x2001 and second == 0x0DB8) or
      first == 0x2002 or
      (first == 0x3FFF and Bitwise.band(second, 0xF000) == 0)
  end
end
