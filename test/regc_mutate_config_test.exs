defmodule Regc.Mutate.ConfigTest do
  use ExUnit.Case, async: true

  alias Regc.Mutate
  alias Regc.Mutate.Config
  alias Regc.Oci.Digest

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @oci_config "application/vnd.oci.image.config.v1+json"
  @oci_layer "application/vnd.oci.image.layer.v1.tar+gzip"

  test "updates labels, volumes, and exposed ports without mutating input data" do
    fixture = image_fixture()
    original_config = fixture.config

    assert {:ok, mutation} =
             Mutate.new(fixture.manifest_raw, fixture.config_raw)

    assert {:ok, unchanged} =
             Config.delete_label(mutation, "org.example.missing")

    assert unchanged.changes == []

    assert {:ok, unchanged} =
             Config.remove_volume(unchanged, "/missing")

    assert unchanged.changes == []

    assert {:ok, mutation} =
             Config.put_label(unchanged, "org.example.release", "stable")

    assert {:ok, mutation} = Config.add_volume(mutation, "/cache")
    assert {:ok, mutation} = Config.add_exposed_port(mutation, "8080/tcp")

    assert {:ok, unchanged} = Config.add_volume(mutation, "/cache")
    assert unchanged.changes == mutation.changes

    assert {:ok, mutation} =
             Config.delete_label(unchanged, "org.example.old")

    assert {:ok, mutation} = Config.remove_volume(mutation, "/data")
    assert {:ok, mutation} = Config.remove_exposed_port(mutation, "80/tcp")

    assert {:ok, result} = Mutate.finalize(mutation)

    runtime = result.config["config"]
    assert runtime["Labels"]["org.example.release"] == "stable"
    refute Map.has_key?(runtime["Labels"], "org.example.old")
    assert runtime["Volumes"] == %{"/cache" => %{}}
    assert runtime["ExposedPorts"] == %{"8080/tcp" => %{}}

    assert result.manifest["config"]["digest"] ==
             result.config_descriptor.digest

    assert result.manifest["config"]["size"] ==
             byte_size(result.config_raw)

    assert fixture.config == original_config
    assert length(result.changes) == 6
  end

  test "caps timestamps while preserving leading base history" do
    fixture = image_fixture()

    assert {:ok, mutation} =
             Mutate.new(fixture.manifest_raw, fixture.config_raw)

    assert {:ok, mutation} =
             Config.normalize_timestamps(
               mutation,
               "2024-06-01T00:00:00+00:00",
               mode: :max,
               base_layers: 1
             )

    assert {:ok, result} = Mutate.finalize(mutation)

    assert result.config["created"] == "2024-06-01T00:00:00Z"

    assert Enum.map(result.config["history"], & &1["created"]) == [
             "2023-01-01T00:00:00Z",
             "2024-06-01T00:00:00Z",
             "2024-06-01T00:00:00Z"
           ]
  end

  test "sets timestamps from a config label" do
    fixture = image_fixture()

    assert {:ok, mutation} =
             Mutate.new(fixture.manifest_raw, fixture.config_raw)

    assert {:ok, mutation} =
             Config.normalize_timestamps_from_label(
               mutation,
               "org.opencontainers.image.created",
               mode: :set
             )

    assert {:ok, result} = Mutate.finalize(mutation)
    expected = "2022-02-03T04:05:06Z"

    assert result.config["created"] == expected
    assert Enum.all?(result.config["history"], &(&1["created"] == expected))

    assert List.last(result.changes).details.source_label ==
             "org.opencontainers.image.created"
  end

  test "returns structured errors for invalid config mutations" do
    fixture = image_fixture()

    assert {:ok, mutation} =
             Mutate.new(fixture.manifest_raw, fixture.config_raw)

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Config.put_label(mutation, "", "value")

    assert {:error, %Regc.Error{code: :invalid_timestamp}} =
             Config.normalize_timestamps(mutation, "not-a-time")

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Config.normalize_timestamps(
               mutation,
               "2024-01-01T00:00:00Z",
               mode: :invalid
             )

    assert {:error, %Regc.Error{code: :label_not_found}} =
             Config.normalize_timestamps_from_label(
               mutation,
               "org.example.missing"
             )

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Config.add_volume(mutation, "")

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Config.remove_volume(mutation, nil)

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Config.add_exposed_port(mutation, 8080)

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Config.remove_exposed_port(mutation, "")

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Config.normalize_timestamps(
               mutation,
               "2024-01-01T00:00:00Z",
               [:not_keyword]
             )

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Config.normalize_timestamps(
               mutation,
               "2024-01-01T00:00:00Z",
               unknown: true
             )

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Config.normalize_timestamps(
               mutation,
               "2024-01-01T00:00:00Z",
               base_layers: -1
             )

    assert {:error, %Regc.Error{code: :invalid_timestamp}} =
             Config.normalize_timestamps(mutation, 1_700_000_000)
  end

  test "uses DateTime inputs and preserves an absent runtime config on no-op deletes" do
    fixture = image_fixture()
    config = Map.delete(fixture.config, "config")
    config_raw = JSON.encode!(config)

    manifest =
      fixture.manifest
      |> put_in(["config", "digest"], Digest.compute(config_raw))
      |> put_in(["config", "size"], byte_size(config_raw))

    manifest_raw = JSON.encode!(manifest)

    assert {:ok, mutation} = Mutate.new(manifest_raw, config_raw)
    assert {:ok, mutation} = Config.delete_label(mutation, "missing")
    assert {:ok, mutation} = Config.remove_volume(mutation, "/missing")
    assert {:ok, mutation} = Config.remove_exposed_port(mutation, "80/tcp")
    assert mutation.changes == []
    refute Map.has_key?(mutation.config, "config")

    assert {:ok, mutation} =
             Config.normalize_timestamps(
               mutation,
               ~U[2024-02-03 04:05:06.123456Z],
               mode: :set
             )

    assert {:ok, result} = Mutate.finalize(mutation)
    assert result.config["created"] == "2024-02-03T04:05:06.123456Z"
    refute Map.has_key?(result.config, "config")
  end

  defp image_fixture do
    layer_bodies = ["base-layer", "application-layer"]

    layers =
      Enum.map(layer_bodies, fn body ->
        %{
          "mediaType" => @oci_layer,
          "digest" => Digest.compute(body),
          "size" => byte_size(body)
        }
      end)

    config = %{
      "created" => "2025-01-01T00:00:00Z",
      "architecture" => "amd64",
      "os" => "linux",
      "config" => %{
        "Labels" => %{
          "org.example.old" => "remove",
          "org.opencontainers.image.created" => "2022-02-03T04:05:06Z"
        },
        "Volumes" => %{"/data" => %{}},
        "ExposedPorts" => %{"80/tcp" => %{}}
      },
      "rootfs" => %{
        "type" => "layers",
        "diff_ids" => [
          Digest.compute("base-uncompressed"),
          Digest.compute("application-uncompressed")
        ]
      },
      "history" => [
        %{
          "created" => "2023-01-01T00:00:00Z",
          "created_by" => "COPY base /"
        },
        %{
          "created" => "2026-01-01T00:00:00Z",
          "created_by" => "LABEL release=stable",
          "empty_layer" => true
        },
        %{
          "created" => "2026-02-01T00:00:00Z",
          "created_by" => "COPY application /app"
        }
      ]
    }

    config_raw = JSON.encode!(config)

    manifest = %{
      "schemaVersion" => 2,
      "mediaType" => @oci_manifest,
      "config" => %{
        "mediaType" => @oci_config,
        "digest" => Digest.compute(config_raw),
        "size" => byte_size(config_raw)
      },
      "layers" => layers
    }

    %{
      manifest: manifest,
      manifest_raw: JSON.encode!(manifest),
      config: config,
      config_raw: config_raw
    }
  end
end
