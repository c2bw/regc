defmodule Regc.MixProject do
  use Mix.Project

  @version "0.0.3"
  @url "https://github.com/c2bw/regc"
  @description "An Elixir client for OCI and Docker registries. Inspect, copy, and modify container images and artifacts across registries and local OCI layouts with digest verification."

  def project do
    [
      app: :regc,
      version: @version,
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      test_coverage: [
        summary: [threshold: 80],
        ignore_modules: [
          Regc.HttpTestServer,
          Regc.ModuleTestTransport,
          Regc.RegistryTestTransport,
          Regc.TestFixtures,
          Regc.TestTransport
        ]
      ],
      package: package(),
      docs: docs(),
      description: @description,
      source_url: @url,
      homepage_url: @url
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:crypto, :public_key, :ssl]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:ex_doc, "~> 0.37.3", only: :dev, runtime: false}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp package do
    [
      name: "regc",
      source_url: @url,
      files: ["lib", "mix.exs", "mix.lock", "README.md", "LICENSE"],
      licenses: ["MIT"],
      links: %{"GitHub" => @url}
    ]
  end

  defp docs do
    [
      main: "readme",
      name: "Regc",
      canonical: "https://hexdocs.pm/regc",
      source_url: @url,
      extras: ["README.md", "LICENSE"]
    ]
  end
end
