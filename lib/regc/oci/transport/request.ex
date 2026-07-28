defmodule Regc.Oci.Transport.Request do
  @moduledoc """
  A single request passed to a custom `Regc.Oci.Transport`.

  Request bodies make replayability explicit:

    * `:none` and `{:iodata, data}` are replayable.
    * `{:factory, fun}` is replayable by invoking `fun` for each attempt.
    * `{:stream, enumerable}` is a one-shot body and must not be replayed.

  `response_mode` selects bounded buffering or incremental streaming.
  `max_body_bytes` remains as a compatibility bridge for existing custom
  transports; new code should use `response_mode`.

  `resolved_addresses`, when present, contains addresses already resolved and
  approved by Regc's built-in redirect or authentication policy.
  """

  @enforce_keys [:method, :url]
  defstruct [
    :method,
    :url,
    :resolved_addresses,
    headers: [],
    body: :none,
    content_length: :unknown,
    response_mode: nil,
    retry_policy: :safe,
    metadata: %{},
    max_body_bytes: :infinity
  ]

  @type method :: :head | :get | :post | :put | :patch | :delete
  @type body ::
          :none
          | {:iodata, iodata()}
          | {:stream, Enumerable.t()}
          | {:factory, (-> Enumerable.t())}
  @type response_mode :: {:buffer, non_neg_integer() | :infinity} | :stream
  @type retry_policy :: :never | :safe | :idempotent

  @type t :: %__MODULE__{
          method: method(),
          url: String.t(),
          headers: [{String.t(), String.t()}],
          body: body(),
          content_length: non_neg_integer() | :unknown,
          response_mode: response_mode() | nil,
          retry_policy: retry_policy(),
          max_body_bytes: non_neg_integer() | :infinity,
          resolved_addresses: [Regc.Oci.Transport.Address.address()] | nil,
          metadata: map()
        }

  @doc """
  Returns the effective response mode.

  Requests created before response modes were introduced continue to map
  `max_body_bytes` to a buffered response.
  """
  @spec response_mode(t()) :: response_mode()
  def response_mode(%__MODULE__{response_mode: nil, max_body_bytes: max_bytes}),
    do: {:buffer, max_bytes}

  def response_mode(%__MODULE__{response_mode: response_mode}), do: response_mode

  @doc """
  Returns whether the request body can be safely produced again.
  """
  @spec replayable?(t() | body()) :: boolean()
  def replayable?(%__MODULE__{body: body}), do: replayable?(body)
  def replayable?(:none), do: true
  def replayable?({:iodata, _data}), do: true
  def replayable?({:factory, factory}) when is_function(factory, 0), do: true
  def replayable?({:stream, _enumerable}), do: false
  def replayable?(_body), do: false
end
