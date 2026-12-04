# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Utils.MixProject do
  use Mix.Project

  def project do
    [
      app: :utils,
      version: "12.1.0",
      build_path: "../../_build",
      # config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      package: package(),
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :tesla]
    ]
  end

  def cli do
    [preferred_envs: [credo: :test, dialyzer: :test]]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:bypass, "~> 2.1", only: :test},
      {:credo, "~> 1.5", only: [:test, :dev], runtime: false},
      {:dns, "~> 2.4"},
      {:httpoison, "~> 3.0"},
      {:inet_cidr, "~> 1.0"},
      {:mime, "~> 2.0"},
      {:tesla, "~> 1.23.0"}
    ]
  end

  defp elixirc_paths(:prod), do: ["lib/utils", "lib/*"]
  defp elixirc_paths(_), do: ["lib"]

  defp package do
    [
      maintainers: ["Blockscout"],
      licenses: ["Blockscout Software Licence"],
      links: %{"GitHub" => "https://github.com/blockscout/blockscout"}
    ]
  end
end
