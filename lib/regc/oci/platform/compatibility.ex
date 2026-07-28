defmodule Regc.Oci.Platform.Compatibility do
  @moduledoc false

  alias Regc.Oci.Platform

  @spec compatible?(Platform.t(), Platform.t()) :: boolean()
  def compatible?(%Platform{} = host, %Platform{} = target) do
    host = normalize(host)
    target = normalize(target)

    case host.os do
      os when os in ["linux", "freebsd"] ->
        same_os_architecture?(host, target) and
          variant_compatible?(host.variant, target.variant)

      "windows" ->
        windows_compatible?(host, target)

      "darwin" ->
        target.os in ["darwin", "linux"] and
          host.architecture == target.architecture and
          variant_compatible?(host.variant, target.variant)

      _other ->
        same_os_architecture?(host, target) and
          variant_compatible?(host.variant, target.variant) and
          host.os_version == target.os_version and
          host.os_features == target.os_features and
          host.features == target.features
    end
  end

  @spec better?(Platform.t(), Platform.t(), Platform.t() | nil) :: boolean()
  def better?(%Platform{} = host, %Platform{} = target, previous)
      when is_nil(previous) or is_struct(previous, Platform) do
    host = normalize(host)
    target = normalize(target)
    previous = if is_nil(previous), do: nil, else: normalize(previous)

    compatible?(host, target) and
      (is_nil(previous) or ranked_better?(host, target, previous))
  end

  defp ranked_better?(host, target, previous) do
    with :tie <- exact_preference(target.os, previous.os, host.os),
         :tie <-
           exact_preference(
             target.architecture,
             previous.architecture,
             host.architecture
           ),
         :tie <- variant_preference(host, target, previous),
         :tie <- version_preference(host, target, previous) do
      false
    else
      :better -> true
      :worse -> false
    end
  end

  defp variant_preference(_host, %{variant: variant}, %{variant: variant}), do: :tie

  defp variant_preference(host, target, previous) do
    case exact_preference(target.variant, previous.variant, host.variant) do
      :tie ->
        case compare_numbers(
               variant_version(target.variant),
               variant_version(previous.variant)
             ) do
          :gt -> :better
          :lt -> :worse
          :eq -> :tie
        end

      preference ->
        preference
    end
  end

  defp version_preference(_host, %{os_version: version}, %{os_version: version}), do: :tie

  defp version_preference(host, target, previous) do
    case exact_preference(
           target.os_version,
           previous.os_version,
           host.os_version
         ) do
      :tie ->
        case version_compare(previous.os_version, target.os_version) do
          :lt -> :better
          :gt -> :worse
          :eq -> :tie
        end

      preference ->
        preference
    end
  end

  defp exact_preference(target, previous, _host) when target == previous, do: :tie

  defp exact_preference(target, previous, host) when target == host and previous != host,
    do: :better

  defp exact_preference(target, previous, host) when previous == host and target != host,
    do: :worse

  defp exact_preference(_target, _previous, _host), do: :tie

  defp windows_compatible?(host, target) do
    cond do
      target.os == "windows" ->
        host.architecture == target.architecture and
          variant_compatible?(host.variant, target.variant) and
          os_version_compatible?(host.os_version, target.os_version)

      target.os == "linux" ->
        host.architecture == target.architecture and
          variant_compatible?(host.variant, target.variant)

      true ->
        false
    end
  end

  defp same_os_architecture?(left, right) do
    left.os == right.os and left.architecture == right.architecture
  end

  defp variant_compatible?(host, target) do
    host_version = variant_version(host)
    target_version = variant_version(target)

    host_version >= target_version or
      (host_version == 1 and is_nil(target)) or
      (is_nil(host) and target_version == 1)
  end

  defp variant_version(nil), do: 0

  defp variant_version(variant) do
    variant
    |> String.trim_leading("v")
    |> Integer.parse()
    |> case do
      {version, ""} -> version
      _invalid -> 0
    end
  end

  defp os_version_compatible?(nil, _target), do: true

  defp os_version_compatible?(host, target) do
    os_version_semver(host) == os_version_semver(target)
  end

  defp os_version_semver(nil), do: nil

  defp os_version_semver(version) do
    case String.split(version, ".") do
      parts when length(parts) >= 4 -> parts |> Enum.take(3) |> Enum.join(".")
      _parts -> version
    end
  end

  defp version_compare(left, right) do
    left
    |> version_parts()
    |> compare_version_parts(version_parts(right))
  end

  defp version_parts(nil), do: []
  defp version_parts(version), do: String.split(version, ".")

  defp compare_version_parts([], []), do: :eq
  defp compare_version_parts([_left | _rest], []), do: :gt
  defp compare_version_parts([], [_right | _rest]), do: :eq

  defp compare_version_parts([left | left_rest], [right | right_rest]) do
    case compare_version_part(left, right) do
      :eq -> compare_version_parts(left_rest, right_rest)
      :terminal_eq -> :eq
      order -> order
    end
  end

  defp compare_version_part(left, right) do
    case {Integer.parse(left), Integer.parse(right)} do
      {{left_number, ""}, {right_number, ""}} ->
        compare_numbers(left_number, right_number)

      {{_left_number, ""}, _invalid_right} ->
        :gt

      {_invalid_left, {_right_number, ""}} ->
        :lt

      {_invalid_left, _invalid_right} ->
        :terminal_eq
    end
  end

  defp compare_numbers(left, right) when left < right, do: :lt
  defp compare_numbers(left, right) when left > right, do: :gt
  defp compare_numbers(_left, _right), do: :eq

  defp normalize(%Platform{} = platform) do
    os = normalize_os(platform.os)
    {architecture, variant} = normalize_architecture(platform.architecture, platform.variant)

    %{
      platform
      | os: os,
        architecture: architecture,
        variant: variant,
        os_features: Enum.sort(platform.os_features),
        features: Enum.sort(platform.features)
    }
  end

  defp normalize_os("macos"), do: "darwin"
  defp normalize_os(os), do: String.downcase(os)

  defp normalize_architecture(architecture, variant) do
    architecture = String.downcase(architecture)
    variant = if is_binary(variant), do: String.downcase(variant)

    case architecture do
      "i386" ->
        {"386", nil}

      architecture when architecture in ["x86_64", "x86-64", "amd64"] ->
        {"amd64", if(variant == "v1", do: nil, else: variant)}

      architecture when architecture in ["aarch64", "arm64"] ->
        {"arm64", if(variant in ["8", "v8"], do: nil, else: variant)}

      "armhf" ->
        {"arm", "v7"}

      "armel" ->
        {"arm", "v6"}

      "arm" ->
        {"arm", normalize_arm_variant(variant)}

      _other ->
        {architecture, variant}
    end
  end

  defp normalize_arm_variant(variant) when variant in [nil, "7"], do: "v7"
  defp normalize_arm_variant(variant) when variant in ["5", "6", "8"], do: "v" <> variant
  defp normalize_arm_variant(variant), do: variant
end
