defmodule Regc.Oci.Reference do
  @moduledoc """
  A validated image reference, separate from its registry HTTP endpoint.
  """

  alias Regc.Host
  alias Regc.Oci.{Error, Options}
  alias Regc.Oci.Reference.Parser

  @enforce_keys [:registry, :repository]
  defstruct [
    :scheme,
    :registry,
    :api_registry,
    :path_prefix,
    :host,
    :repository,
    :tag,
    :digest,
    :original
  ]

  @type t :: %__MODULE__{
          scheme: String.t(),
          registry: String.t(),
          api_registry: String.t() | nil,
          path_prefix: String.t() | nil,
          host: Host.t() | nil,
          repository: String.t(),
          tag: String.t() | nil,
          digest: String.t() | nil,
          original: String.t()
        }

  @spec parse(String.t(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def parse(input, opts \\ [])

  def parse(input, _opts) when not is_binary(input) or input == "" do
    error(:invalid_reference, "image reference must be a non-empty string", input)
  end

  def parse(input, %Options{} = options), do: parse_reference(input, options)

  def parse(input, opts) when is_list(opts) do
    case Options.parse(opts) do
      {:ok, options} ->
        parse_reference(input, options)

      {:error, {:invalid_option, option}} ->
        error(:invalid_reference, Options.error_message(option), input)
    end
  end

  def parse(input, _opts) do
    error(:invalid_reference, "options must be a keyword list", input)
  end

  @spec selector(t()) :: String.t()
  def selector(%__MODULE__{digest: digest, tag: tag}), do: digest || tag

  @spec pin(t(), String.t()) :: t()
  def pin(%__MODULE__{} = reference, digest) do
    %{reference | tag: nil, digest: digest}
  end

  defp parse_reference(input, options) do
    case Parser.parse(input, options) do
      {:ok, fields} ->
        reference = struct!(__MODULE__, Map.put(fields, :original, input))

        case Host.resolve(reference, options.host_configs) do
          {:ok, reference} ->
            {:ok, reference}

          {:error, _reason} ->
            error(:invalid_reference, "registry host configuration is invalid", input)
        end

      {:error, code, message} ->
        error(code, message, input)
    end
  end

  defp error(code, message, reference) do
    Error.result(:reference, code, message, reference: reference)
  end
end
