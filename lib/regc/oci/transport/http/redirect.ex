defmodule Regc.Oci.Transport.Http.Redirect do
  @moduledoc false

  alias Regc.Oci.Options
  alias Regc.Oci.Transport.{Address, Request, Response}
  alias Regc.Oci.Transport.Http.{Origin, Redirect.TargetPolicy}

  @redirect_statuses [301, 302, 303, 307, 308]

  @type address_resolver :: (String.t() -> {:ok, [Address.address()]} | {:error, term()})
  @type decision ::
          {:ok, Response.t()}
          | {:redirect, Request.t(), [Address.address()], MapSet.t(String.t())}
          | {:error, term()}

  @spec evaluate(
          Response.t(),
          Request.t(),
          Options.t(),
          non_neg_integer(),
          MapSet.t(String.t()),
          Address.address(),
          address_resolver()
        ) :: decision()
  def evaluate(
        %Response{status: status, headers: headers} = response,
        %Request{} = request,
        %Options{} = options,
        redirects_left,
        visited,
        source_address,
        resolve_addresses
      )
      when status in @redirect_statuses do
    case Map.get(headers, "location") do
      nil ->
        {:ok, response}

      location when redirects_left == 0 ->
        {:error, {:too_many_redirects, %{location: location}}}

      location ->
        with {:ok, target_url, target_addresses} <-
               TargetPolicy.resolve(
                 request.url,
                 location,
                 options,
                 source_address,
                 resolve_addresses
               ),
             :ok <- reject_loop(target_url, visited) do
          redirected_request = %{
            request
            | url: target_url,
              headers: Origin.redirect_headers(request.headers, request.url, target_url)
          }

          {:redirect, redirected_request, target_addresses, MapSet.put(visited, target_url)}
        end
    end
  end

  def evaluate(
        %Response{} = response,
        %Request{},
        %Options{},
        _redirects_left,
        _visited,
        _source_address,
        _resolve_addresses
      ),
      do: {:ok, response}

  defp reject_loop(target_url, visited) do
    if MapSet.member?(visited, target_url),
      do: {:error, {:redirect_loop, target_url}},
      else: :ok
  end
end
