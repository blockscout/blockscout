# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Cldr do
  @moduledoc """
  Cldr global configuration.
  """

  use Cldr,
    default_locale: "en",
    locales: ["en"],
    gettext: BlockScoutWeb.Gettext,
    generate_docs: false,
    precompile_number_formats: ["#,###", "#,##0.##################", "#.#%", "#,##0", "#,##0.00", "#,##0.000000"],
    providers: [Cldr.Number, Cldr.Unit]
end
