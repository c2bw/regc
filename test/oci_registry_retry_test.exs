defmodule Regc.Oci.Registry.RetryTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.Options
  alias Regc.Oci.Registry.Retry
  alias Regc.Oci.Transport.{Failure, Request, Response}

  test "retries safe transport failures up to a successful response" do
    attempts = :counters.new(1, [])

    transport = fn _request ->
      :counters.add(attempts, 1, 1)
      attempt = :counters.get(attempts, 1)

      if attempt < 3,
        do: {:error, :timeout},
        else: {:ok, %Response{status: 200, headers: %{}, body: "ok"}}
    end

    options = options(transport, max_retries: 2)

    assert {:ok, %Response{status: 200, body: "ok"}} =
             Retry.request(request(:get), options)

    assert :counters.get(attempts, 1) == 3
  end

  test "retries retryable statuses and closes discarded responses" do
    attempts = :counters.new(1, [])
    test_process = self()

    transport = fn _request ->
      :counters.add(attempts, 1, 1)

      case :counters.get(attempts, 1) do
        1 ->
          {:ok,
           %Response{
             status: 503,
             headers: %{"retry-after" => "0"},
             body: "",
             close: fn -> send(test_process, :retry_response_closed) end
           }}

        2 ->
          {:ok, %Response{status: 200, headers: %{}, body: "ok"}}
      end
    end

    assert {:ok, %Response{status: 200}} =
             Retry.request(request(:head), options(transport, max_retries: 1))

    assert_receive :retry_response_closed
    assert :counters.get(attempts, 1) == 2
  end

  test "does not retry unsafe methods under the safe policy" do
    attempts = :counters.new(1, [])

    transport = fn _request ->
      :counters.add(attempts, 1, 1)
      {:error, :timeout}
    end

    assert {:error, %Failure{cause: :timeout}} =
             Retry.request(request(:post), options(transport, max_retries: 3))

    assert :counters.get(attempts, 1) == 1
  end

  test "fails instead of replaying a one-shot idempotent request body" do
    attempts = :counters.new(1, [])

    transport = fn _request ->
      :counters.add(attempts, 1, 1)
      {:error, :timeout}
    end

    request = %Request{
      method: :put,
      url: "https://registry.example/v2/repo/manifests/latest",
      body: {:stream, ["manifest"]},
      retry_policy: :idempotent
    }

    assert {:error,
            %Failure{
              cause: :non_replayable_body,
              retryable?: false
            }} = Retry.request(request, options(transport, max_retries: 3))

    assert :counters.get(attempts, 1) == 1
  end

  test "stops at the configured retry limit" do
    attempts = :counters.new(1, [])

    transport = fn _request ->
      :counters.add(attempts, 1, 1)
      {:error, :timeout}
    end

    assert {:error, %Failure{cause: :timeout}} =
             Retry.request(request(:get), options(transport, max_retries: 2))

    assert :counters.get(attempts, 1) == 3
  end

  test "honors delta-seconds and HTTP-date Retry-After values with a cap" do
    options =
      options(fn _request -> {:error, :unused} end,
        retry_backoff: 100,
        retry_max_delay: 10_000
      )

    now = ~U[2026-07-28 12:00:00Z]

    assert Retry.retry_after_ms(
             response_with_retry_after("3"),
             0,
             options,
             now
           ) == 3_000

    assert Retry.retry_after_ms(
             response_with_retry_after("Tue, 28 Jul 2026 12:00:02 GMT"),
             0,
             options,
             now
           ) == 2_000

    capped = %{options | retry_max_delay: 1_000}

    assert Retry.retry_after_ms(
             response_with_retry_after("99"),
             0,
             capped,
             now
           ) == 1_000

    assert Retry.retry_after_ms(response_with_retry_after("invalid"), 2, capped, now) ==
             400
  end

  test "does not sleep past the total request deadline" do
    attempts = :counters.new(1, [])

    transport = fn _request ->
      :counters.add(attempts, 1, 1)
      {:error, :timeout}
    end

    options =
      options(transport,
        max_retries: 1,
        retry_backoff: 100,
        retry_max_delay: 100,
        timeout: 10
      )

    assert {:error,
            %Failure{
              cause: :deadline_exceeded,
              retryable?: false
            }} = Retry.request(request(:get), options)

    assert :counters.get(attempts, 1) == 1
  end

  defp request(method) do
    %Request{
      method: method,
      url: "https://registry.example/v2/"
    }
  end

  defp response_with_retry_after(value) do
    %Response{
      status: 503,
      headers: %{"retry-after" => value},
      body: ""
    }
  end

  defp options(transport, overrides) do
    defaults = [
      transport: transport,
      max_retries: 2,
      retry_backoff: 0,
      retry_max_delay: 0
    ]

    {:ok, options} = Options.parse(Keyword.merge(defaults, overrides))
    options
  end
end
