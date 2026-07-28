defmodule Regc.Error do
  @moduledoc """
  Structured failure returned by generalized registry and storage operations.

  Expected protocol and registry failures are returned as `{:error, error}`
  tuples rather than raised.
  """

  @type t :: %__MODULE__{
          stage: atom() | nil,
          code: atom() | nil,
          message: String.t() | nil,
          operation: atom() | nil,
          method: atom() | nil,
          url: String.t() | nil,
          reference: term(),
          digest: String.t() | nil,
          status: non_neg_integer() | nil,
          retryable?: boolean(),
          cause: term(),
          details: map(),
          metadata: map()
        }

  defexception [
    :stage,
    :code,
    :message,
    :operation,
    :method,
    :url,
    :reference,
    :digest,
    :status,
    :cause,
    retryable?: false,
    details: %{},
    metadata: %{}
  ]

  @spec new(atom(), atom(), String.t(), keyword()) :: t()
  def new(stage, code, message, opts \\ []) do
    struct!(
      __MODULE__,
      Enum.into(opts, %{
        stage: stage,
        code: code,
        message: message
      })
    )
  end

  @spec result(atom(), atom(), String.t(), keyword()) :: {:error, t()}
  def result(stage, code, message, opts \\ []) do
    {:error, new(stage, code, message, opts)}
  end

  @doc false
  @spec from_oci(Regc.Oci.Error.t(), keyword()) :: t()
  def from_oci(%Regc.Oci.Error{} = error, opts \\ []) do
    converted = %__MODULE__{
      stage: error.stage,
      code: error.code,
      message: error.message,
      reference: error.reference,
      digest: error.digest,
      status: error.status,
      retryable?: error.retryable?,
      cause: error.cause,
      details: error.details
    }

    struct!(converted, Map.new(opts))
  end
end
