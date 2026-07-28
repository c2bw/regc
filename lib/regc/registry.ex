defmodule Regc.Registry do
  @moduledoc """
  Registry-level Distribution API operations.
  """

  alias Regc.Client

  @spec ping(Client.t(), String.t(), keyword()) ::
          {:ok, Regc.Registry.Ping.t()} | {:error, Regc.Error.t()}
  def ping(%Client{} = client, host, opts \\ []) do
    with {:ok, backend} <- Client.backend(client, "reg") do
      backend.ping(client, host, opts)
    end
  end
end
