# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.SmartContract.VerifiedContractAddressesQuery do
  @moduledoc """
  Query functions for fetching verified smart-contract addresses.
  """

  import Ecto.Query

  alias Explorer.{Chain, SortingHelper}
  alias Explorer.Chain.{Address, SmartContract}
  alias Explorer.Chain.Cache.BackgroundMigrations
  alias Explorer.Helper, as: ExplorerHelper

  @doc """
  Returns verified contract addresses with optional filtering, search, sorting,
  pagination, and association preloads.

  The smart contracts are loaded without the source code, the ABI and other large
  fields, see `SmartContract.association_without_large_fields/0`.

  Without `:sorting` the list is ordered by smart contract `id` descending.

  With `:sorting` it is ordered by the given `addresses` columns, and narrowed
  to `addresses.verified = true` so that it is read from the partial indexes
  on verified addresses (`(transactions_count DESC NULLS LAST, hash ASC)` and
  `(fetched_coin_balance DESC NULLS LAST, hash ASC)`) rather than sorted from
  the whole join. The address hash is the tiebreaker, and its direction
  follows the direction of the sorting: descending order reads those indexes
  forwards, ascending order reads them backwards, which yields the hashes in
  descending order.

  The `verified` flag is relied on only once every smart contract address is
  known to carry it, see `verified_flag_reliable?/0`.
  """
  @spec list(keyword()) :: [Address.t()]
  def list(options \\ []) do
    necessity_by_association = Keyword.get(options, :necessity_by_association, %{})
    paging_options = Keyword.get(options, :paging_options, Chain.default_paging_options())
    sorting = Keyword.get(options, :sorting)

    {sorting_options, default_sorting_options, verified_only?} =
      case sorting do
        nil ->
          {[], [{:desc, :id, :smart_contract}], false}

        sorting_options ->
          {sorting_options, [{hash_tiebreaker_order(sorting_options), :hash}], verified_flag_reliable?()}
      end

    options
    |> verified_addresses_query_by_join(verified_only?)
    |> ExplorerHelper.maybe_hide_scam_addresses_with_select(:hash, options)
    |> SortingHelper.apply_sorting(sorting_options, default_sorting_options)
    |> SortingHelper.page_with_sorting(paging_options, sorting_options, default_sorting_options)
    |> Chain.join_associations(necessity_by_association)
    |> Chain.select_repo(options).all()
  end

  # A backward scan of an index on `(column DESC NULLS LAST, hash ASC)` returns
  # `column ASC NULLS FIRST, hash DESC`.
  @spec hash_tiebreaker_order(SortingHelper.sorting_params()) :: :asc | :desc
  defp hash_tiebreaker_order([{:asc_nulls_first, _column} | _]), do: :desc
  defp hash_tiebreaker_order(_sorting_options), do: :asc

  # `addresses.verified` is set in the transaction which inserts the smart
  # contract, but the rows written before that need
  # `Explorer.Migrator.SanitizeVerifiedAddresses`. Until it is known that
  # nothing is left to sanitize, the list is built from the join alone, so that
  # it holds the same contracts whatever the sorting is.
  @spec verified_flag_reliable?() :: boolean()
  defp verified_flag_reliable? do
    BackgroundMigrations.get_sanitize_verified_addresses_finished() == true
  end

  @spec verified_addresses_query_by_join(keyword(), boolean()) :: Ecto.Query.t()
  defp verified_addresses_query_by_join(options, verified_only?) do
    filter = Keyword.get(options, :filter)
    search_string = Keyword.get(options, :search)

    addresses_query =
      from(
        address in Address,
        join: contract in SmartContract,
        as: :smart_contract,
        on: address.hash == contract.address_hash,
        preload: ^[SmartContract.association_without_large_fields()]
      )

    addresses_query
    |> filter_verified_addresses(verified_only?)
    |> filter_contracts(filter)
    |> search_contracts(search_string)
  end

  @spec filter_verified_addresses(Ecto.Query.t(), boolean()) :: Ecto.Query.t()
  defp filter_verified_addresses(query, false), do: query

  defp filter_verified_addresses(query, true) do
    where(query, [address], address.verified == true)
  end

  @spec search_contracts(Ecto.Query.t(), String.t() | nil) :: Ecto.Query.t()
  defp search_contracts(query, nil), do: query

  defp search_contracts(query, search_string) do
    search_pattern = escape_search_pattern(search_string)

    from([_address, contract] in query,
      where:
        fragment("? ILIKE ? ESCAPE '\\'", contract.name, ^search_pattern) or
          fragment(
            "? ILIKE ? ESCAPE '\\'",
            fragment("'0x' || encode(?, 'hex')", contract.address_hash),
            ^search_pattern
          )
    )
  end

  @spec escape_search_pattern(String.t()) :: String.t()
  defp escape_search_pattern(search_string) do
    escaped_search_string =
      search_string
      |> String.replace("\\", "\\\\")
      |> String.replace("%", "\\%")
      |> String.replace("_", "\\_")

    "%#{escaped_search_string}%"
  end

  @spec filter_contracts(Ecto.Query.t(), atom() | nil) :: Ecto.Query.t()
  defp filter_contracts(query, nil), do: query

  defp filter_contracts(query, language) do
    query |> where([_address, contract], contract.language == ^language)
  end
end
