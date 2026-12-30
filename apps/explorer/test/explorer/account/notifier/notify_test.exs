# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Account.Notifier.NotifyTest do
  # use ExUnit.Case
  use Explorer.DataCase

  import Explorer.Factory

  alias Explorer.Account.Notifier.Notify
  alias Explorer.Account.{WatchlistAddress, WatchlistNotification}
  alias Explorer.Chain
  alias Explorer.Chain.{TokenTransfer, Transaction, Wei}
  alias Explorer.Repo

  setup do
    Application.put_env(:explorer, Explorer.Account,
      sendgrid: [
        sender: "noreply@blockscout.com",
        template: "d-666"
      ]
    )

    Application.put_env(:explorer, Explorer.Mailer,
      adapter: Bamboo.SendGridAdapter,
      api_key: "SENDGRID_API_KEY"
    )

    Application.put_env(
      :ueberauth,
      Ueberauth,
      providers: [
        auth0: {
          Ueberauth.Strategy.Auth0,
          [callback_url: "callback.url"]
        }
      ],
      logout_url: "logout.url"
    )
  end

  describe "notify" do
    test "when address not in any watchlist" do
      transaction = with_block(insert(:transaction))

      notify = Notify.call([transaction])

      wn =
        WatchlistNotification
        |> first()
        |> Repo.account_repo().one()

      assert notify == [[:ok]]

      assert wn == nil
    end

    test "when address appears in watchlist" do
      wa =
        %WatchlistAddress{address_hash: address_hash} =
        build(:account_watchlist_address, watch_coin_input: true)
        |> Repo.account_repo().insert!()

      _watchlist_address = Repo.preload(wa, watchlist: :identity)

      transaction =
        %Transaction{
          from_address: _from_address,
          to_address: _to_address,
          block_number: _block_number,
          hash: _transaction_hash
        } = with_block(insert(:transaction, to_address: %Chain.Address{hash: address_hash}))

      {_, fee} = Transaction.fee(transaction, :gwei)
      amount = Wei.to(transaction.value, :ether)
      notify = Notify.call([transaction])

      wn =
        WatchlistNotification
        |> first()
        |> Repo.account_repo().one()

      assert notify == [[:ok]]

      assert wn.amount == amount
      assert wn.direction == "incoming"
      assert wn.method == "transfer"
      assert wn.subject == "Coin transaction"
      assert wn.transaction_fee == fee
      assert wn.type == "COIN"
    end

    test "missing token record doesn't prevent notifications about the whole batch" do
      watchlist_address =
        :account_watchlist_address
        |> build(watch_coin_input: true, watch_erc_20_input: true, notify_email: false)
        |> Repo.account_repo().insert!()

      address = insert(:address, hash: watchlist_address.address_hash)

      transaction_with_transfer = with_block(insert(:transaction))

      transfer =
        insert(:token_transfer,
          transaction: transaction_with_transfer,
          block: transaction_with_transfer.block,
          block_number: transaction_with_transfer.block_number,
          to_address: address
        )

      {:ok, token} = Chain.token_from_address_hash(transfer.token_contract_address_hash)
      Repo.delete!(token)

      coin_transaction = with_block(insert(:transaction, to_address: address))

      Notify.call([transaction_with_transfer, coin_transaction])

      notifications = WatchlistNotification |> order_by(:id) |> Repo.account_repo().all()

      assert Enum.map(notifications, &{&1.transaction_hash, &1.type, &1.name}) == [
               {transaction_with_transfer.hash, "ERC-20", "Unknown"},
               {coin_transaction.hash, "COIN", "ETH"}
             ]
    end

    test "ignore new notification when limit is reached" do
      old_envs = Application.get_env(:explorer, Explorer.Account)

      Application.put_env(:explorer, Explorer.Account, Keyword.put(old_envs, :notifications_limit_for_30_days, 1))

      wa =
        %WatchlistAddress{address_hash: address_hash} =
        build(:account_watchlist_address, watch_coin_input: true)
        |> Repo.account_repo().insert!()

      _watchlist_address = Repo.preload(wa, watchlist: :identity)

      transaction =
        %Transaction{
          from_address: _from_address,
          to_address: _to_address,
          block_number: _block_number,
          hash: _transaction_hash
        } = with_block(insert(:transaction, to_address: %Chain.Address{hash: address_hash}))

      {_, fee} = Transaction.fee(transaction, :gwei)
      amount = Wei.to(transaction.value, :ether)
      notify = Notify.call([transaction])

      wn =
        WatchlistNotification
        |> first()
        |> Repo.account_repo().one()

      assert notify == [[:ok]]

      assert wn.amount == amount
      assert wn.direction == "incoming"
      assert wn.method == "transfer"
      assert wn.subject == "Coin transaction"
      assert wn.transaction_fee == fee
      assert wn.type == "COIN"
      address = Repo.get(Chain.Address, address_hash)

      transaction =
        %Transaction{
          from_address: _from_address,
          to_address: _to_address,
          block_number: _block_number,
          hash: _transaction_hash
        } = with_block(insert(:transaction, to_address: address))

      Notify.call([transaction])

      WatchlistNotification
      |> first()
      |> Repo.account_repo().one!()

      Application.put_env(:explorer, Explorer.Account, old_envs)
    end

    test "ignore events older than 24 hrs" do
      wa =
        %WatchlistAddress{address_hash: address_hash} =
        build(:account_watchlist_address, watch_coin_input: true)
        |> Repo.account_repo().insert!()

      _watchlist_address = Repo.preload(wa, watchlist: :identity)

      transaction =
        %Transaction{
          from_address: _from_address,
          to_address: _to_address,
          block_number: _block_number,
          hash: _transaction_hash
        } =
        with_block(
          insert(:transaction, to_address: %Chain.Address{hash: address_hash}),
          insert(:block, timestamp: DateTime.add(DateTime.utc_now(), -25, :hour))
        )

      notify = Notify.call([transaction])

      assert WatchlistNotification
             |> Repo.account_repo().all() == []

      assert notify == [nil]
    end

    test "ERC-7984 transfers follow the ERC-20 watch flags and don't break the batch" do
      watchlist_address =
        :account_watchlist_address
        |> build(watch_coin_input: true, watch_erc_20_input: true, watch_erc_20_output: false, notify_email: false)
        |> Repo.account_repo().insert!()

      address = insert(:address, hash: watchlist_address.address_hash)
      token = insert(:token, type: "ERC-7984", name: "Confidential Token")

      [incoming_transaction, outgoing_transaction] =
        for attrs <- [[to_address: address], [from_address: address]] do
          transaction = with_block(insert(:transaction))

          insert(
            :token_transfer,
            [
              transaction: transaction,
              block: transaction.block,
              block_number: transaction.block_number,
              token_contract_address: token.contract_address,
              token_type: "ERC-7984",
              amount: nil
            ] ++ attrs
          )

          transaction
        end

      coin_transaction = with_block(insert(:transaction, to_address: address))

      Notify.call([incoming_transaction, outgoing_transaction, coin_transaction])

      notifications = WatchlistNotification |> order_by(:id) |> Repo.account_repo().all()

      assert Enum.map(notifications, &{&1.transaction_hash, &1.type, &1.direction, &1.name}) == [
               {incoming_transaction.hash, "ERC-7984", "incoming", "Confidential Token"},
               {coin_transaction.hash, "COIN", "incoming", Explorer.coin_name()}
             ]
    end

    test "notifies once about each ERC-7984 token transferred between the same addresses in one transaction" do
      watchlist_address =
        :account_watchlist_address
        |> build(watch_erc_20_input: true, notify_email: false)
        |> Repo.account_repo().insert!()

      from_address = insert(:address)
      to_address = insert(:address, hash: watchlist_address.address_hash)
      transaction = with_block(insert(:transaction))

      for name <- ["Token A", "Token B"] do
        token = insert(:token, type: "ERC-7984", name: name)

        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          from_address: from_address,
          to_address: to_address,
          token_contract_address: token.contract_address,
          token_type: "ERC-7984",
          amount: nil
        )
      end

      Notify.call([transaction])

      # the transaction is imported again after a reorg, log indexes in the new block are different
      Repo.update_all(TokenTransfer, inc: [log_index: 1000])
      Notify.call([transaction])

      notifications = WatchlistNotification |> Repo.account_repo().all()

      assert notifications |> Enum.map(& &1.name) |> Enum.sort() == ["Token A", "Token B"]
    end
  end
end
