defmodule Regc.Oci.Platform.Parser do
  @moduledoc false

  alias Regc.Oci.Error
  alias Regc.Oci.Platform.{Local, Normalizer}
  alias Regc.Oci.Schema.Value

  @spec parse(String.t() | :local | map()) ::
          {:ok, map()} | {:error, Error.t()}
  def parse(:local) do
    {os, architecture} = Local.detect()
    {:ok, Normalizer.build(os, architecture)}
  end

  def parse(platform) when is_map(platform), do: parse_platform_map(platform)

  def parse(platform) when is_binary(platform) do
    case String.split(platform, "/") do
      [os, architecture] when os != "" and architecture != "" ->
        {:ok, Normalizer.build(os, architecture)}

      [os, architecture, variant]
      when os != "" and architecture != "" and variant != "" ->
        {:ok, Normalizer.build(os, architecture, variant)}

      _other ->
        error(:invalid_platform, "platform must have the form os/architecture[/variant]")
    end
  end

  def parse(_platform), do: error(:invalid_platform, "platform is invalid")

  @spec from_descriptor(map() | nil) ::
          {:ok, map() | nil} | {:error, :invalid_platform}
  def from_descriptor(nil), do: {:ok, nil}
  def from_descriptor(platform) when is_map(platform), do: normalize_descriptor_platform(platform)
  def from_descriptor(_platform), do: {:error, :invalid_platform}

  @spec from_config(map()) :: map()
  def from_config(config) when is_map(config) do
    Normalizer.build(
      Map.fetch!(config, :os),
      Map.fetch!(config, :architecture),
      Map.get(config, :variant),
      os_version: Map.get(config, :os_version),
      os_features: Map.get(config, :os_features, [])
    )
  end

  @spec validate_map(map() | nil) :: :ok | {:error, :invalid_platform}
  def validate_map(nil), do: :ok

  def validate_map(%{"os" => os, "architecture" => architecture} = platform)
      when is_binary(os) and os != "" and is_binary(architecture) and architecture != "" do
    if Value.valid?(platform["variant"], :optional_non_empty_string) and
         Value.valid?(platform["os.version"], :optional_non_empty_string) and
         Value.valid?(platform["os.features"], :optional_string_list) and
         Value.valid?(platform["features"], :optional_string_list) do
      :ok
    else
      {:error, :invalid_platform}
    end
  end

  def validate_map(_platform), do: {:error, :invalid_platform}

  defp normalize_descriptor_platform(platform) do
    case platform |> Normalizer.document() |> from_map() do
      {:ok, parsed} -> {:ok, parsed}
      :error -> {:error, :invalid_platform}
    end
  end

  defp from_map(%{"os" => os, "architecture" => architecture} = platform) do
    case validate_map(platform) do
      :ok ->
        {:ok,
         Normalizer.build(os, architecture, Map.get(platform, "variant"),
           os_version: Map.get(platform, "os.version"),
           os_features: Map.get(platform, "os.features", []),
           features: Map.get(platform, "features", [])
         )}

      {:error, :invalid_platform} ->
        :error
    end
  end

  defp from_map(_platform), do: :error

  defp parse_platform_map(platform) do
    case platform |> Normalizer.document() |> from_map() do
      {:ok, parsed} -> {:ok, parsed}
      :error -> error(:invalid_platform, "platform map is invalid")
    end
  end

  defp error(code, message) do
    Error.result(:platform, code, message)
  end
end
