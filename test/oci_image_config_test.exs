defmodule Regc.Oci.Image.ConfigTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.Error

  import Regc.TestFixtures

  test "rejects non-RFC3339 config and history timestamps" do
    for overrides <- [
          %{"created" => "yesterday"},
          %{"created" => "2024-01-01T12:34:60Z"},
          %{"created" => "2024-02-29T23:59:60Z"},
          %{"created" => "2017-06-30T23:59:60Z"},
          %{"history" => [%{"created" => "yesterday"}]}
        ] do
      graph = image_graph(overrides)

      assert {:error, %Error{stage: :config_decode, code: :invalid_config}} =
               Regc.inspect_image("registry.example.com/team/app:latest",
                 transport: graph.transport
               )
    end
  end

  test "accepts a leap second at the offset-equivalent end of a UTC month" do
    graph = image_graph(%{"created" => "2017-01-01T00:59:60+01:00"})

    assert {:ok, image} =
             Regc.inspect_image("registry.example.com/team/app:latest",
               transport: graph.transport
             )

    assert image.config.created == "2017-01-01T00:59:60+01:00"
  end

  test "accepts history independently of the rootfs diff ID count" do
    graph = image_graph(%{"history" => []})

    assert {:ok, image} =
             Regc.inspect_image("registry.example.com/team/app:latest",
               transport: graph.transport
             )

    assert image.config.history == []
    assert length(image.config.rootfs_diff_ids) == 2
  end

  test "rejects malformed config field types" do
    graph =
      image_graph(%{
        "config" => [],
        "history" => "bad",
        "rootfs" => %{"type" => "layers", "diff_ids" => [123]}
      })

    assert {:error, %Error{stage: :config_decode, code: :invalid_config}} =
             Regc.inspect_image("registry.example.com/team/app:latest",
               platform: "linux/amd64",
               transport: graph.transport
             )
  end

  test "rejects malformed OCI runtime config fields" do
    invalid_configs = [
      %{"User" => 1000},
      %{"ExposedPorts" => %{"8080/tcp" => nil}},
      %{"Env" => ["MIX_ENV=prod", 123]},
      %{"Entrypoint" => "/app/start"},
      %{"Cmd" => "--serve"},
      %{"Volumes" => %{"/data" => "writable"}},
      %{"WorkingDir" => []},
      %{"Labels" => %{"org.example.version" => 1}},
      %{"StopSignal" => false},
      %{"ArgsEscaped" => "true"}
    ]

    for invalid_config <- invalid_configs do
      graph = image_graph(%{"config" => invalid_config})

      assert {:error, %Error{stage: :config_decode, code: :invalid_config}} =
               Regc.inspect_image("registry.example.com/team/app:latest",
                 platform: "linux/amd64",
                 transport: graph.transport
               )
    end
  end
end
