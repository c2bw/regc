defmodule Regc.Oci.Registry.Subject do
  @moduledoc false

  alias Regc.Oci.{Error, Reference}

  @enforce_keys [
    :kind,
    :fetch_stage,
    :verify_stage,
    :too_large_code,
    :invalid_content_code,
    :limit_option,
    :name,
    :request_failed_message
  ]
  defstruct [
    :kind,
    :digest,
    :fetch_stage,
    :verify_stage,
    :too_large_code,
    :invalid_content_code,
    :limit_option,
    :name,
    :request_failed_message
  ]

  @type input ::
          :manifest
          | :tags
          | :catalog
          | :referrers
          | {:config, String.t()}
          | {:blob, String.t()}
  @type t :: %__MODULE__{
          kind: :manifest | :config | :blob | :tags | :catalog | :referrers,
          digest: String.t() | nil,
          fetch_stage: atom(),
          verify_stage: atom(),
          too_large_code: atom(),
          invalid_content_code: atom(),
          limit_option: atom(),
          name: String.t(),
          request_failed_message: String.t()
        }

  @spec new(input()) :: t()
  def new(:manifest) do
    %__MODULE__{
      kind: :manifest,
      fetch_stage: :manifest_fetch,
      verify_stage: :manifest_verify,
      too_large_code: :manifest_too_large,
      invalid_content_code: :invalid_manifest,
      limit_option: :max_manifest_bytes,
      name: "manifest",
      request_failed_message: "manifest request failed"
    }
  end

  def new({:config, digest}) do
    %__MODULE__{
      kind: :config,
      digest: digest,
      fetch_stage: :config_fetch,
      verify_stage: :config_verify,
      too_large_code: :config_too_large,
      invalid_content_code: :invalid_config,
      limit_option: :max_config_bytes,
      name: "config",
      request_failed_message: "config blob request failed"
    }
  end

  def new({:blob, digest}) do
    %__MODULE__{
      kind: :blob,
      digest: digest,
      fetch_stage: :blob_fetch,
      verify_stage: :blob_verify,
      too_large_code: :blob_too_large,
      invalid_content_code: :invalid_blob,
      limit_option: :max_config_bytes,
      name: "blob",
      request_failed_message: "blob request failed"
    }
  end

  def new(:tags), do: listing(:tags, "tag list")
  def new(:catalog), do: listing(:catalog, "repository catalog")
  def new(:referrers), do: listing(:referrers, "referrer list")

  @spec fetch_error(t(), atom(), String.t(), Reference.t(), keyword()) ::
          {:error, Error.t()}
  def fetch_error(%__MODULE__{} = subject, code, message, reference, opts \\ []) do
    error(subject, subject.fetch_stage, code, message, reference, opts)
  end

  @spec verify_error(t(), atom(), String.t(), Reference.t(), keyword()) ::
          {:error, Error.t()}
  def verify_error(%__MODULE__{} = subject, code, message, reference, opts \\ []) do
    error(subject, subject.verify_stage, code, message, reference, opts)
  end

  defp error(subject, stage, code, message, reference, opts) do
    opts =
      opts
      |> Keyword.put(:reference, reference)
      |> Keyword.put(:digest, subject.digest)

    Error.result(stage, code, message, opts)
  end

  defp listing(kind, name) do
    %__MODULE__{
      kind: kind,
      fetch_stage: kind,
      verify_stage: kind,
      too_large_code: :response_too_large,
      invalid_content_code: :invalid_response,
      limit_option: :max_manifest_bytes,
      name: name,
      request_failed_message: "#{name} request failed"
    }
  end
end
