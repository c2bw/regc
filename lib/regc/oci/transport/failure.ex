defmodule Regc.Oci.Transport.Failure do
  @moduledoc false

  @enforce_keys [:kind, :cause, :retryable?]
  defstruct [:kind, :cause, :details, retryable?: false]

  @type kind ::
          :body_too_large
          | :callback_control
          | :callback_exception
          | :invalid_option
          | :invalid_response
          | :invalid_result
          | :transport

  @type t :: %__MODULE__{
          kind: kind(),
          cause: term(),
          details: term(),
          retryable?: boolean()
        }

  @spec from_transport(term()) :: t()
  def from_transport({:body_too_large, details} = cause) do
    new(:body_too_large, cause, details: details)
  end

  def from_transport({:invalid_option, _option} = cause) do
    new(:invalid_option, cause)
  end

  def from_transport(cause) do
    new(:transport, cause, retryable?: Regc.Oci.Transport.retryable_error?(cause))
  end

  @spec invalid_response(term()) :: t()
  def invalid_response(response), do: new(:invalid_response, response)

  @spec invalid_result(term()) :: t()
  def invalid_result(result), do: new(:invalid_result, result)

  @spec callback_exception(Exception.t()) :: t()
  def callback_exception(cause), do: new(:callback_exception, cause)

  @spec callback_control(atom(), term()) :: t()
  def callback_control(kind, cause), do: new(:callback_control, {kind, cause})

  defp new(kind, cause, opts \\ []) do
    %__MODULE__{
      kind: kind,
      cause: cause,
      details: Keyword.get(opts, :details),
      retryable?: Keyword.get(opts, :retryable?, false)
    }
  end
end
