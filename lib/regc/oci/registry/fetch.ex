defmodule Regc.Oci.Registry.Fetch do
  @moduledoc false

  alias Regc.Oci.{Error, Reference}
  alias Regc.Oci.Registry.{BearerAuth, ResponsePolicy, Subject, TransportPolicy}
  alias Regc.Oci.Transport.{Request, Response}

  @type subject :: Subject.input()

  @spec request(Request.t(), Regc.Oci.Options.t(), Reference.t(), subject()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def request(
        %Request{} = request,
        %Regc.Oci.Options{} = opts,
        %Reference{} = reference,
        subject
      ) do
    subject = Subject.new(subject)

    with {:ok, response} <- request_raw(request, opts, reference, subject) do
      ResponsePolicy.validate(response, request.max_body_bytes, reference, subject)
    end
  end

  @doc false
  @spec request_raw(Request.t(), Regc.Oci.Options.t(), Reference.t(), subject() | Subject.t()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def request_raw(
        %Request{} = request,
        %Regc.Oci.Options{} = opts,
        %Reference{} = reference,
        subject
      ) do
    subject = if is_struct(subject, Subject), do: subject, else: Subject.new(subject)

    with {:ok, response} <- TransportPolicy.request(request, opts, reference, subject),
         {:ok, response} <-
           BearerAuth.authenticate(response, request, opts, reference, subject) do
      {:ok, response}
    end
  end
end
