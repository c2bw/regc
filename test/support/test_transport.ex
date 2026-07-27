defmodule Regc.TestTransport do
  @moduledoc false

  def returning(result), do: fn _request -> result end

  def routing(routes) when is_list(routes) do
    fn request ->
      Enum.find_value(routes, {:error, :unexpected_request}, fn {matcher, response} ->
        if matches?(matcher, request) do
          resolve(response, request)
        end
      end)
    end
  end

  defp matches?(matcher, request) when is_function(matcher, 1), do: matcher.(request)

  defp matches?(matcher, request) when is_binary(matcher),
    do: String.contains?(request.url, matcher)

  defp matches?(%Regex{} = matcher, request), do: Regex.match?(matcher, request.url)

  defp resolve(response, request) when is_function(response, 1), do: response.(request)
  defp resolve(response, _request), do: response
end

defmodule Regc.ModuleTestTransport do
  @moduledoc false

  @behaviour Regc.Oci.Transport

  alias Regc.Oci.Options
  alias Regc.Oci.Transport.Response

  @impl Regc.Oci.Transport
  def request(request, %Options{} = options) do
    test_process = Keyword.fetch!(options.transport_options, :test_process)
    send(test_process, {:module_transport, request, options.timeout})
    {:ok, %Response{status: 200, headers: %{}, body: "ok"}}
  end
end
