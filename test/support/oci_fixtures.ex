defmodule Regc.TestFixtures do
  @moduledoc false

  alias Regc.Oci.Digest
  alias Regc.RegistryTestTransport

  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @oci_index "application/vnd.oci.image.index.v1+json"

  def image_manifest(
        config_digest \\ sha256("c"),
        config_size \\ 123,
        config_overrides \\ %{}
      ) do
    JSON.encode!(%{
      "schemaVersion" => 2,
      "mediaType" => @oci_manifest,
      "config" =>
        Map.merge(
          %{
            "mediaType" => "application/vnd.oci.image.config.v1+json",
            "digest" => config_digest,
            "size" => config_size
          },
          config_overrides
        ),
      "layers" => [
        %{
          "mediaType" => "application/vnd.oci.image.layer.v1.tar+gzip",
          "digest" => sha256("a"),
          "size" => 456
        },
        %{
          "mediaType" => "application/vnd.oci.image.layer.v1.tar+gzip",
          "digest" => sha256("b"),
          "size" => 789
        }
      ]
    })
  end

  def image_config(overrides \\ %{}) do
    %{
      "created" => "2026-07-24T14:15:16.123456789Z",
      "architecture" => "amd64",
      "os" => "linux",
      "config" => %{
        "Env" => ["MIX_ENV=prod"],
        "Entrypoint" => ["/bin/sh", "-c"],
        "Cmd" => ["/app/start"]
      },
      "rootfs" => %{
        "type" => "layers",
        "diff_ids" => [sha256("d"), sha256("e")]
      },
      "history" => [
        %{"created" => "2026-07-24T14:15:16.123456789Z", "created_by" => "mix deps.get"},
        %{"created" => "2026-07-24T14:15:17.123456789Z", "created_by" => "mix release"}
      ]
    }
    |> Map.merge(overrides)
    |> JSON.encode!()
  end

  def image_index(child_digest, child_size) do
    index_manifest([
      descriptor(child_digest, child_size, @oci_manifest,
        platform: %{"os" => "linux", "architecture" => "arm64"}
      ),
      descriptor(child_digest, child_size, @oci_manifest,
        platform: %{"os" => "linux", "architecture" => "amd64"}
      )
    ])
  end

  def image_graph(config_overrides \\ %{}, opts \\ []) do
    config_body = image_config(config_overrides)
    config_digest = Digest.compute(config_body)

    manifest_body =
      image_manifest(
        config_digest,
        byte_size(config_body),
        Keyword.get(opts, :config_descriptor, %{})
      )

    %{
      config_body: config_body,
      config_digest: config_digest,
      manifest_body: manifest_body,
      manifest_digest: Digest.compute(manifest_body),
      transport:
        RegistryTestTransport.image(manifest_body, config_body,
          manifest_headers: Keyword.get(opts, :manifest_headers, %{}),
          config_headers: Keyword.get(opts, :config_headers, %{})
        )
    }
  end

  def descriptor(digest, size, media_type, opts \\ []) do
    %{
      "mediaType" => media_type,
      "digest" => digest,
      "size" => size
    }
    |> put_optional("platform", Keyword.get(opts, :platform))
    |> put_optional("data", Keyword.get(opts, :data))
  end

  def descriptor_for(body, media_type, opts \\ []) when is_binary(body) do
    descriptor(Digest.compute(body), byte_size(body), media_type, opts)
  end

  def index_manifest(descriptors, overrides \\ %{}) when is_list(descriptors) do
    %{
      "schemaVersion" => 2,
      "mediaType" => @oci_index,
      "manifests" => descriptors
    }
    |> Map.merge(overrides)
    |> JSON.encode!()
  end

  def sha256(character), do: "sha256:" <> String.duplicate(character, 64)

  defp put_optional(map, _key, nil), do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)
end
