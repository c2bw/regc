defmodule Regc.Oci.Transport.Response do
  @moduledoc """
  Response returned by a custom `Regc.Oci.Transport`.

  Header names are normalized case-insensitively by Regc. `request_url` and
  `source_address` are optional metadata used by the built-in transport's
  redirect and authentication policies.
  """

  @enforce_keys [:status, :body]
  defstruct [:status, :body, :request_url, :source_address, headers: %{}]

  @type t :: %__MODULE__{
          status: non_neg_integer(),
          body: binary(),
          headers: %{optional(String.t()) => String.t()},
          request_url: String.t() | nil,
          source_address: Regc.Oci.Transport.Address.address() | nil
        }
end
