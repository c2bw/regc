defmodule Regc.Oci.Client.Resolution.Path do
  @moduledoc false

  alias Regc.Oci.Platform

  @enforce_keys [:seen]
  defstruct [:seen, :selected_platform, depth: 0]

  @type t :: %__MODULE__{
          seen: MapSet.t(String.t()),
          depth: non_neg_integer(),
          selected_platform: Platform.t() | nil
        }

  @spec new(String.t()) :: t()
  def new(root_digest) do
    %__MODULE__{seen: MapSet.new([root_digest])}
  end

  @spec descend(t(), String.t(), Platform.t() | nil) :: t()
  def descend(%__MODULE__{} = path, digest, selected_platform) do
    %{
      path
      | seen: MapSet.put(path.seen, digest),
        depth: path.depth + 1,
        selected_platform: selected_platform
    }
  end

  @spec seen?(t(), String.t()) :: boolean()
  def seen?(%__MODULE__{seen: seen}, digest), do: MapSet.member?(seen, digest)
end
