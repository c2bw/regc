defmodule Regc.Registry.Ping do
  @moduledoc """
  Result of probing a registry's Distribution API endpoint.
  """

  @enforce_keys [:host, :status]
  defstruct [:host, :status, :api_version, auth: [], metadata: %Regc.Registry.Metadata{}]

  @type t :: %__MODULE__{
          host: String.t(),
          status: non_neg_integer(),
          api_version: String.t() | nil,
          auth: [:basic | :bearer],
          metadata: Regc.Registry.Metadata.t()
        }
end
