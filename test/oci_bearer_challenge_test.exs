defmodule Regc.Oci.Registry.BearerChallengeTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.Registry.BearerChallenge

  test "finds Bearer among multiple challenges and parses RFC whitespace and tokens" do
    header =
      ~s(Basic realm="legacy", Bearer realm = "https://auth.example.com/token?audience=a,b", service=registry.example.com)

    assert {:ok,
            %{
              realm: "https://auth.example.com/token?audience=a,b",
              service: "registry.example.com"
            }} = BearerChallenge.parse(header)
  end

  test "decodes quoted pairs in parameter values" do
    assert {:ok,
            %{
              realm: "https://auth.example.com/token?label=\"pull\"",
              service: nil
            }} =
             BearerChallenge.parse(
               ~S(Bearer realm="https://auth.example.com/token?label=\"pull\"")
             )
  end

  test "rejects missing, duplicate, and malformed realm parameters" do
    for header <- [
          ~s(Basic realm="legacy"),
          ~s(Bearer service="registry.example.com"),
          ~s(Bearer realm="https://one.example/token",realm="https://two.example/token"),
          ~s(Bearer realm="https://auth.example.com/token)
        ] do
      assert :error = BearerChallenge.parse(header)
    end
  end
end
