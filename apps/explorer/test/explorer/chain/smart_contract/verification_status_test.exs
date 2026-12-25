# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.SmartContract.VerificationStatusTest do
  use Explorer.DataCase, async: true

  alias Explorer.Chain.SmartContract.VerificationStatus

  describe "set_pending_statuses_to_passed/1" do
    test "flips all pending rows for the address to passed and returns the count" do
      address = insert(:address)
      hash_string = to_string(address.hash)

      {:ok, _} = VerificationStatus.insert_status("uid-1", :pending, hash_string)
      {:ok, _} = VerificationStatus.insert_status("uid-2", :pending, hash_string)

      assert {2, nil} = VerificationStatus.set_pending_statuses_to_passed(address.hash)

      assert Repo.get_by(VerificationStatus, uid: "uid-1").status == 1
      assert Repo.get_by(VerificationStatus, uid: "uid-2").status == 1
    end

    test "accepts a 0x-prefixed string address" do
      address = insert(:address)
      {:ok, _} = VerificationStatus.insert_status("uid-1", :pending, to_string(address.hash))

      assert {1, nil} = VerificationStatus.set_pending_statuses_to_passed(to_string(address.hash))

      assert Repo.get_by(VerificationStatus, uid: "uid-1").status == 1
    end

    test "leaves already passed/failed rows and rows of other addresses untouched" do
      address = insert(:address)
      other_address = insert(:address)
      hash_string = to_string(address.hash)

      {:ok, _} = VerificationStatus.insert_status("pending", :pending, hash_string)
      {:ok, _} = VerificationStatus.insert_status("passed", :pass, hash_string)
      {:ok, _} = VerificationStatus.insert_status("failed", :fail, hash_string)
      {:ok, _} = VerificationStatus.insert_status("other", :pending, to_string(other_address.hash))

      assert {1, nil} = VerificationStatus.set_pending_statuses_to_passed(address.hash)

      assert Repo.get_by(VerificationStatus, uid: "pending").status == 1
      assert Repo.get_by(VerificationStatus, uid: "passed").status == 1
      assert Repo.get_by(VerificationStatus, uid: "failed").status == 2
      assert Repo.get_by(VerificationStatus, uid: "other").status == 0
    end

    test "returns {0, nil} when there are no pending rows for the address" do
      address = insert(:address)

      assert {0, nil} = VerificationStatus.set_pending_statuses_to_passed(address.hash)
    end

    test "returns {0, nil} for a nil or invalid address" do
      assert {0, nil} = VerificationStatus.set_pending_statuses_to_passed(nil)
      assert {0, nil} = VerificationStatus.set_pending_statuses_to_passed("not-an-address")
    end
  end

  describe "fetch_status/1" do
    setup do
      address = insert(:address)

      {:ok, address: address, uid: VerificationStatus.generate_uid(to_string(address.hash))}
    end

    test "reports a stale pending attempt as passed if the contract is verified with a partial match", %{
      address: address,
      uid: uid
    } do
      insert_pending_status(uid, address, _hours_ago = 2)
      insert(:smart_contract, address_hash: address.hash, partially_verified: true, contract_code_md5: "123")

      assert VerificationStatus.fetch_status(uid) == :pass
    end

    test "reports a recent attempt as pending even if the contract is verified with a partial match", %{
      address: address,
      uid: uid
    } do
      insert_pending_status(uid, address, _hours_ago = 0)
      insert(:smart_contract, address_hash: address.hash, partially_verified: true, contract_code_md5: "123")

      assert VerificationStatus.fetch_status(uid) == :pending
    end

    test "reports a stale attempt as pending if the contract is not verified", %{address: address, uid: uid} do
      insert_pending_status(uid, address, _hours_ago = 2)

      assert VerificationStatus.fetch_status(uid) == :pending
    end

    defp insert_pending_status(uid, address, hours_ago) do
      Repo.insert!(%VerificationStatus{
        uid: uid,
        status: 0,
        contract_address_hash: address.hash,
        inserted_at: DateTime.add(DateTime.utc_now(), -hours_ago, :hour)
      })
    end
  end

  describe "set_failed_if_pending/2" do
    test "inserts a failed row when there is no row for the uid" do
      address = insert(:address)

      assert {:ok, _} = VerificationStatus.set_failed_if_pending("uid-1", to_string(address.hash))

      assert Repo.get_by(VerificationStatus, uid: "uid-1").status == 2
    end

    test "flips a pending row to failed" do
      address = insert(:address)
      {:ok, _} = VerificationStatus.insert_status("uid-1", :pending, to_string(address.hash))

      assert {:ok, _} = VerificationStatus.set_failed_if_pending("uid-1", address.hash)

      assert Repo.get_by(VerificationStatus, uid: "uid-1").status == 2
    end

    test "leaves an already passed row untouched" do
      address = insert(:address)
      {:ok, _} = VerificationStatus.insert_status("uid-1", :pass, to_string(address.hash))

      assert {:ok, _} = VerificationStatus.set_failed_if_pending("uid-1", address.hash)

      assert Repo.get_by(VerificationStatus, uid: "uid-1").status == 1
    end
  end

  describe "insert_pending_status/2" do
    test "inserts a pending row" do
      address = insert(:address)

      assert :ok = VerificationStatus.insert_pending_status("uid-1", to_string(address.hash))

      assert Repo.get_by(VerificationStatus, uid: "uid-1").status == 0
    end

    test "leaves the row of the uid already taken by another attempt untouched" do
      address = insert(:address)
      {:ok, _} = VerificationStatus.insert_status("uid-1", :pass, to_string(address.hash))

      assert :already_exists = VerificationStatus.insert_pending_status("uid-1", address.hash)

      assert Repo.get_by(VerificationStatus, uid: "uid-1").status == 1
    end
  end
end
