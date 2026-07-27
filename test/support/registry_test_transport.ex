defmodule Regc.RegistryTestTransport do
  @moduledoc false

  alias Regc.Oci.Transport.Response
  alias Regc.TestTransport

  @spec image(binary(), binary(), keyword()) :: (Regc.Oci.Transport.Request.t() -> term())
  def image(manifest_body, config_body, opts \\ [])
      when is_binary(manifest_body) and is_binary(config_body) do
    manifest_headers = Keyword.get(opts, :manifest_headers, %{})
    config_headers = Keyword.get(opts, :config_headers, %{})

    TestTransport.routing([
      {"/manifests/", response(manifest_body, headers: manifest_headers)},
      {"/blobs/", response(config_body, headers: config_headers)}
    ])
  end

  @spec response(binary(), keyword()) :: {:ok, Response.t()}
  def response(body, opts \\ []) when is_binary(body) do
    {:ok,
     %Response{
       status: Keyword.get(opts, :status, 200),
       headers: Keyword.get(opts, :headers, %{}),
       body: body
     }}
  end

  @spec manifest_graph(binary(), %{String.t() => binary()}) ::
          (Regc.Oci.Transport.Request.t() -> term())
  def manifest_graph(root_body, bodies) when is_binary(root_body) and is_map(bodies) do
    fn request ->
      body =
        if String.ends_with?(request.url, "/manifests/latest") do
          root_body
        else
          Enum.find_value(bodies, fn {digest, body} ->
            if String.contains?(request.url, URI.encode_www_form(digest)), do: body
          end)
        end

      response(body)
    end
  end
end
