# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Address.Activity do
  @moduledoc """
  Builds the activity feed of an address, newest first. The feed consists of:

    * transactions sent by the address (`:transaction`);
    * successful transactions with a positive native coin value received by the
      address (`:coin_transfer`);
    * token transfers from or to the address (`:token_transfer`);
    * successful internal transactions of successful transactions with a
      positive native coin value from or to the address (`:internal_transaction`).

  Failed sent transactions are returned, as they cost the address a fee.

  Token transfers and internal transactions of a transaction sent by the
  address are not returned separately: the transaction already covers them.

  Items are ordered by `(block_number, transaction_index)` descending. Within one
  transaction, the transaction itself goes first, then its token transfers by
  `log_index` descending, then its internal transactions by `index` descending.
  An ERC-1155 batch transfer is returned as one item per token, in the batch
  order.
  """

  import Ecto.Query

  alias Explorer.{Chain, PagingOptions}
  alias Explorer.Chain.{Address, Hash, InternalTransaction, TokenTransfer, Transaction}
  alias Explorer.Chain.SmartContract.Proxy.MasterCopy
  alias Explorer.Helper, as: ExplorerHelper

  @default_statement_timeout :timer.seconds(5)

  @type item_type :: :transaction | :coin_transfer | :token_transfer | :internal_transaction

  @type item ::
          {:transaction | :coin_transfer, Transaction.t()}
          | {:token_transfer, TokenTransfer.t()}
          | {:internal_transaction, InternalTransaction.t()}

  @type paging_params :: %{
          required(:block_number) => non_neg_integer(),
          required(:transaction_index) => non_neg_integer(),
          optional(:log_index) => non_neg_integer(),
          optional(:index_in_batch) => non_neg_integer(),
          optional(:index) => non_neg_integer()
        }

  @doc """
  Checks whether the activity feed is available for the address: it is built
  only for EOAs, including the ones with an EIP-7702 delegation, and Safe
  accounts. Popular smart contracts get a lot of transactions and internal
  transactions without a native coin value, and the feed queries would scan all
  of them.
  """
  @spec available?(Address.t()) :: boolean()
  def available?(address) do
    not Address.smart_contract?(address) or Address.eoa_with_code?(address) or MasterCopy.safe_proxy?(address)
  end

  @doc """
  Returns up to `paging_options.page_size` activity items of the address.

  The paging key is a map with `:block_number`, `:transaction_index`,
  `:log_index`, `:index_in_batch` and `:index` keys built from
  `paging_params/1` of the last item of the previous page; the keys absent
  there are `nil`.

  Token transfers come with `:transaction` preloaded. Internal transactions
  come with `:transaction_hash`, `:block` and address hashes resolved, but
  without `:transaction`.

  The queries run in one transaction with the PostgreSQL `statement_timeout`
  set for it (the `:statement_timeout` option in milliseconds, 5 seconds by
  default), so the database aborts a query that scans too many rows instead of
  running it until the client timeout. Returns `{:error, :statement_timeout}`
  then.
  """
  @spec address_to_activity(Hash.Address.t(), [
          Chain.paging_options()
          | Chain.api?()
          | {:show_scam_tokens?, boolean() | nil}
          | {:statement_timeout, pos_integer()}
        ]) :: {:ok, [item()]} | {:error, :statement_timeout}
  def address_to_activity(address_hash, options \\ []) do
    repo = Chain.select_repo(options)
    statement_timeout = Keyword.get(options, :statement_timeout, @default_statement_timeout)

    repo.transaction(fn ->
      # `SET` doesn't accept bind parameters; `Integer.to_string/1` keeps the value an integer.
      repo.query!("SET LOCAL statement_timeout = #{Integer.to_string(statement_timeout)}")
      fetch_activity(address_hash, options, repo)
    end)
  rescue
    error in Postgrex.Error ->
      case error do
        %Postgrex.Error{postgres: %{code: :query_canceled}} -> {:error, :statement_timeout}
        _ -> reraise error, __STACKTRACE__
      end
  end

  defp fetch_activity(address_hash, options, repo) do
    paging_options = Keyword.get(options, :paging_options, PagingOptions.default_paging_options())

    transactions =
      Enum.sort_by(
        sent_transactions(address_hash, paging_options, repo) ++
          received_coin_transfers(address_hash, paging_options, repo),
        &sort_key/1,
        :desc
      )

    # Transfers older than the `page_size`-th transaction can't get on the page.
    # Bounding their queries by its block keeps them from scanning the transfers
    # of the address's own transactions, which the deduplication filters out.
    min_block_number = min_block_number(transactions, paging_options.page_size)

    [
      transactions,
      token_transfers(address_hash, :from, min_block_number, paging_options, options, repo),
      token_transfers(address_hash, :to, min_block_number, paging_options, options, repo),
      internal_transactions(address_hash, :from, min_block_number, paging_options, options, repo),
      internal_transactions(address_hash, :to, min_block_number, paging_options, options, repo)
    ]
    |> Enum.concat()
    # a transfer to self is returned by both the `from` and the `to` query
    |> Enum.uniq_by(&sort_key/1)
    |> Enum.sort_by(&sort_key/1, :desc)
    |> Enum.take(paging_options.page_size)
    |> batch_map([:internal_transaction], &resolve_internal_transactions(&1, options, repo))
  end

  @doc """
  Returns the paging params pointing right after the given activity item.
  """
  @spec paging_params(item()) :: paging_params()
  def paging_params({type, %Transaction{} = transaction}) when type in [:transaction, :coin_transfer] do
    %{block_number: transaction.block_number, transaction_index: transaction.index}
  end

  def paging_params({:token_transfer, token_transfer}) do
    params = %{
      block_number: token_transfer.block_number,
      transaction_index: token_transfer.transaction.index,
      log_index: token_transfer.log_index
    }

    case token_transfer.index_in_batch do
      nil -> params
      index_in_batch -> Map.put(params, :index_in_batch, index_in_batch)
    end
  end

  def paging_params({:internal_transaction, internal_transaction}) do
    %{
      block_number: internal_transaction.block_number,
      transaction_index: internal_transaction.transaction_index,
      index: internal_transaction.index
    }
  end

  @doc """
  Replaces the entities of the items of the given types with the result of a
  single `fun` call on all of them, keeping the order of the items.

  `fun` receives the entities in the items order and must return a list of the
  same length and order. It is not called when there are no such items.
  """
  @spec batch_map([{item_type(), any()}], [item_type()], ([any()] -> [any()])) :: [{item_type(), any()}]
  def batch_map(items, types, fun) do
    entities = for {type, entity} <- items, type in types, do: entity

    case entities do
      [] ->
        items

      _ ->
        {mapped_items, []} = Enum.map_reduce(items, fun.(entities), &replace_entity(&1, &2, types))
        mapped_items
    end
  end

  defp replace_entity({type, entity}, mapped_entities, types) do
    if type in types do
      [mapped_entity | rest] = mapped_entities
      {{type, mapped_entity}, rest}
    else
      {{type, entity}, mapped_entities}
    end
  end

  defp sent_transactions(address_hash, paging_options, repo) do
    Transaction
    |> where([transaction], transaction.from_address_hash == ^address_hash)
    |> transactions(:transaction, paging_options, repo)
  end

  defp received_coin_transfers(address_hash, paging_options, repo) do
    Transaction
    |> where(
      [transaction],
      transaction.to_address_hash == ^address_hash and transaction.from_address_hash != ^address_hash and
        transaction.value > ^0 and transaction.status == :ok
    )
    |> transactions(:coin_transfer, paging_options, repo)
  end

  defp transactions(query, type, paging_options, repo) do
    query
    |> where([transaction], transaction.block_consensus == true and not is_nil(transaction.block_number))
    |> page_transactions(paging_options)
    |> order_by([transaction], desc: transaction.block_number, desc: transaction.index)
    |> limit(^paging_options.page_size)
    |> repo.all()
    |> Enum.map(&{type, &1})
  end

  defp token_transfers(address_hash, direction, min_block_number, paging_options, options, repo) do
    TokenTransfer.only_consensus_transfers_query()
    |> TokenTransfer.filter_by_direction(direction, address_hash)
    |> join(:inner, [token_transfer], transaction in assoc(token_transfer, :transaction), as: :transaction)
    |> where([transaction: transaction], transaction.from_address_hash != ^address_hash)
    |> where_min_block_number(min_block_number)
    |> ExplorerHelper.maybe_hide_scam_addresses_for_token_transfers(options)
    |> page_token_transfers(paging_options)
    |> order_by([token_transfer], desc: token_transfer.block_number, desc: token_transfer.log_index)
    # one log more than the page size: the log of the batch the previous page
    # ended in is fetched again, and it may have no batch items left
    |> limit(^(paging_options.page_size + 1))
    |> preload([transaction: transaction], transaction: transaction)
    |> repo.all()
    |> Chain.flat_1155_batch_token_transfers()
    |> Enum.map(&{:token_transfer, &1})
    |> drop_returned_batch_items(paging_options)
  end

  defp drop_returned_batch_items(
         token_transfer_items,
         %PagingOptions{key: %{block_number: block_number, log_index: log_index, index_in_batch: index_in_batch}}
       )
       when not is_nil(log_index) and not is_nil(index_in_batch) do
    Enum.reject(token_transfer_items, fn {:token_transfer, token_transfer} ->
      token_transfer.block_number == block_number and token_transfer.log_index == log_index and
        token_transfer.index_in_batch <= index_in_batch
    end)
  end

  defp drop_returned_batch_items(token_transfer_items, _paging_options), do: token_transfer_items

  defp internal_transactions(address_hash, direction, min_block_number, paging_options, options, repo) do
    InternalTransaction
    |> InternalTransaction.where_nonpending_operation()
    |> InternalTransaction.where_address_fields_match(address_hash, direction, options)
    |> InternalTransaction.where_is_different_from_parent_transaction()
    |> where([internal_transaction], internal_transaction.value > ^0 and is_nil(internal_transaction.error_id))
    |> InternalTransaction.join_transaction_query()
    # a failed transaction reverts its internal transactions, even the ones without an error
    |> where(
      [transaction: transaction],
      transaction.from_address_hash != ^address_hash and transaction.status == :ok
    )
    |> select_merge([transaction: transaction], %{transaction_hash: transaction.hash})
    |> where_min_block_number(min_block_number)
    |> page_internal_transactions(paging_options)
    |> order_by([internal_transaction],
      desc: internal_transaction.block_number,
      desc: internal_transaction.transaction_index,
      desc: internal_transaction.index
    )
    |> limit(^paging_options.page_size)
    |> repo.all()
    |> Enum.map(&{:internal_transaction, &1})
  end

  defp min_block_number(sorted_transactions, page_size) do
    case Enum.at(sorted_transactions, page_size - 1) do
      nil -> nil
      {_type, transaction} -> transaction.block_number
    end
  end

  defp where_min_block_number(query, nil), do: query

  defp where_min_block_number(query, min_block_number) do
    where(query, [entity], entity.block_number >= ^min_block_number)
  end

  defp resolve_internal_transactions(internal_transactions, options, repo) do
    internal_transactions
    |> InternalTransaction.preload_addresses(options, repo)
    |> repo.preload(:block)
  end

  defp page_transactions(query, %PagingOptions{
         key: %{block_number: block_number, transaction_index: transaction_index}
       }) do
    where(
      query,
      [transaction],
      transaction.block_number < ^block_number or
        (transaction.block_number == ^block_number and transaction.index < ^transaction_index)
    )
  end

  defp page_transactions(query, _paging_options), do: query

  defp page_token_transfers(
         query,
         %PagingOptions{key: %{block_number: block_number, transaction_index: transaction_index} = key}
       ) do
    condition =
      dynamic(
        [token_transfer, transaction: transaction],
        token_transfer.block_number < ^block_number or
          (token_transfer.block_number == ^block_number and
             (transaction.index < ^transaction_index or
                (transaction.index == ^transaction_index and ^same_transaction_token_transfers_condition(key))))
      )

    where(query, ^condition)
  end

  defp page_token_transfers(query, _paging_options), do: query

  # the previous page ended on an internal transaction, which goes after the token transfers
  defp same_transaction_token_transfers_condition(%{index: index}) when not is_nil(index), do: dynamic(false)

  # the previous page ended inside an ERC-1155 batch: its log is fetched again,
  # and the returned batch items are dropped after flattening
  defp same_transaction_token_transfers_condition(%{log_index: log_index, index_in_batch: index_in_batch})
       when not is_nil(log_index) and not is_nil(index_in_batch),
       do: dynamic([token_transfer], token_transfer.log_index <= ^log_index)

  defp same_transaction_token_transfers_condition(%{log_index: log_index}) when not is_nil(log_index),
    do: dynamic([token_transfer], token_transfer.log_index < ^log_index)

  # the previous page ended on the transaction itself
  defp same_transaction_token_transfers_condition(_key), do: dynamic(true)

  defp page_internal_transactions(
         query,
         %PagingOptions{key: %{block_number: block_number, transaction_index: transaction_index} = key}
       ) do
    same_transaction_condition =
      case key do
        %{index: index} when not is_nil(index) ->
          dynamic([internal_transaction], internal_transaction.index < ^index)

        # the previous page ended on the transaction or on one of its token transfers
        _ ->
          dynamic(true)
      end

    condition =
      dynamic(
        [internal_transaction],
        internal_transaction.block_number < ^block_number or
          (internal_transaction.block_number == ^block_number and
             (internal_transaction.transaction_index < ^transaction_index or
                (internal_transaction.transaction_index == ^transaction_index and ^same_transaction_condition)))
      )

    where(query, ^condition)
  end

  defp page_internal_transactions(query, _paging_options), do: query

  # Keys are compared in descending order, so the negated `index_in_batch` keeps
  # the items of an ERC-1155 batch in the batch order.
  defp sort_key({type, %Transaction{} = transaction}) when type in [:transaction, :coin_transfer],
    do: {transaction.block_number, transaction.index, 2, 0, 0}

  defp sort_key({:token_transfer, token_transfer}),
    do:
      {token_transfer.block_number, token_transfer.transaction.index, 1, token_transfer.log_index,
       -(token_transfer.index_in_batch || 0)}

  defp sort_key({:internal_transaction, internal_transaction}),
    do: {internal_transaction.block_number, internal_transaction.transaction_index, 0, internal_transaction.index, 0}
end
