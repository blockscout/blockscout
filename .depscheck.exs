# Configuration for `mix depscheck` (dependency license compatibility check).
#
# Blockscout is distributed under the source-available Blockscout Software
# Licence (see LICENSE and `package/0` in mix.exs). depscheck does not know this
# license and treats unknown project licenses as compatible with everything,
# so the project license is pinned to "Proprietary" here: only permissive
# dependency licenses are accepted, and copyleft or unlicensed ones fail the check.
%{
  project_license: "Proprietary",
  # ex_keccak declares "Apache License 2.0", which depscheck does not map to
  # Apache-2.0 and reports as unlicensed code.
  #
  # open_api_spex is MPL-2.0 (weak, file-level copyleft). It is used unmodified
  # as a library, so its terms only apply to changes made to its own files.
  ignored_packages: ["ex_keccak", "open_api_spex"]
}
