defmodule Regc.Oci.Transport.Request do
  @moduledoc """
  A single GET request passed to a custom `Regc.Oci.Transport`.

  `max_body_bytes` is the maximum response body size the transport should read.
  `resolved_addresses`, when present, contains addresses already resolved and
  approved by Regc's built-in redirect or authentication policy.
  """

  @enforce_keys [:method, :url]
  defstruct [:method, :url, :resolved_addresses, headers: [], max_body_bytes: :infinity]

  @type t :: %__MODULE__{
          method: :get,
          url: String.t(),
          headers: [{String.t(), String.t()}],
          max_body_bytes: non_neg_integer() | :infinity,
          resolved_addresses: [Regc.Oci.Transport.Address.address()] | nil
        }
end
