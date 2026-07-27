defmodule Regc.Oci.Blob do
  @moduledoc false

  alias Regc.Oci.{Descriptor, Error, Options, Reference}
  alias Regc.Oci.Blob.{Fetcher, Verifier}

  @spec fetch_config(Reference.t(), Descriptor.t(), Options.t()) ::
          {:ok, binary()} | {:error, Error.t()}
  def fetch_config(
        %Reference{} = reference,
        %Descriptor{} = descriptor,
        %Options{} = options
      ) do
    with {:ok, options} <- validate_options(options, reference, descriptor) do
      fetch_config_with_options(reference, descriptor, options)
    end
  end

  @doc false
  @spec fetch_config_with_options(Reference.t(), Descriptor.t(), Options.t()) ::
          {:ok, binary()} | {:error, Error.t()}
  def fetch_config_with_options(
        %Reference{} = reference,
        %Descriptor{} = descriptor,
        %Options{} = options
      ) do
    with :ok <- validate_declared_size(descriptor, options.max_config_bytes, reference),
         {:ok, bytes} <-
           Fetcher.fetch(reference, descriptor, options.max_config_bytes, options),
         :ok <- Verifier.verify(bytes, descriptor) do
      {:ok, bytes}
    else
      {:error, %Error{} = error} ->
        {:error, error}

      {:error, reason} ->
        content_error(reason, descriptor, reference)
    end
  end

  defp validate_options(options, reference, descriptor) do
    case Options.validate(options) do
      {:ok, options} ->
        {:ok, options}

      {:error, {:invalid_option, :max_config_bytes}} ->
        invalid_limit(reference, descriptor)

      {:error, {:invalid_option, option} = cause} ->
        error(
          :config_fetch,
          :invalid_option,
          Options.error_message(option),
          reference,
          digest: descriptor.digest,
          cause: cause
        )
    end
  end

  defp validate_declared_size(descriptor, max_bytes, reference) do
    case Verifier.validate_declared_size(descriptor, max_bytes) do
      :ok ->
        :ok

      {:error, :invalid_limit} ->
        invalid_limit(reference, descriptor)

      {:error, {:declared_too_large, details}} ->
        error(
          :config_verify,
          :config_too_large,
          "config exceeds the configured #{max_bytes} byte limit",
          reference,
          digest: descriptor.digest,
          details: details
        )
    end
  end

  defp content_error(:invalid_data, descriptor, reference) do
    error(
      :config_verify,
      :invalid_config,
      "inline config data is not valid Base64",
      reference,
      digest: descriptor.digest
    )
  end

  defp content_error(:invalid_data_limit, descriptor, reference) do
    invalid_limit(reference, descriptor)
  end

  defp content_error({:data_too_large, details}, descriptor, reference) do
    error(
      :config_verify,
      :config_too_large,
      "config exceeds the configured byte limit",
      reference,
      digest: descriptor.digest,
      details: Map.new(details)
    )
  end

  defp content_error({:size_mismatch, details}, descriptor, reference) do
    error(
      :config_verify,
      :size_mismatch,
      "config size does not match its descriptor",
      reference,
      digest: descriptor.digest,
      details: details
    )
  end

  defp content_error({:digest_mismatch, details}, descriptor, reference) do
    error(
      :config_verify,
      :digest_mismatch,
      "config digest does not match its descriptor",
      reference,
      digest: descriptor.digest,
      details: Map.delete(details, :expected)
    )
  end

  defp invalid_limit(reference, descriptor) do
    error(
      :config_fetch,
      :invalid_option,
      Options.error_message(:max_config_bytes),
      reference,
      digest: descriptor.digest,
      cause: {:invalid_option, :max_config_bytes}
    )
  end

  defp error(stage, code, message, reference, opts) do
    Error.result(stage, code, message, Keyword.put(opts, :reference, reference))
  end
end
