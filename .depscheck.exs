# Configuration for `mix depscheck` (dependency license compatibility check).
#
# Blockscout is distributed under the source-available Blockscout Software
# Licence (see LICENSE and `package/0` in mix.exs). depscheck does not know this
# license and treats unknown project licenses as compatible with everything,
# so the project license is pinned to "Proprietary" here: only permissive
# dependency licenses are accepted, and copyleft or unlicensed ones fail the check.
#
# The `depscheck` alias in mix.exs adds a stricter pass on top of the library:
# proprietary-licensed dependencies are rejected, and every locked dependency
# without Hex metadata must be listed in `reviewed_licenses`.
%{
  project_license: "Proprietary",
  # ex_keccak declares "Apache License 2.0", which depscheck does not map to
  # Apache-2.0 and reports as unlicensed code.
  #
  # open_api_spex is MPL-2.0 (weak, file-level copyleft). It is used unmodified
  # as a library, so its terms only apply to changes made to its own files.
  #
  # ex_eth_bls is a first-party Blockscout git dependency under the same
  # Blockscout Software Licence.
  ignored_packages: ["ex_keccak", "open_api_spex", "ex_eth_bls"],
  # Git dependencies have no hex_metadata.config. Licenses below were reviewed
  # from each repository's LICENSE file and mix.exs / app.src `licenses`.
  reviewed_licenses: %{
    "absinthe_plug" => ["MIT"],
    "briefly" => ["Apache-2.0"],
    "prometheus_process_collector" => ["MIT"],
    "siwe" => ["MIT", "Apache-2.0"]
  }
}
