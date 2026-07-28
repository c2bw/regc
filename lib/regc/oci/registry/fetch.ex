defmodule Regc.Oci.Registry.Fetch do
  @moduledoc false

  alias Regc.Oci.{Error, Reference}
  alias Regc.Oci.Registry.{Auth, ResponsePolicy, Subject, TransportPolicy}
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
    started_at = System.monotonic_time(:millisecond)

    request
    |> mirror_candidates()
    |> request_candidates(request, opts, reference, subject, started_at)
  end

  defp do_request_raw(request, opts, reference, subject) do
    with {:ok, request} <- Auth.prepare(request, opts, reference, subject),
         {:ok, response} <- TransportPolicy.request(request, opts, reference, subject),
         {:ok, response} <-
           Auth.authenticate(response, request, opts, reference, subject) do
      {:ok, response}
    end
  end

  defp request_candidates(
         [candidate | rest],
         request,
         opts,
         reference,
         subject,
         started_at
       ) do
    with {:ok, attempt_opts} <- remaining_options(opts, started_at, reference, subject) do
      candidate_request = candidate_request(request, candidate)
      candidate_reference = candidate_reference(reference, candidate.host)

      case do_request_raw(candidate_request, attempt_opts, candidate_reference, subject) do
        {:ok, %Response{status: status} = response} when status in 200..299 ->
          {:ok, response}

        {:ok, %Response{} = response} ->
          close_response(response)
          request_candidates(rest, request, opts, reference, subject, started_at)

        {:error, %Error{}} ->
          request_candidates(rest, request, opts, reference, subject, started_at)
      end
    end
  end

  defp request_candidates([], request, opts, reference, subject, started_at) do
    with {:ok, attempt_opts} <- remaining_options(opts, started_at, reference, subject) do
      do_request_raw(without_mirror_metadata(request), attempt_opts, reference, subject)
    end
  end

  defp mirror_candidates(%Request{metadata: metadata}) when is_map(metadata),
    do: Map.get(metadata, :mirror_candidates, [])

  defp mirror_candidates(%Request{}), do: []

  defp candidate_request(request, candidate) do
    metadata =
      request.metadata
      |> Map.delete(:mirror_candidates)
      |> Map.put(:regc_host, candidate.host)
      |> Map.put(:logical_registry, candidate.logical_registry)

    %{request | url: candidate.url, headers: strip_sensitive(request.headers), metadata: metadata}
  end

  defp without_mirror_metadata(request),
    do: %{request | metadata: Map.delete(request.metadata, :mirror_candidates)}

  defp candidate_reference(reference, host) do
    %{
      reference
      | scheme: if(host.tls == :disabled, do: "http", else: "https"),
        api_registry: host.hostname,
        path_prefix: host.path_prefix,
        host: host
    }
  end

  defp strip_sensitive(headers) do
    Enum.reject(headers, fn {name, _value} ->
      String.downcase(to_string(name)) in [
        "authorization",
        "proxy-authorization",
        "cookie"
      ]
    end)
  end

  defp remaining_options(
         %Regc.Oci.Options{timeout: :infinity} = opts,
         _started_at,
         _reference,
         _subject
       ),
       do: {:ok, opts}

  defp remaining_options(
         %Regc.Oci.Options{timeout: timeout} = opts,
         started_at,
         reference,
         subject
       ) do
    elapsed = max(System.monotonic_time(:millisecond) - started_at, 0)
    remaining = timeout - elapsed

    if remaining > 0 do
      {:ok, %{opts | timeout: remaining}}
    else
      Subject.fetch_error(
        subject,
        :transport_error,
        subject.request_failed_message,
        reference,
        cause: :deadline_exceeded,
        retryable?: true
      )
    end
  end

  defp close_response(%Response{close: close}) when is_function(close, 0) do
    _ = close.()
    :ok
  end

  defp close_response(_response), do: :ok
end
