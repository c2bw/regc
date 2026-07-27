defmodule Regc.Oci.Error do
  @moduledoc """
  Structured error returned while resolving image metadata.
  """

  @type t :: %__MODULE__{
          stage: atom() | nil,
          code: atom() | nil,
          message: String.t() | nil,
          reference: term(),
          digest: String.t() | nil,
          status: non_neg_integer() | nil,
          retryable?: boolean(),
          cause: term(),
          details: map()
        }

  defexception [
    :stage,
    :code,
    :message,
    :reference,
    :digest,
    :status,
    :cause,
    retryable?: false,
    details: %{}
  ]

  @spec new(atom(), atom(), String.t(), keyword()) :: t()
  def new(stage, code, message, opts \\ []) do
    %__MODULE__{
      stage: stage,
      code: code,
      message: message,
      reference: Keyword.get(opts, :reference),
      digest: Keyword.get(opts, :digest),
      status: Keyword.get(opts, :status),
      retryable?: Keyword.get(opts, :retryable?, false),
      cause: Keyword.get(opts, :cause),
      details: Keyword.get(opts, :details, %{})
    }
  end

  @spec result(atom(), atom(), String.t(), keyword()) :: {:error, t()}
  def result(stage, code, message, opts \\ []) do
    {:error, new(stage, code, message, opts)}
  end
end
