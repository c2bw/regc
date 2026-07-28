defmodule Regc.HostLimiterTest do
  use ExUnit.Case, async: false

  alias Regc.{Client, Manifest}
  alias Regc.Oci.Transport.Response
  alias Regc.TestFixtures

  @media_type "application/vnd.oci.image.manifest.v1+json"
  @first "one.example/team/app:latest"
  @second "two.example/team/app:latest"

  test "bounds concurrent requests to one host" do
    test_process = self()
    body = TestFixtures.image_manifest()

    transport = fn request ->
      send(test_process, {:entered, self(), request.url})
      receive do: (:continue -> manifest_response(body))
    end

    client =
      Client.new(
        hosts: %{"one.example" => %{request_concurrency: 1}},
        transport: transport,
        max_retries: 0
      )

    first = Task.async(fn -> Manifest.get(client, @first) end)
    assert_receive {:entered, first_pid, _url}

    second = Task.async(fn -> Manifest.get(client, @first) end)
    refute_receive {:entered, _pid, _url}, 75

    send(first_pid, :continue)
    assert {:ok, _manifest} = Task.await(first)

    assert_receive {:entered, second_pid, _url}
    send(second_pid, :continue)
    assert {:ok, _manifest} = Task.await(second)
    assert Client.close(client) == :ok
  end

  test "does not serialize unrelated hosts" do
    test_process = self()
    body = TestFixtures.image_manifest()

    transport = fn request ->
      send(test_process, {:entered, self(), URI.parse(request.url).host})
      receive do: (:continue -> manifest_response(body))
    end

    client =
      Client.new(
        hosts: %{
          "one.example" => %{request_concurrency: 1},
          "two.example" => %{request_concurrency: 1}
        },
        transport: transport,
        max_retries: 0
      )

    first = Task.async(fn -> Manifest.get(client, @first) end)
    second = Task.async(fn -> Manifest.get(client, @second) end)

    assert_receive {:entered, first_pid, first_host}
    assert_receive {:entered, second_pid, second_host}
    assert MapSet.new([first_host, second_host]) == MapSet.new(["one.example", "two.example"])

    send(first_pid, :continue)
    send(second_pid, :continue)
    assert {:ok, _manifest} = Task.await(first)
    assert {:ok, _manifest} = Task.await(second)
    assert Client.close(client) == :ok
  end

  test "spaces starts according to the per-host request rate" do
    test_process = self()
    body = TestFixtures.image_manifest()

    transport = fn _request ->
      send(test_process, {:started_at, System.monotonic_time(:millisecond)})
      manifest_response(body)
    end

    client =
      Client.new(
        hosts: %{
          "one.example" => %{request_concurrency: 2, request_rate: 10}
        },
        transport: transport,
        max_retries: 0
      )

    first = Task.async(fn -> Manifest.get(client, @first) end)
    second = Task.async(fn -> Manifest.get(client, @first) end)

    assert_receive {:started_at, first_start}
    assert_receive {:started_at, second_start}, 1_000
    assert second_start - first_start >= 80
    assert {:ok, _manifest} = Task.await(first)
    assert {:ok, _manifest} = Task.await(second)
    assert Client.close(client) == :ok
  end

  test "includes queue time in the operation deadline" do
    test_process = self()
    body = TestFixtures.image_manifest()

    transport = fn _request ->
      send(test_process, {:entered, self()})
      receive do: (:continue -> manifest_response(body))
    end

    client =
      Client.new(
        hosts: %{"one.example" => %{request_concurrency: 1}},
        transport: transport,
        max_retries: 0
      )

    first = Task.async(fn -> Manifest.get(client, @first, timeout: 1_000) end)
    assert_receive {:entered, first_pid}

    assert {:error,
            %Regc.Error{
              stage: :manifest_fetch,
              code: :transport_error,
              cause: :deadline_exceeded
            }} = Manifest.get(client, @first, timeout: 50)

    send(first_pid, :continue)
    assert {:ok, _manifest} = Task.await(first)
    assert Client.close(client) == :ok
  end

  defp manifest_response(body) do
    {:ok,
     %Response{
       status: 200,
       body: body,
       headers: %{"content-type" => @media_type}
     }}
  end
end
