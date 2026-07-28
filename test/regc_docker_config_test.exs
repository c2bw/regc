defmodule Regc.Credential.DockerConfigTest do
  use ExUnit.Case, async: true

  alias Regc.Credential
  alias Regc.Credential.DockerConfig

  test "loads Basic, identity-token, and registry-token credentials" do
    path = temporary_path()

    File.write!(
      path,
      JSON.encode!(%{
        "auths" => %{
          "https://index.docker.io/v1/" => %{
            "auth" => Base.encode64("docker-user:docker-password")
          },
          "registry.example" => %{"identitytoken" => "refresh-token"},
          "direct.example" => %{"registrytoken" => "registry-token"}
        }
      })
    )

    on_exit(fn -> File.rm(path) end)

    assert {:ok, credentials} = DockerConfig.load(path)

    assert %Credential{
             username: "docker-user",
             password: "docker-password"
           } = credentials["docker.io"]

    assert %Credential{refresh_token: "refresh-token"} = credentials["registry.example"]
    assert %Credential{registry_token: "registry-token"} = credentials["direct.example"]
  end

  test "returns structured errors without exposing credential values" do
    path = temporary_path()
    File.write!(path, JSON.encode!(%{"auths" => %{"registry.example" => %{"auth" => "!"}}}))
    on_exit(fn -> File.rm(path) end)

    assert {:error,
            %Regc.Error{
              stage: :credential_config,
              code: :invalid_config,
              details: %{host: "registry.example"}
            } = error} = DockerConfig.load(path)

    refute inspect(error) =~ "password"
  end

  defp temporary_path do
    Path.join(
      System.tmp_dir!(),
      "regc-docker-config-#{System.unique_integer([:positive, :monotonic])}.json"
    )
  end
end
