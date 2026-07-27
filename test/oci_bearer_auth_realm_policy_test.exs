defmodule Regc.Oci.Registry.BearerAuth.RealmPolicyTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.Options
  alias Regc.Oci.Registry.BearerAuth.RealmPolicy
  alias Regc.Oci.Transport.{Request, Response}

  @public_source {93, 184, 216, 34}
  @public_target {142, 250, 74, 78}
  @private_target {10, 0, 0, 1}

  test "allows and pins a public external HTTPS authentication endpoint" do
    options = options_resolving(@public_target)

    assert {:ok, uri, [@public_target]} =
             RealmPolicy.validate(
               "HTTPS://auth.example.com/token",
               response(@public_source),
               request(),
               options
             )

    assert URI.to_string(uri) == "https://auth.example.com/token"
  end

  test "rejects a public registry challenge that resolves into private space" do
    options = options_resolving(@private_target)

    assert {:error, :unsafe_realm} =
             RealmPolicy.validate(
               "https://auth.example.com/token",
               response(@public_source),
               request(),
               options
             )
  end

  test "preserves external authentication resolution failures" do
    resolver = fn _host, _family -> {:error, :timeout} end
    {:ok, options} = Options.parse(resolver: resolver)

    assert {:error,
            {:transport,
             {:dns_error,
              %{
                host: "auth.example.com",
                reasons: [:timeout, :timeout]
              }} = reason}} =
             RealmPolicy.validate(
               "https://auth.example.com/token",
               response(@public_source),
               request(),
               options
             )

    assert Regc.Oci.Transport.retryable_error?(reason)
  end

  test "pins the serving address for same-origin authentication" do
    options = options_resolving(@private_target)

    assert {:ok, _uri, [@public_source]} =
             RealmPolicy.validate(
               "https://registry.example.com/token",
               response(@public_source),
               request(),
               options
             )
  end

  defp request do
    %Request{
      method: :get,
      url: "https://registry.example.com/v2/team/app/manifests/latest"
    }
  end

  defp response(source_address) do
    %Response{
      status: 401,
      headers: %{},
      body: "",
      request_url: "https://registry.example.com/v2/team/app/manifests/latest",
      source_address: source_address
    }
  end

  defp options_resolving(address) do
    resolver = fn _host, family ->
      case family do
        :inet -> {:ok, [address]}
        :inet6 -> {:error, :nxdomain}
      end
    end

    {:ok, options} = Options.parse(resolver: resolver)
    options
  end
end
