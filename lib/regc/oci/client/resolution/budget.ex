defmodule Regc.Oci.Client.Resolution.Budget do
  @moduledoc false

  @enforce_keys [:limit, :remaining]
  defstruct [:limit, :remaining]

  @type t :: %__MODULE__{
          limit: non_neg_integer(),
          remaining: non_neg_integer()
        }

  @spec new(non_neg_integer()) :: t()
  def new(limit), do: %__MODULE__{limit: limit, remaining: limit}

  @spec consume(t()) :: {:ok, t()} | :exhausted
  def consume(%__MODULE__{remaining: 0}), do: :exhausted

  def consume(%__MODULE__{} = budget) do
    {:ok, %{budget | remaining: budget.remaining - 1}}
  end
end
