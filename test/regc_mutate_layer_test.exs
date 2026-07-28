defmodule Regc.Mutate.LayerTest do
  use ExUnit.Case, async: true

  alias Regc.Mutate
  alias Regc.Mutate.Layer
  alias Regc.Oci.Digest

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @oci_config "application/vnd.oci.image.config.v1+json"
  @oci_layer "application/vnd.oci.image.layer.v1.tar+gzip"

  test "removes an indexed layer and its aligned diff ID and history entry" do
    history = [
      history_entry("base"),
      %{
        "created" => "2024-01-01T00:00:00Z",
        "created_by" => "LABEL release=stable",
        "empty_layer" => true
      },
      history_entry("application-one"),
      history_entry("application-two")
    ]

    fixture =
      image_fixture(
        ["base", "application-one", "application-two"],
        history: history
      )

    assert {:ok, mutation} =
             Mutate.new(fixture.manifest_raw, fixture.config_raw)

    removed_digest =
      fixture.manifest["layers"]
      |> Enum.at(1)
      |> Map.fetch!("digest")

    assert {:ok, mutation} = Layer.remove(mutation, 1)
    assert {:ok, result} = Mutate.finalize(mutation)

    assert Enum.map(result.manifest["layers"], & &1["digest"]) == [
             fixture.manifest["layers"] |> Enum.at(0) |> Map.fetch!("digest"),
             fixture.manifest["layers"] |> Enum.at(2) |> Map.fetch!("digest")
           ]

    assert result.config["rootfs"]["diff_ids"] == [
             Digest.compute("base-uncompressed"),
             Digest.compute("application-two-uncompressed")
           ]

    assert Enum.map(result.config["history"], & &1["created_by"]) == [
             "COPY base /base",
             "LABEL release=stable",
             "COPY application-two /application-two"
           ]

    assert Enum.map(result.removed_layers, & &1.digest) == [removed_digest]
    assert result.added_layers == []
  end

  test "removes layers selected by created_by history" do
    fixture = image_fixture(["base", "debug-files", "application"])

    assert {:ok, mutation} =
             Mutate.new(fixture.manifest_raw, fixture.config_raw)

    assert {:ok, mutation} =
             Layer.remove_by_created_by(
               mutation,
               ~r/^COPY debug-files /
             )

    assert {:ok, result} = Mutate.finalize(mutation)
    assert length(result.manifest["layers"]) == 2

    refute Enum.any?(
             result.config["history"],
             &String.contains?(&1["created_by"], "debug-files")
           )

    assert {:error, %Regc.Error{code: :layer_not_found}} =
             Layer.remove_by_created_by(mutation, ~r/does-not-match/)
  end

  test "rebases an exact image prefix and reports required layer changes" do
    old_base = image_fixture(["old-base"])
    new_base = image_fixture(["new-base-one", "new-base-two"])
    current = image_fixture(["old-base", "application"])

    assert {:ok, old_mutation} =
             Mutate.new(old_base.manifest_raw, old_base.config_raw)

    assert {:ok, new_mutation} =
             Mutate.new(new_base.manifest_raw, new_base.config_raw)

    assert {:ok, old_result} = Mutate.finalize(old_mutation)
    assert {:ok, new_result} = Mutate.finalize(new_mutation)

    current_manifest =
      Map.put(
        current.manifest,
        "annotations",
        %{
          "org.opencontainers.image.base.name" => "registry.example/base:stable",
          "org.opencontainers.image.base.digest" => old_mutation.manifest_descriptor.digest
        }
      )

    current_manifest_raw = JSON.encode!(current_manifest)

    assert {:ok, mutation} =
             Mutate.new(current_manifest_raw, current.config_raw)

    assert {:ok, mutation} =
             Layer.rebase(
               mutation,
               old_result,
               new_result,
               base_name: "registry.example/base:stable"
             )

    assert {:ok, result} = Mutate.finalize(mutation)

    expected_layer_digests =
      Enum.map(new_base.manifest["layers"], & &1["digest"]) ++
        [
          current.manifest["layers"]
          |> List.last()
          |> Map.fetch!("digest")
        ]

    assert Enum.map(result.manifest["layers"], & &1["digest"]) ==
             expected_layer_digests

    assert result.config["rootfs"]["diff_ids"] ==
             new_base.config["rootfs"]["diff_ids"] ++
               [Digest.compute("application-uncompressed")]

    assert Enum.map(result.config["history"], & &1["created_by"]) ==
             Enum.map(new_base.config["history"], & &1["created_by"]) ++
               ["COPY application /application"]

    assert result.manifest["annotations"]["org.opencontainers.image.base.digest"] ==
             new_result.manifest_descriptor.digest

    assert length(result.added_layers) == 2
    assert length(result.removed_layers) == 1
  end

  test "rejects a rebase when the declared old base is not an exact prefix" do
    current = image_fixture(["actual-base", "application"])
    wrong_base = image_fixture(["different-base"])
    new_base = image_fixture(["new-base"])

    assert {:ok, current} =
             Mutate.new(current.manifest_raw, current.config_raw)

    assert {:ok, wrong_base} =
             Mutate.new(wrong_base.manifest_raw, wrong_base.config_raw)

    assert {:ok, new_base} =
             Mutate.new(new_base.manifest_raw, new_base.config_raw)

    assert {:error, %Regc.Error{code: :base_mismatch}} =
             Layer.rebase(current, wrong_base, new_base)

    assert {:error, %Regc.Error{code: :layer_not_found}} =
             Layer.remove(current, 10)

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Layer.remove(current, -1)

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Layer.remove_by_created_by(current, "COPY")

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Layer.rebase(current, wrong_base, new_base, [:not_keyword])

    assert {:error, %Regc.Error{code: :invalid_option}} =
             Layer.rebase(current, wrong_base, new_base, unknown: true)

    assert {:error, %Regc.Error{code: :invalid_base}} =
             Layer.rebase(current, :not_a_base, new_base)
  end

  defp image_fixture(layer_names, opts \\ []) do
    layers =
      Enum.map(layer_names, fn name ->
        body = "#{name}-compressed"

        %{
          "mediaType" => @oci_layer,
          "digest" => Digest.compute(body),
          "size" => byte_size(body)
        }
      end)

    history =
      Keyword.get_lazy(opts, :history, fn ->
        Enum.map(layer_names, &history_entry/1)
      end)

    config = %{
      "created" => "2024-01-01T00:00:00Z",
      "architecture" => "amd64",
      "os" => "linux",
      "config" => %{},
      "rootfs" => %{
        "type" => "layers",
        "diff_ids" => Enum.map(layer_names, &Digest.compute("#{&1}-uncompressed"))
      },
      "history" => history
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

  defp history_entry(name) do
    %{
      "created" => "2024-01-01T00:00:00Z",
      "created_by" => "COPY #{name} /#{name}"
    }
  end
end
