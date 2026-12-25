# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.SanitizeSourcifyConstructorArgumentsTest do
  use Explorer.DataCase, async: false

  alias ABI.TypeEncoder
  alias Explorer.Chain.{Data, SmartContract}
  alias Explorer.Migrator.{MigrationStatus, SanitizeSourcifyConstructorArguments}

  @migration_name "sanitize_sourcify_constructor_arguments"

  @metadata "a1b2c3d4" <> "0004"
  @deployed_bytecode "0x6080604052" <> @metadata

  # Data used only by the constructor, as in 0x1Dd3eB034607D88DD14b85dA94d904C5be71da25 on Sepolia
  @constructor_literal Base.encode16("0x7369626CEF070000000000000000000000000000", case: :lower)

  @addresses "000000000000000000000000815f5ba8e91e9d2fa3dc11cf76ece75a9142ceb3" <>
               "000000000000000000000000e432150cce91c13a887f7d836923d5597add8e31" <>
               "000000000000000000000000be406f0189a0b4cf3a05c286473d23791dd44cc6"

  setup do
    configuration = Application.get_env(:explorer, SanitizeSourcifyConstructorArguments)

    # several iterations are needed to go through all the contracts
    Application.put_env(
      :explorer,
      SanitizeSourcifyConstructorArguments,
      Keyword.merge(configuration || [], batch_size: 1, concurrency: 2)
    )

    on_exit(fn -> Application.put_env(:explorer, SanitizeSourcifyConstructorArguments, configuration) end)
  end

  test "repairs only the arguments stored with extra leading bytes" do
    string_argument = encode_arguments(["Token"], [:string])
    nested_argument = encode_arguments([TypeEncoder.encode_raw(["inner"], [:bytes], :standard)], [:bytes])

    # {-128, <<64::256, 0::256>>}: `TypeEncoder` can't encode minimal values of signed integers.
    # The last three words are a valid encoding of the same types too.
    signed_minimum = String.duplicate("ff", 31) <> "80"
    signed_argument = signed_minimum <> encode_words([64, 96, 0, 64, 0])

    wrong_signed = insert_contract(@constructor_literal <> signed_argument, types: ["int8", "bytes"])
    wrong_static = insert_contract(@constructor_literal <> @addresses)
    wrong_dynamic = insert_contract(@constructor_literal <> string_argument, types: ["string"])
    # Sourcify returned no arguments to eth-bytecode-db, so they were parsed on our side
    wrong_bytecode_db = insert_contract(@constructor_literal <> @addresses, verified_via_eth_bytecode_db: true)

    untouched = [
      # correct arguments
      insert_contract(@addresses),
      insert_contract(@constructor_literal <> @addresses, stored: @addresses, verified_via_eth_bytecode_db: true),
      insert_contract(nested_argument, types: ["bytes"]),
      insert_contract(signed_argument, types: ["int8", "bytes"]),
      # not verified via Sourcify
      insert_contract(@constructor_literal <> @addresses, verified_via_sourcify: false),
      insert_contract(@constructor_literal <> @addresses, verified_via_sourcify: nil),
      # can't be parsed
      insert_contract(@constructor_literal <> @addresses, creation_metadata: "ffffffff0004"),
      insert_contract(@constructor_literal <> @addresses, types: ["string"]),
      insert_contract(@constructor_literal <> @addresses, types: ["unknown type"]),
      insert_contract(@constructor_literal <> @addresses, abi: nil),
      # the parsed arguments aren't a suffix of the stored ones
      insert_contract(@addresses, stored: @addresses <> "00"),
      # no stored arguments
      insert_contract(@constructor_literal <> @addresses, stored: nil)
    ]

    last_wrong = insert_contract(@constructor_literal <> @addresses)

    run_migration()

    for contract <- [wrong_static, wrong_bytecode_db, last_wrong] do
      assert Repo.reload(contract).constructor_arguments == to_data(@addresses)
    end

    assert Repo.reload(wrong_dynamic).constructor_arguments == to_data(string_argument)
    assert Repo.reload(wrong_signed).constructor_arguments == to_data(signed_argument)

    for contract <- untouched do
      reloaded = Repo.reload(contract)

      assert reloaded.constructor_arguments == contract.constructor_arguments
      assert reloaded.updated_at == contract.updated_at
    end
  end

  test "resumes from the last processed contract" do
    processed = insert_contract(@constructor_literal <> @addresses)
    unprocessed = insert_contract(@constructor_literal <> @addresses)

    MigrationStatus.set_status(@migration_name, "started")
    MigrationStatus.update_meta(@migration_name, %{"last_id" => processed.id})

    run_migration()

    assert Repo.reload(processed).constructor_arguments == processed.constructor_arguments
    assert Repo.reload(unprocessed).constructor_arguments == to_data(@addresses)
  end

  defp run_migration do
    {:ok, pid} = SanitizeSourcifyConstructorArguments.start_link([])
    ref = Process.monitor(pid)

    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 5_000
    assert reason in [:normal, :noproc]
    assert MigrationStatus.get_status(@migration_name) == "completed"
  end

  defp insert_contract(data_after_metadata, options \\ []) do
    {types, options} = Keyword.pop(options, :types, ["address", "address", "address"])
    {stored, options} = Keyword.pop(options, :stored, data_after_metadata)
    {creation_metadata, options} = Keyword.pop(options, :creation_metadata, @metadata)

    address = insert(:address, contract_code: @deployed_bytecode, verified: true)

    :transaction
    |> insert(
      created_contract_address_hash: address.hash,
      input: "0x60806040526001" <> creation_metadata <> data_after_metadata
    )
    |> with_block(status: :ok)

    attributes =
      Keyword.merge(
        [
          address_hash: address.hash,
          abi: [%{"type" => "constructor", "inputs" => Enum.map(types, &%{"type" => &1})}],
          constructor_arguments: stored && to_data(stored),
          verified_via_sourcify: true,
          verified_via_eth_bytecode_db: false
        ],
        options
      )

    contract = insert(:smart_contract, attributes)

    # to have the values in the same form as the reloaded ones
    Repo.get!(SmartContract, contract.id)
  end

  defp encode_arguments(values, types),
    do: values |> TypeEncoder.encode_raw(types, :standard) |> Base.encode16(case: :lower)

  defp encode_words(words), do: Enum.map_join(words, &Base.encode16(<<&1::256>>, case: :lower))

  defp to_data(hex) do
    {:ok, data} = Data.cast("0x" <> hex)
    data
  end
end
