# SPDX-License-Identifier: LicenseRef-Blockscout
NimbleCSV.define(Explorer.Chain.CsvExport.Dumper,
  separator: ",",
  escape: "\"",
  line_separator: "\r\n",
  # On top of the RFC 4180 set, a lone carriage return is quoted as well:
  # spreadsheet applications read it as a record break, which would let a cell
  # value start a new row.
  reserved: ["\"", ",", "\r\n", "\n", "\r"],
  moduledoc: """
  RFC 4180 CSV dumper of the CSV exports.

  Differs from `NimbleCSV.RFC4180` only in quoting the cells that contain a
  lone carriage return. Use it through
  `Explorer.Chain.CsvExport.Helper.dump_to_stream/1`, which also neutralizes
  spreadsheet formulas.
  """
)
