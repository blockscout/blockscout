# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Tags.AddressToTagTest do
  use Explorer.DataCase

  alias Explorer.Repo
  alias Explorer.Tags.AddressToTag

  describe "set_tag_to_addresses/2" do
    test "does not remove existing address" do
      address = insert(:address, hash: "0x3078000000000000000000000000000000000001")
      address_hash = address.hash
      tag = insert(:address_tag)
      tag_id = tag.id
      att = insert(:address_to_tag, tag_id: tag.id, tag: tag, address_hash: address.hash, address: address)
      att_inserted_at = att.inserted_at

      :timer.sleep(100)

      AddressToTag.set_tag_to_addresses(tag.id, [to_string(address_hash)])

      # timestamp should be the same, no need to delete and reinsert the same address
      assert [%AddressToTag{tag_id: ^tag_id, address_hash: ^address_hash, inserted_at: ^att_inserted_at}] =
               Repo.all(AddressToTag)
    end
  end

  describe "add_tag_to_addresses/2" do
    test "adds the tag without touching the addresses that already carry it" do
      tag = insert(:address_tag)
      tagged = insert(:address)
      new = insert(:address)
      left_out = insert(:address)
      insert(:address_to_tag, tag: tag, address: tagged)
      insert(:address_to_tag, tag: tag, address: left_out)

      assert {1, nil} = AddressToTag.add_tag_to_addresses(tag.id, [tagged.hash, new.hash])

      assert AddressToTag |> Repo.all() |> Enum.map(& &1.address_hash) |> Enum.sort() ==
               Enum.sort([tagged.hash, new.hash, left_out.hash])
    end

    test "skips addresses missing from the addresses table" do
      tag = insert(:address_tag)

      assert {0, nil} = AddressToTag.add_tag_to_addresses(tag.id, [address_hash()])
      assert Repo.all(AddressToTag) == []
    end

    test "does nothing for no addresses" do
      assert {0, nil} = AddressToTag.add_tag_to_addresses(1, [])
    end
  end
end
