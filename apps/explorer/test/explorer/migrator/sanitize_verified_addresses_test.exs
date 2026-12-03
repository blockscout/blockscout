# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.SanitizeVerifiedAddressesTest do
  use Explorer.DataCase, async: false

  alias Explorer.Chain.Address
  alias Explorer.Chain.Cache.BackgroundMigrations
  alias Explorer.Migrator.{MigrationStatus, SanitizeVerifiedAddresses}
  alias Explorer.Repo

  describe "status" do
    setup do
      BackgroundMigrations.set_sanitize_verified_addresses_finished(nil)
      on_exit(fn -> BackgroundMigrations.set_sanitize_verified_addresses_finished(nil) end)
    end

    test "is read from the database when it is not cached" do
      refute BackgroundMigrations.get_sanitize_verified_addresses_finished()

      MigrationStatus.set_status(SanitizeVerifiedAddresses.migration_name(), "started")
      refute BackgroundMigrations.get_sanitize_verified_addresses_finished()

      MigrationStatus.set_status(SanitizeVerifiedAddresses.migration_name(), "completed")
      assert BackgroundMigrations.get_sanitize_verified_addresses_finished()
    end

    test "is not finished before the sanitizer has run" do
      refute SanitizeVerifiedAddresses.migration_finished?()
    end

    test "is completed and persisted once nothing is left to sanitize" do
      not_verified = insert(:address, verified: false)
      insert(:smart_contract, address_hash: not_verified.hash, address: not_verified)

      pid = start_supervised!(SanitizeVerifiedAddresses)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

      assert Repo.get(Address, not_verified.hash).verified
      assert MigrationStatus.get_status(SanitizeVerifiedAddresses.migration_name()) == "completed"
      assert SanitizeVerifiedAddresses.migration_finished?()
      assert BackgroundMigrations.get_sanitize_verified_addresses_finished()
    end
  end

  describe "unprocessed data" do
    test "is absent when every smart contract address is marked as verified" do
      address = insert(:address, verified: true)
      insert(:smart_contract, address_hash: address.hash, address: address)

      # An address without a smart contract is none of the sanitizer's business.
      insert(:address, verified: false)

      refute SanitizeVerifiedAddresses.unprocessed_data_exists?()
      assert SanitizeVerifiedAddresses.last_unprocessed_identifiers() == []
    end

    test "holds the smart contract addresses which are not marked as verified" do
      verified = insert(:address, verified: true)
      insert(:smart_contract, address_hash: verified.hash, address: verified)

      not_verified = insert(:address, verified: false)
      insert(:smart_contract, address_hash: not_verified.hash, address: not_verified)

      never_set = insert(:address, verified: nil)
      insert(:smart_contract, address_hash: never_set.hash, address: never_set)

      assert SanitizeVerifiedAddresses.unprocessed_data_exists?()

      identifiers = SanitizeVerifiedAddresses.last_unprocessed_identifiers()

      assert Enum.sort(identifiers) == Enum.sort([not_verified.hash, never_set.hash])

      assert SanitizeVerifiedAddresses.update_batch(identifiers) == 2

      refute SanitizeVerifiedAddresses.unprocessed_data_exists?()
      assert Repo.get(Address, not_verified.hash).verified
      assert Repo.get(Address, never_set.hash).verified
    end
  end
end
