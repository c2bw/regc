defmodule Regc.Oci.OptionsTest do
  use ExUnit.Case, async: true

  alias Regc.Oci.{Error, Options, Reference}

  test "rejects a non-boolean allow_insecure option without raising" do
    assert {:error,
            %Error{
              stage: :reference,
              code: :invalid_reference,
              message: "allow_insecure must be a boolean"
            }} =
             Reference.parse("http://registry.example.com/team/app:latest",
               allow_insecure: "false"
             )
  end

  test "rejects malformed option containers without raising" do
    for opts <- [nil, %{}, [:not_a_keyword]] do
      assert {:error,
              %Error{
                stage: :reference,
                code: :invalid_reference,
                message: "options must be a keyword list"
              }} =
               Regc.check_image(
                 "registry.example.com/team/app:latest",
                 opts
               )
    end
  end

  test "normalizes client options before reference parsing" do
    assert {:error,
            %Error{
              stage: :reference,
              code: :invalid_reference,
              message: "allow_insecure must be a boolean"
            }} =
             Regc.check_image("http://registry.example.com/team/app:latest",
               allow_insecure: "false"
             )
  end

  test "separates effective defaults from explicitly configured values" do
    assert {:ok, options} = Options.parse(timeout: 250)
    assert options.timeout == 250
    assert options.connect_timeout == 5_000
  end

  test "rejects unknown options instead of silently using defaults" do
    assert {:error, {:invalid_option, :typo_timeout}} =
             Options.parse(typo_timeout: 250)

    assert {:error,
            %Error{
              stage: :manifest_fetch,
              code: :invalid_option,
              message: "typo_timeout is invalid"
            }} =
             Regc.check_image(
               "registry.example.com/team/app:latest",
               typo_timeout: 250
             )
  end

  test "accepts explicit nil extension options and validates transport options" do
    assert {:ok, %Options{resolver: nil, transport: nil}} =
             Options.parse(resolver: nil, transport: nil)

    assert {:error, {:invalid_option, :transport_options}} =
             Options.parse(transport_options: [:not_a_keyword])
  end

  test "validates directly constructed option structs" do
    assert {:error, {:invalid_option, :timeout}} =
             Options.parse(%Options{timeout: -1})

    assert {:error, {:invalid_option, :resolver}} =
             Options.validate(%Options{resolver: :invalid})
  end
end
