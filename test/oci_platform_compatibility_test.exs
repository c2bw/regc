defmodule Regc.Oci.PlatformCompatibilityTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.{Digest, Platform}
  alias Regc.Oci.Platform.Compatibility

  @manifest_type "application/vnd.oci.image.manifest.v1+json"

  test "matches the pinned compatibility rules" do
    assert Compatibility.compatible?(
             platform("linux/amd64"),
             platform("linux/amd64")
           )

    refute Compatibility.compatible?(
             platform("linux/amd64"),
             platform("linux/arm64")
           )

    assert Compatibility.compatible?(
             platform("linux/arm/v7"),
             platform("linux/arm/v6")
           )

    refute Compatibility.compatible?(
             platform("linux/arm/v6"),
             platform("linux/arm/v7")
           )

    assert Compatibility.compatible?(
             platform("darwin/amd64/v2"),
             platform("linux/amd64")
           )

    refute Compatibility.compatible?(
             platform("freebsd/amd64"),
             platform("linux/amd64")
           )
  end

  test "normalizes default architecture variants for compatibility" do
    assert Compatibility.compatible?(
             platform("linux/arm64"),
             platform("linux/arm64/v8")
           )

    assert Compatibility.compatible?(
             platform("linux/amd64"),
             platform("linux/amd64/v1")
           )

    assert Compatibility.compatible?(
             platform("linux/arm"),
             platform("linux/arm/v7")
           )
  end

  test "handles Windows build compatibility and ranks the closest version" do
    host =
      platform(%{
        os: "windows",
        architecture: "amd64",
        os_version: "10.0.17763.2014"
      })

    previous =
      platform(%{
        os: "windows",
        architecture: "amd64",
        os_version: "10.0.17763.1224"
      })

    target =
      platform(%{
        os: "windows",
        architecture: "amd64",
        os_version: "10.0.17763.2114"
      })

    incompatible =
      platform(%{
        os: "windows",
        architecture: "amd64",
        os_version: "10.0.14393.4583"
      })

    assert Compatibility.compatible?(host, target)
    refute Compatibility.compatible?(host, incompatible)
    assert Compatibility.better?(host, target, previous)
  end

  test "matches the pinned comparison behavior for nonnumeric version segments" do
    host =
      platform(%{
        os: "windows",
        architecture: "amd64",
        os_version: "10.preview"
      })

    previous = %{host | os_version: "10.alpha.1"}
    target = %{host | os_version: "10.beta.2"}

    refute Compatibility.better?(host, target, previous)
  end

  test "selects the highest compatible CPU variant without exceeding the request" do
    v1 = descriptor("v1", "linux/amd64/v1")
    v2 = descriptor("v2", "linux/amd64/v2")
    v4 = descriptor("v4", "linux/amd64/v4")
    requested = platform("linux/amd64/v3")

    assert {:ok, ^v2} =
             Platform.select(
               [v1, v4, v2],
               requested,
               nil,
               :compatible_best
             )

    assert {:error, %Regc.Oci.Error{code: :platform_not_found}} =
             Platform.select(
               [v4],
               requested,
               nil,
               :compatible_best
             )
  end

  test "prefers the requested OS over a compatible virtualized target" do
    linux = descriptor("linux", "linux/amd64")
    darwin = descriptor("darwin", "darwin/amd64")

    assert {:ok, ^darwin} =
             Platform.select(
               [linux, darwin],
               platform("darwin/amd64"),
               nil,
               :compatible_best
             )
  end

  test "keeps the first descriptor when compatible candidates rank equally" do
    first = descriptor("first", "linux/amd64/v2")
    second = descriptor("second", "linux/amd64/v2")

    assert {:ok, ^first} =
             Platform.select(
               [first, second],
               platform("linux/amd64/v3"),
               nil,
               :compatible_best
             )
  end

  defp descriptor(seed, platform) do
    %{
      media_type: @manifest_type,
      digest: Digest.compute(seed),
      size: byte_size(seed),
      artifact_type: nil,
      data: nil,
      platform: platform(platform)
    }
  end

  defp platform(value) do
    {:ok, platform} = Platform.parse(value)
    platform
  end
end
