defmodule Regc.Oci.Transport.Http.Deadline do
  @moduledoc false

  @type t :: integer() | :infinity

  @spec new(non_neg_integer() | :infinity) :: t()
  def new(:infinity), do: :infinity
  def new(timeout), do: System.monotonic_time(:millisecond) + timeout

  @spec remaining(t()) :: non_neg_integer() | :infinity
  def remaining(:infinity), do: :infinity

  def remaining(deadline) do
    max(deadline - System.monotonic_time(:millisecond), 0)
  end

  @spec cap(non_neg_integer() | :infinity, non_neg_integer() | :infinity) ::
          non_neg_integer() | :infinity
  def cap(:infinity, timeout), do: timeout
  def cap(timeout, :infinity), do: timeout
  def cap(configured, remaining), do: min(configured, remaining)
end
