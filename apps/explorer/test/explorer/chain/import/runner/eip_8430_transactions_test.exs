# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Import.Runner.EIP8430TransactionsTest do
  use Explorer.DataCase

  alias Ecto.Multi
  alias Explorer.Chain
  alias Explorer.Chain.{Data, EIP8430Transaction}
  alias Explorer.Chain.Import.Runner.EIP8430Transactions
  alias Explorer.Repo

  @payer "0xc4bb6341064b99ea7812777be8fd8fa8dfe50c7f"
  @sender "0x278161ba9f012b85eeb347bf3326988cfbeb3b7a"
  @sender_auth "0x0000000000000000000000000000000000000001f4646b5a9fcff6e29768f4d61a65b4479946e37a094a3116f5b76486ce466abf1a514af6b3ed852c8b30fcc82fb76a3e8bb6f9c92c2a77e7055c42bdbb8bdccc1b"
  @max_nonce_key Bitwise.bsl(1, 256) - 1

  describe "run/3" do
    test "inserts the fields of an EIP-8430 transaction" do
      transaction = insert(:transaction)

      assert {:ok, %{eip_8430_transactions: [inserted]}} = run([params(transaction.hash)])

      assert inserted.transaction_hash == transaction.hash
      assert inserted.has_named_sender == true
      assert inserted.payer_type == :named
      assert to_string(inserted.payer) == @payer
      assert to_string(inserted.sender_auth) == @sender_auth
      assert inserted.metadata == %Data{bytes: <<>>}
      assert inserted.account_changes == []
      assert to_string(inserted.resolved_payer_address_hash) == @payer
      assert inserted.committed_phases_count == 1
    end

    test "inserts one row if the changes list contains the same transaction twice" do
      transaction = insert(:transaction)

      assert {:ok, %{eip_8430_transactions: [inserted]}} =
               run([params(transaction.hash), params(transaction.hash)])

      assert inserted.transaction_hash == transaction.hash
      assert Repo.aggregate(EIP8430Transaction, :count) == 1
    end

    test "handles an empty changes list" do
      assert {:ok, %{eip_8430_transactions: []}} = run([])
    end

    test "replaces the data of a transaction that is imported again" do
      transaction = insert(:transaction)

      insert(:eip_8430_transaction,
        transaction: transaction,
        has_named_sender: true,
        nonce_key: 1,
        valid_before: 5,
        payer_type: :self,
        payer: nil,
        resolved_payer_address_hash: @sender,
        committed_phases_count: 1
      )

      changes = %{
        params(transaction.hash)
        | has_named_sender: false,
          nonce_key: 2,
          valid_before: 7,
          payer_type: :open,
          payer: "0x00",
          resolved_payer_address_hash: @payer,
          committed_phases_count: 2
      }

      assert {:ok, %{eip_8430_transactions: [updated]}} = run([changes])

      assert updated.has_named_sender == false
      assert Decimal.eq?(updated.nonce_key, 2)
      assert Decimal.eq?(updated.valid_before, 7)
      assert updated.payer_type == :open
      assert updated.payer == %Data{bytes: <<0>>}
      assert to_string(updated.resolved_payer_address_hash) == @payer
      assert updated.committed_phases_count == 2

      assert Repo.aggregate(EIP8430Transaction, :count) == 1
    end

    test "stores the maximum nonce key and a validity bound in milliseconds" do
      transaction = insert(:transaction)

      changes = %{params(transaction.hash) | nonce_key: @max_nonce_key, valid_before: 0x1A1C2CDE40D}

      assert {:ok, _} = run([changes])

      stored = Repo.get_by!(EIP8430Transaction, transaction_hash: transaction.hash)

      assert Decimal.eq?(stored.nonce_key, Decimal.new(@max_nonce_key))
      assert Decimal.eq?(stored.valid_before, 0x1A1C2CDE40D)
    end

    test "stores account changes with entries of different forms" do
      transaction = insert(:transaction)

      account_changes = [
        %{"type" => "0x1", "target" => "0x0000000000000000000000000000000000000001"},
        "0xd60194000000000000000000000000000000000000000001"
      ]

      assert {:ok, _} = run([%{params(transaction.hash) | account_changes: account_changes}])

      stored = Repo.get_by!(EIP8430Transaction, transaction_hash: transaction.hash)

      assert stored.account_changes == account_changes
    end

    test "stores the two forms of an absent payer" do
      first_transaction = insert(:transaction)
      second_transaction = insert(:transaction)

      assert {:ok, _} =
               run([
                 %{params(first_transaction.hash) | payer_type: :self, payer: nil},
                 %{params(second_transaction.hash) | payer_type: :self, payer: "0x"}
               ])

      assert Repo.get_by!(EIP8430Transaction, transaction_hash: first_transaction.hash).payer == nil

      assert Repo.get_by!(EIP8430Transaction, transaction_hash: second_transaction.hash).payer ==
               %Data{bytes: <<>>}
    end
  end

  describe "EIP8430Transaction.changeset/2" do
    test "accepts a row with an unknown payer type, with and without payer" do
      transaction_hash = transaction_hash()

      assert changeset(%{params(transaction_hash) | payer_type: :unknown, payer: "0x0102"}).valid?
      assert changeset(%{params(transaction_hash) | payer_type: :unknown, payer: nil}).valid?
    end

    test "rejects a row without a required value" do
      for field <- [:nonce_key, :valid_after, :valid_before, :resolved_payer_address_hash, :committed_phases_count] do
        changeset = changeset(%{params(transaction_hash()) | field => nil})

        refute changeset.valid?
        assert Keyword.has_key?(changeset.errors, field)
      end
    end

    test "rejects byte fields that are not a hex string of bytes" do
      for field <- [:metadata, :sender_auth, :payer_auth], value <- ["garbage", "0xzz", "0x123"] do
        changeset = changeset(%{params(transaction_hash()) | field => value})

        refute changeset.valid?
        assert Keyword.has_key?(changeset.errors, field)
      end
    end

    test "rejects a resolved payer that is not an address" do
      for value <- ["garbage", "0x", "0x00", "0x0102", "0xzz8161ba9f012b85eeb347bf3326988cfbeb3b7a"] do
        changeset = changeset(%{params(transaction_hash()) | resolved_payer_address_hash: value})

        refute changeset.valid?
        assert Keyword.has_key?(changeset.errors, :resolved_payer_address_hash)
      end
    end

    test "accepts a failed transaction without committed phases" do
      assert changeset(%{params(transaction_hash()) | committed_phases_count: 0}).valid?
    end

    test "accepts empty byte fields" do
      attrs = %{params(transaction_hash()) | metadata: "0x", payer_auth: "0x"}

      assert changeset(attrs).valid?
    end

    test "rejects a row with an absent or empty sender_auth" do
      for value <- [nil, "0x"] do
        changeset = changeset(%{params(transaction_hash()) | sender_auth: value})

        refute changeset.valid?
        assert Keyword.has_key?(changeset.errors, :sender_auth)
      end
    end
  end

  describe "EIP8430Transaction.pending_changeset/2" do
    test "accepts a row without the receipt values" do
      attrs = %{params(transaction_hash()) | resolved_payer_address_hash: nil, committed_phases_count: nil}

      changeset = EIP8430Transaction.pending_changeset(%EIP8430Transaction{}, attrs)

      assert changeset.valid?
      refute Map.has_key?(changeset.changes, :resolved_payer_address_hash)
      refute Map.has_key?(changeset.changes, :committed_phases_count)
    end

    test "rejects a row without a value that each transaction has" do
      for field <- [:nonce_key, :valid_after, :valid_before] do
        attrs = %{params(transaction_hash()) | field => nil}

        changeset = EIP8430Transaction.pending_changeset(%EIP8430Transaction{}, attrs)

        refute changeset.valid?
        assert Keyword.has_key?(changeset.errors, field)
      end
    end

    test "rejects a row with an absent or empty sender_auth" do
      for value <- [nil, "0x"] do
        attrs = %{
          params(transaction_hash())
          | resolved_payer_address_hash: nil,
            committed_phases_count: nil,
            sender_auth: value
        }

        changeset = EIP8430Transaction.pending_changeset(%EIP8430Transaction{}, attrs)

        refute changeset.valid?
        assert Keyword.has_key?(changeset.errors, :sender_auth)
      end
    end
  end

  describe "Chain.import/1" do
    test "imports the row of a pending transaction without the receipt values" do
      from_address = insert(:address)
      transaction_hash = to_string(transaction_hash())

      assert {:ok, %{eip_8430_transactions: [imported]}} =
               import_pending(from_address, pending_params(transaction_hash, 5))

      assert to_string(imported.transaction_hash) == transaction_hash
      assert Decimal.eq?(imported.nonce_key, 5)
      assert imported.resolved_payer_address_hash == nil
      assert imported.committed_phases_count == nil
    end

    test "does not replace the row of a mined transaction with the row of a pending transaction" do
      from_address = insert(:address)
      transaction_hash = to_string(transaction_hash())

      assert {:ok, %{eip_8430_transactions: [_]}} =
               Chain.import(%{
                 transactions: %{params: [transaction_params(from_address, transaction_hash)]},
                 eip_8430_transactions: %{params: [params(transaction_hash)]}
               })

      # The pending row has a different nonce key, so the test can tell the two rows apart.
      assert {:ok, %{eip_8430_transactions: []}} =
               import_pending(from_address, pending_params(transaction_hash, 5))

      assert [row] = Repo.all(EIP8430Transaction)
      assert Decimal.eq?(row.nonce_key, 0)
      assert to_string(row.resolved_payer_address_hash) == @payer
      assert row.committed_phases_count == 1
    end

    test "adds the receipt values to the row of a pending transaction in a block import" do
      from_address = insert(:address)
      transaction_hash = to_string(transaction_hash())

      assert {:ok, %{eip_8430_transactions: [pending]}} =
               import_pending(from_address, pending_params(transaction_hash, 0))

      assert pending.resolved_payer_address_hash == nil

      assert {:ok, %{eip_8430_transactions: [mined]}} =
               Chain.import(%{
                 transactions: %{params: [transaction_params(from_address, transaction_hash)]},
                 eip_8430_transactions: %{params: [params(transaction_hash)]}
               })

      assert to_string(mined.resolved_payer_address_hash) == @payer
      assert mined.committed_phases_count == 1
      assert Repo.aggregate(EIP8430Transaction, :count) == 1
    end

    test "imports a transaction and its EIP-8430 fields in one call" do
      from_address = insert(:address)
      transaction_hash = to_string(transaction_hash())

      assert {:ok, %{eip_8430_transactions: [imported]}} =
               Chain.import(%{
                 transactions: %{
                   params: [
                     %{
                       from_address_hash: to_string(from_address.hash),
                       gas: 0x1255C,
                       gas_price: 0x7744D640,
                       hash: transaction_hash,
                       input: "0x",
                       nonce: 0,
                       r: 0,
                       s: 0,
                       v: 0,
                       value: 0,
                       type: 0x79
                     }
                   ]
                 },
                 eip_8430_transactions: %{params: [params(transaction_hash)]}
               })

      assert to_string(imported.transaction_hash) == transaction_hash
      assert imported.payer_type == :named
      assert to_string(imported.resolved_payer_address_hash) == @payer
      assert imported.committed_phases_count == 1
    end

    test "does not import a block of data without the receipt values" do
      from_address = insert(:address)
      transaction_hash = to_string(transaction_hash())

      row = %{params(transaction_hash) | resolved_payer_address_hash: nil, committed_phases_count: nil}

      assert {:error, [%Ecto.Changeset{valid?: false} = changeset]} =
               Chain.import(%{
                 transactions: %{
                   params: [
                     %{
                       from_address_hash: to_string(from_address.hash),
                       gas: 0x1255C,
                       gas_price: 0x7744D640,
                       hash: transaction_hash,
                       input: "0x",
                       nonce: 0,
                       r: 0,
                       s: 0,
                       v: 0,
                       value: 0,
                       type: 0x79
                     }
                   ]
                 },
                 eip_8430_transactions: %{params: [row]}
               })

      assert Keyword.has_key?(changeset.errors, :resolved_payer_address_hash)
      assert Keyword.has_key?(changeset.errors, :committed_phases_count)
      assert Repo.aggregate(EIP8430Transaction, :count) == 0
    end

    test "does not import a block of data with a malformed byte field" do
      from_address = insert(:address)
      transaction_hash = to_string(transaction_hash())

      assert {:error, [%Ecto.Changeset{valid?: false}]} =
               Chain.import(%{
                 transactions: %{
                   params: [
                     %{
                       from_address_hash: to_string(from_address.hash),
                       gas: 0x1255C,
                       gas_price: 0x7744D640,
                       hash: transaction_hash,
                       input: "0x",
                       nonce: 0,
                       r: 0,
                       s: 0,
                       v: 0,
                       value: 0,
                       type: 0x79
                     }
                   ]
                 },
                 eip_8430_transactions: %{params: [%{params(transaction_hash) | sender_auth: "garbage"}]}
               })

      assert Repo.aggregate(EIP8430Transaction, :count) == 0
    end
  end

  defp run(changes_list) do
    timestamp = DateTime.utc_now()
    options = %{timestamps: %{inserted_at: timestamp, updated_at: timestamp}}

    Multi.new()
    |> EIP8430Transactions.run(Enum.map(changes_list, &cast_changes/1), options)
    |> Repo.transaction()
  end

  describe "clear_receipt_values/3" do
    test "sets the receipt values to NULL only in the rows of the given transactions" do
      cleared = insert(:eip_8430_transaction, nonce_key: 5, committed_phases_count: 2)
      other = insert(:eip_8430_transaction, committed_phases_count: 3)
      updated_at = DateTime.add(DateTime.utc_now(), 60, :second)

      assert {1, nil} =
               EIP8430Transactions.clear_receipt_values(Repo, [cleared.transaction_hash], %{
                 timeout: :infinity,
                 updated_at: updated_at
               })

      cleared_row = Repo.get_by(EIP8430Transaction, transaction_hash: cleared.transaction_hash)
      assert cleared_row.resolved_payer_address_hash == nil
      assert cleared_row.committed_phases_count == nil
      assert DateTime.compare(cleared_row.updated_at, updated_at) == :eq

      # The values of the signed transaction stay.
      assert Decimal.eq?(cleared_row.nonce_key, 5)
      assert cleared_row.payer_type == cleared.payer_type
      assert cleared_row.sender_auth == cleared.sender_auth

      other_row = Repo.get_by(EIP8430Transaction, transaction_hash: other.transaction_hash)
      assert other_row.resolved_payer_address_hash == other.resolved_payer_address_hash
      assert other_row.committed_phases_count == 3
    end

    test "does not change a row without receipt values" do
      row = insert(:eip_8430_transaction, resolved_payer_address_hash: nil, committed_phases_count: nil)

      assert {0, nil} =
               EIP8430Transactions.clear_receipt_values(Repo, [row.transaction_hash], %{
                 timeout: :infinity,
                 updated_at: DateTime.add(DateTime.utc_now(), 60, :second)
               })

      unchanged = Repo.get_by(EIP8430Transaction, transaction_hash: row.transaction_hash)
      assert DateTime.compare(unchanged.updated_at, row.updated_at) == :eq
    end

    test "returns zero for an empty list and for a transaction without a row" do
      transaction = insert(:transaction)
      options = %{timeout: :infinity, updated_at: DateTime.utc_now()}

      assert {0, nil} = EIP8430Transactions.clear_receipt_values(Repo, [], options)
      assert {0, nil} = EIP8430Transactions.clear_receipt_values(Repo, [transaction.hash], options)
    end

    test "the block import sets the receipt values again after they were cleared" do
      transaction = insert(:transaction)
      assert {:ok, _} = run([params(transaction.hash)])

      assert {1, nil} =
               EIP8430Transactions.clear_receipt_values(Repo, [transaction.hash], %{
                 timeout: :infinity,
                 updated_at: DateTime.utc_now()
               })

      # The same transaction is in a new block, and its new receipt has other values.
      new_params = %{params(transaction.hash) | resolved_payer_address_hash: @sender, committed_phases_count: 2}
      assert {:ok, _} = run([new_params])

      row = Repo.get_by(EIP8430Transaction, transaction_hash: transaction.hash)
      assert to_string(row.resolved_payer_address_hash) == @sender
      assert row.committed_phases_count == 2
    end
  end

  # `Chain.import/1` passes the changes of a valid changeset to the runner, not the raw params.
  defp cast_changes(params) do
    %Ecto.Changeset{valid?: true, changes: changes} = changeset(params)

    changes
  end

  defp changeset(attrs), do: EIP8430Transaction.changeset(%EIP8430Transaction{}, attrs)

  # Imports a pending transaction and its row with the same options as
  # `Indexer.Fetcher.PendingTransaction`.
  defp import_pending(from_address, %{transaction_hash: transaction_hash} = row) do
    Chain.import(%{
      transactions: %{params: [transaction_params(from_address, transaction_hash)], on_conflict: :nothing},
      eip_8430_transactions: %{params: [row], on_conflict: :nothing, with: :pending_changeset}
    })
  end

  # The row of a pending transaction: a pending transaction has no receipt.
  defp pending_params(transaction_hash, nonce_key) do
    %{
      params(transaction_hash)
      | nonce_key: nonce_key,
        resolved_payer_address_hash: nil,
        committed_phases_count: nil
    }
  end

  defp transaction_params(from_address, transaction_hash) do
    %{
      from_address_hash: to_string(from_address.hash),
      gas: 0x1255C,
      gas_price: 0x7744D640,
      hash: transaction_hash,
      input: "0x",
      nonce: 0,
      r: 0,
      s: 0,
      v: 0,
      value: 0,
      type: 0x79
    }
  end

  defp params(transaction_hash) do
    %{
      transaction_hash: transaction_hash,
      has_named_sender: true,
      nonce_key: 0,
      valid_after: 0,
      valid_before: 0x1A1C2B2A0B1,
      metadata: "0x",
      payer_type: :named,
      payer: @payer,
      sender_auth: @sender_auth,
      payer_auth: "0x01",
      account_changes: [],
      resolved_payer_address_hash: @payer,
      committed_phases_count: 1
    }
  end
end
