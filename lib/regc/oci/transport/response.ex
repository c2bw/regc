defmodule Regc.Oci.Transport.Response do
  @moduledoc """
  Response returned by a custom `Regc.Oci.Transport`.

  Header names are normalized case-insensitively by Regc. `request_url` and
  `source_address` are optional metadata used by the built-in transport's
  redirect and authentication policies. A streaming body supplies an explicit
  `close` function so callers can release its transport resource without
  consuming the complete stream.
  """

  @enforce_keys [:status, :body]
  defstruct [
    :status,
    :body,
    :request_url,
    :source_address,
    :close,
    headers: %{},
    metadata: %{}
  ]

  @type t :: %__MODULE__{
          status: non_neg_integer(),
          body: binary() | Regc.Oci.Transport.Reader.t(),
          headers: %{optional(String.t()) => String.t()},
          request_url: String.t() | nil,
          source_address: Regc.Oci.Transport.Address.address() | nil,
          close: (-> :ok | {:error, term()}) | nil,
          metadata: map()
        }
end
