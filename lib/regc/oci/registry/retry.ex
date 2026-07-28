defmodule Regc.Oci.Registry.Retry do
  @moduledoc false

  alias Regc.Oci.Options
  alias Regc.Oci.Transport.{Adapter, Failure, Request, Response}

  @retryable_statuses [408, 429]
  @months %{
    "Jan" => 1,
    "Feb" => 2,
    "Mar" => 3,
    "Apr" => 4,
    "May" => 5,
    "Jun" => 6,
    "Jul" => 7,
    "Aug" => 8,
    "Sep" => 9,
    "Oct" => 10,
    "Nov" => 11,
    "Dec" => 12
  }

  @spec request(Request.t(), Options.t()) ::
          {:ok, Response.t()} | {:error, Failure.t()}
  def request(%Request{} = request, %Options{} = options) do
    deadline = deadline(options.timeout)
    attempt(request, options, options, deadline, 0)
  end

  @doc false
  @spec retry_after_ms(Response.t(), non_neg_integer(), Options.t(), DateTime.t()) ::
          non_neg_integer()
  def retry_after_ms(
        %Response{headers: headers},
        attempt,
        %Options{} = options,
        now \\ DateTime.utc_now()
      ) do
    configured =
      options.retry_backoff
      |> Kernel.*(Integer.pow(2, min(attempt, 30)))
      |> min(options.retry_max_delay)

    case parse_retry_after(Map.get(headers, "retry-after"), now) do
      {:ok, delay} -> min(delay, options.retry_max_delay)
      :error -> configured
    end
  end

  defp attempt(request, options, original_options, deadline, attempt) do
    result = Adapter.request(request, options)

    cond do
      attempt >= original_options.max_retries ->
        result

      not retryable_result?(result) ->
        result

      not retryable_method?(request) ->
        result

      not Request.replayable?(request) ->
        close_response(result)
        {:error, Failure.from_transport(:non_replayable_body)}

      true ->
        delay = retry_delay(result, attempt, original_options)
        close_response(result)

        with :ok <- wait(delay, deadline),
             {:ok, next_options} <- next_options(original_options, deadline) do
          attempt(request, next_options, original_options, deadline, attempt + 1)
        else
          {:error, reason} ->
            {:error, Failure.from_transport(reason)}
        end
    end
  end

  defp retryable_result?({:error, %Failure{retryable?: true}}), do: true

  defp retryable_result?({:ok, %Response{status: status}}),
    do: status in @retryable_statuses or status >= 500

  defp retryable_result?(_result), do: false

  defp retryable_method?(%Request{retry_policy: :never}), do: false

  defp retryable_method?(%Request{retry_policy: :safe, method: method}),
    do: method in [:get, :head]

  defp retryable_method?(%Request{retry_policy: :idempotent, method: method}),
    do: method in [:get, :head, :put, :delete]

  defp retryable_method?(_request), do: false

  defp retry_delay({:ok, %Response{} = response}, attempt, options),
    do: retry_after_ms(response, attempt, options)

  defp retry_delay(_result, attempt, options) do
    options.retry_backoff
    |> Kernel.*(Integer.pow(2, min(attempt, 30)))
    |> min(options.retry_max_delay)
  end

  defp wait(0, _deadline), do: :ok
  defp wait(delay, :infinity), do: Process.sleep(delay)

  defp wait(delay, deadline) do
    case remaining(deadline) do
      remaining when remaining >= delay ->
        Process.sleep(delay)

      _remaining ->
        {:error, :deadline_exceeded}
    end
  end

  defp next_options(options, :infinity), do: {:ok, options}

  defp next_options(options, deadline) do
    case remaining(deadline) do
      0 -> {:error, :deadline_exceeded}
      timeout -> {:ok, %{options | timeout: timeout}}
    end
  end

  defp deadline(:infinity), do: :infinity
  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp close_response({:ok, %Response{close: close}}) when is_function(close, 0) do
    _ = close.()
    :ok
  end

  defp close_response(_result), do: :ok

  defp parse_retry_after(nil, _now), do: :error

  defp parse_retry_after(value, now) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {seconds, ""} when seconds >= 0 -> {:ok, seconds * 1_000}
      _other -> parse_retry_after_date(value, now)
    end
  end

  defp parse_retry_after(_value, _now), do: :error

  defp parse_retry_after_date(value, now) do
    with [_, day, month, year, hour, minute, second] <-
           Regex.run(
             ~r/\A[A-Z][a-z]{2}, ([0-9]{2}) ([A-Z][a-z]{2}) ([0-9]{4}) ([0-9]{2}):([0-9]{2}):([0-9]{2}) GMT\z/,
             String.trim(value)
           ),
         {:ok, month} <- Map.fetch(@months, month),
         {day, ""} <- Integer.parse(day),
         {year, ""} <- Integer.parse(year),
         {hour, ""} <- Integer.parse(hour),
         {minute, ""} <- Integer.parse(minute),
         {second, ""} <- Integer.parse(second),
         {:ok, naive} <- NaiveDateTime.new(year, month, day, hour, minute, second),
         {:ok, retry_at} <- DateTime.from_naive(naive, "Etc/UTC") do
      {:ok, max(DateTime.diff(retry_at, now, :millisecond), 0)}
    else
      _other -> :error
    end
  end
end
