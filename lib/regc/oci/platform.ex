defmodule Regc.Oci.Platform do
  @moduledoc """
  An OCI platform used for image selection and configuration validation.
  """

  alias Regc.Oci.Reference
  alias Regc.Oci.Platform.{Matcher, Parser, Validation}

  defstruct [:os, :architecture, :variant, :os_version, os_features: [], features: []]

  @type t :: %__MODULE__{
          os: String.t(),
          architecture: String.t(),
          variant: String.t() | nil,
          os_version: String.t() | nil,
          os_features: [String.t()],
          features: [String.t()]
        }

  @type descriptor :: %{
          required(:media_type) => String.t(),
          required(:digest) => String.t(),
          required(:size) => non_neg_integer(),
          optional(:artifact_type) => String.t() | nil,
          optional(:annotations) => map(),
          optional(:data) => String.t() | nil,
          optional(:platform) => t() | map() | nil,
          optional(:urls) => [String.t()] | nil
        }

  def parse(platform) do
    case Parser.parse(platform) do
      {:ok, fields} -> {:ok, struct!(__MODULE__, fields)}
      {:error, _error} = error -> error
    end
  end

  @doc false
  def from_descriptor(nil), do: {:ok, nil}

  def from_descriptor(platform) do
    case Parser.from_descriptor(platform) do
      {:ok, fields} -> {:ok, struct!(__MODULE__, fields)}
      {:error, :invalid_platform} = error -> error
    end
  end

  def advertised(descriptors) when is_list(descriptors) do
    descriptors
    |> Enum.flat_map(fn descriptor ->
      case from_descriptor(Map.get(descriptor, :platform)) do
        {:ok, platform} -> [platform]
        {:error, :invalid_platform} -> []
      end
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  def from_config(config), do: struct!(__MODULE__, Parser.from_config(config))
  @doc false
  defdelegate validate_map(platform), to: Parser

  def select(descriptors, %__MODULE__{} = requested),
    do: select(descriptors, requested, nil)

  def select(descriptors, %__MODULE__{} = requested, reference)
      when is_nil(reference) or is_struct(reference, Reference) do
    Matcher.select(descriptors, requested, reference, &from_descriptor/1)
  end

  def select(descriptors, %__MODULE__{} = requested, reference, policy)
      when (is_nil(reference) or is_struct(reference, Reference)) and
             policy in [:exact, :compatible_best] do
    Matcher.select(descriptors, requested, reference, &from_descriptor/1, policy)
  end

  @doc false
  defdelegate validate_config(config, expected, reference), to: Validation

  @doc false
  defdelegate validate_config(config, expected, reference, source), to: Validation

  @doc false
  defdelegate validate_direct_features(platform, reference), to: Validation
end
