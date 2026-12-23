# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule EthereumJSONRPC.Anvil do
  @moduledoc """
  Ethereum JSONRPC methods that are only supported by [Anvil](https://book.getfoundry.sh/anvil/).
  """

  alias EthereumJSONRPC.Geth

  @behaviour EthereumJSONRPC.Variant

  @doc """
  Block reward contract beneficiary fetching is not supported currently for Anvil.

  To signal to the caller that fetching is not supported, `:ignore` is returned.
  """
  @impl EthereumJSONRPC.Variant
  def fetch_beneficiaries(_block_range, _json_rpc_named_arguments), do: :ignore

  @doc """
  Fetches the `t:Explorer.Chain.InternalTransaction.changeset/2` params.

  Anvil implements Geth-compatible `debug_traceTransaction` and `debug_traceBlockByNumber`
  methods, so the logic is shared with `EthereumJSONRPC.Geth.fetch_internal_transactions/2`.
  """
  @impl EthereumJSONRPC.Variant
  defdelegate fetch_internal_transactions(transactions_params, json_rpc_named_arguments), to: Geth

  @doc """
  Fetches the `t:Explorer.Chain.InternalTransaction.changeset/2` params by block.

  Shares the logic with `EthereumJSONRPC.Geth.fetch_block_internal_transactions/2`.
  """
  @impl EthereumJSONRPC.Variant
  defdelegate fetch_block_internal_transactions(block_range, json_rpc_named_arguments), to: Geth

  @doc """
  Pending transaction fetching is not supported currently for Anvil.

  To signal to the caller that fetching is not supported, `:ignore` is returned.
  """
  @impl EthereumJSONRPC.Variant
  def fetch_pending_transactions(_json_rpc_named_arguments), do: :ignore

  @doc """
  Fetches the first trace of a transaction.

  Shares the logic with `EthereumJSONRPC.Geth.fetch_first_trace/2`.
  """
  @impl EthereumJSONRPC.Variant
  defdelegate fetch_first_trace(transactions_params, json_rpc_named_arguments), to: Geth

  @doc """
  Fetches the raw traces of a transaction.

  Shares the logic with `EthereumJSONRPC.Geth.fetch_transaction_raw_traces/2`.
  """
  @impl EthereumJSONRPC.Variant
  defdelegate fetch_transaction_raw_traces(transaction_params, json_rpc_named_arguments), to: Geth
end
