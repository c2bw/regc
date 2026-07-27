defmodule Regc.Oci.Registry.Host do
  @moduledoc false

  @spec local?(term()) :: boolean()
  defdelegate local?(host), to: Regc.Oci.Registry.Authority
end
