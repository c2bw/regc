defmodule Regc.Oci.MediaType do
  @moduledoc false

  @oci_index "application/vnd.oci.image.index.v1+json"
  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @oci_artifact "application/vnd.oci.artifact.manifest.v1+json"
  @oci_config "application/vnd.oci.image.config.v1+json"
  @docker_index "application/vnd.docker.distribution.manifest.list.v2+json"
  @docker_manifest "application/vnd.docker.distribution.manifest.v2+json"
  @docker_config "application/vnd.docker.container.image.v1+json"

  @manifest_types [@oci_index, @oci_manifest, @oci_artifact, @docker_index, @docker_manifest]
  @index_types [@oci_index, @docker_index]
  @image_types [@oci_manifest, @docker_manifest]
  @artifact_types [@oci_artifact]
  @oci_types [@oci_index, @oci_manifest, @oci_artifact]

  @image_families %{
    @oci_manifest => %{
      config: @oci_config,
      layers: [
        "application/vnd.oci.image.layer.v1.tar",
        "application/vnd.oci.image.layer.v1.tar+gzip",
        "application/vnd.oci.image.layer.v1.tar+zstd",
        "application/vnd.oci.image.layer.nondistributable.v1.tar",
        "application/vnd.oci.image.layer.nondistributable.v1.tar+gzip",
        "application/vnd.oci.image.layer.nondistributable.v1.tar+zstd"
      ]
    },
    @docker_manifest => %{
      config: @docker_config,
      layers: [
        "application/vnd.docker.image.rootfs.diff.tar",
        "application/vnd.docker.image.rootfs.diff.tar.gzip",
        "application/vnd.docker.image.rootfs.foreign.diff.tar",
        "application/vnd.docker.image.rootfs.foreign.diff.tar.gzip"
      ]
    }
  }

  @spec manifest_types() :: [String.t()]
  def manifest_types, do: @manifest_types

  @spec manifest_kind(term()) :: {:ok, :index | :image | :artifact} | :error
  def manifest_kind(media_type) when media_type in @index_types, do: {:ok, :index}
  def manifest_kind(media_type) when media_type in @image_types, do: {:ok, :image}
  def manifest_kind(media_type) when media_type in @artifact_types, do: {:ok, :artifact}
  def manifest_kind(_media_type), do: :error

  @spec supported_manifest?(term()) :: boolean()
  def supported_manifest?(media_type), do: media_type in @manifest_types

  @spec image_graph_manifest?(term()) :: boolean()
  def image_graph_manifest?(media_type),
    do: media_type in @index_types or media_type in @image_types

  @spec index?(term()) :: boolean()
  def index?(media_type), do: media_type in @index_types

  @spec oci_manifest_document?(term()) :: boolean()
  def oci_manifest_document?(media_type), do: media_type in @oci_types

  @spec docker_index?(term()) :: boolean()
  def docker_index?(media_type), do: media_type == @docker_index

  @spec docker_config?(term()) :: boolean()
  def docker_config?(media_type), do: media_type == @docker_config

  @spec image_family!(String.t()) :: %{config: String.t(), layers: [String.t()]}
  def image_family!(manifest_media_type), do: Map.fetch!(@image_families, manifest_media_type)
end
