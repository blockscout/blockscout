# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScout.Mixfile do
  use Mix.Project

  # Functions

  def project do
    [
      # app: :block_scout,
      # aliases: aliases(config_env()),
      aliases: [depscheck: ["depscheck", &depscheck_strict/1]],
      version: "12.2.0",
      apps_path: "apps",
      deps: deps(),
      dialyzer: dialyzer(),
      elixir: "~> 1.19",
      package: package(),
      # start_permanent: config_env() == :prod,
      releases: [
        blockscout: [
          applications: [
            block_scout_web: :permanent,
            ethereum_jsonrpc: :permanent,
            explorer: :permanent,
            indexer: :permanent,
            utils: :permanent,
            nft_media_handler: :permanent
          ],
          steps: [:assemble, &copy_prod_runtime_config/1],
          validate_compile_env: false
        ]
      ]
    ]
  end

  def cli do
    [preferred_envs: [credo: :test, dialyzer: :test]]
  end

  ## Private Functions

  defp copy_prod_runtime_config(%Mix.Release{path: path} = release) do
    File.mkdir_p!(Path.join([path, "config", "runtime"]))

    File.cp!(
      Path.join(["config", "runtime", "prod.exs"]),
      Path.join([path, "config", "runtime", "prod.exs"])
    )

    File.mkdir_p!(Path.join([path, "apps", "explorer", "config", "prod"]))

    File.cp_r!(
      Path.join(["apps", "explorer", "config", "prod"]),
      Path.join([path, "apps", "explorer", "config", "prod"])
    )

    File.mkdir_p!(Path.join([path, "apps", "indexer", "config", "prod"]))

    File.cp_r!(
      Path.join(["apps", "indexer", "config", "prod"]),
      Path.join([path, "apps", "indexer", "config", "prod"])
    )

    release
  end

  defp dialyzer() do
    [
      plt_add_deps: :app_tree,
      plt_add_apps: ~w(credo ex_unit mix wallaby)a,
      ignore_warnings: ".dialyzer_ignore.exs",
      plt_core_path: "priv/plts",
      plt_file: {:no_warn, "priv/plts/dialyzer.plt"}
    ]
  end

  # Stricter pass run after `mix depscheck`, which accepts proprietary-licensed
  # dependencies in a proprietary project and silently skips dependencies without
  # `hex_metadata.config` (git deps). Every locked dependency that is not in
  # `ignored_packages` must have a license, from Hex metadata or from
  # `reviewed_licenses` in .depscheck.exs, and no license may be proprietary.
  defp depscheck_strict(_args) do
    {config, _binding} = Code.eval_file(".depscheck.exs")
    {lock, _binding} = "mix.lock" |> File.read!() |> Code.string_to_quoted!(emit_warnings: false) |> Code.eval_quoted()
    ignored = Map.get(config, :ignored_packages, [])
    reviewed = Map.get(config, :reviewed_licenses, %{})

    violations =
      lock
      |> Map.keys()
      |> Enum.map(&to_string/1)
      |> Enum.reject(&(&1 in ignored))
      |> Enum.sort()
      |> Enum.flat_map(&dependency_license_violations(&1, reviewed, config.project_license))

    if violations != [] do
      Mix.raise("Dependency license violations:\n" <> Enum.map_join(violations, "\n", &"  * #{&1}"))
    end

    Mix.shell().info("All locked dependencies have a reviewed, non-proprietary license")
  end

  defp dependency_license_violations(dep, reviewed, project_license) do
    licenses =
      case Depscheck.LicenseDetector.get_dependency_license(dep) do
        {:ok, [_ | _] = licenses} -> licenses
        _no_metadata -> Map.get(reviewed, dep)
      end

    case licenses do
      [_ | _] ->
        Enum.flat_map(licenses, &license_violation(dep, &1, project_license))

      _missing ->
        ["#{dep}: no readable license metadata, review it and add it to reviewed_licenses in .depscheck.exs"]
    end
  end

  defp license_violation(dep, license, project_license) do
    if Depscheck.LicenseKnowledge.get_category(license) == :proprietary do
      ["#{dep} (#{license}): proprietary license"]
    else
      case Depscheck.Compatibility.check_compatibility(project_license, license) do
        :compatible -> []
        {:incompatible, reason} -> ["#{dep} (#{license}): #{reason}"]
      end
    end
  end

  # defp aliases(env) do
  #   [
  #     # to match behavior of `mix test` in `apps/indexer`, which needs to not start applications for `indexer` to
  #     # prevent its supervision tree from starting, which is undesirable in test
  #     test: "test --no-start"
  #   ] ++ env_aliases(env)
  # end

  # defp env_aliases(:dev) do
  #   []
  # end

  # defp env_aliases(_env) do
  #   [
  #     compile: "compile --warnings-as-errors"
  #   ]
  # end

  # Dependencies can be Hex packages:
  #
  #   {:mydep, "~> 0.3.0"}
  #
  # Or git/path repositories:
  #
  #   {:mydep, git: "https://github.com/elixir-lang/mydep.git", tag: "0.1.0"}
  #
  # Type "mix help deps" for more examples and options.
  #
  # Dependencies listed here are available only for this project
  # and cannot be accessed from applications inside the apps folder
  defp deps do
    [
      {:depscheck, "~> 1.0.11", only: [:dev, :test], runtime: false},
      {:ex_abi, "~> 0.8.5"},
      {:prometheus_ex, "~> 5.1.0", override: true},
      {:absinthe_plug, git: "https://github.com/blockscout/absinthe_plug.git", tag: "1.5.8", override: true},
      {:tesla, "~> 1.23.0"},
      {:mint, "~> 1.11.0"},
      # `mock` pins `meck ~> 0.9.2`, which fails to compile on OTP 29 (bare `catch`
      # deprecation + `warnings_as_errors`). meck 1.x keeps the same API.
      {:meck, "~> 1.2", override: true, only: [:test], runtime: false},
      # Documentation
      {:ex_doc, "~> 0.40.1", only: :dev, runtime: false}
    ]
  end

  defp package do
    [
      maintainers: ["Blockscout"],
      licenses: ["Blockscout Software Licence"],
      links: %{"GitHub" => "https://github.com/blockscout/blockscout"}
    ]
  end
end
