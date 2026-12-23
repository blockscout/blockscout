# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Factory do
  use ExMachina.Ecto, repo: Explorer.Repo
  use Utils.CompileTimeEnvHelper, chain_type: [:explorer, :chain_type]
  use Utils.RuntimeEnvHelper, chain_type: [:explorer, :chain_type]

  require Ecto.Query

  import Ecto.Query
  import Explorer.Chain, only: [hash_to_lower_case_string: 1]
  import Kernel, except: [+: 2]

  alias Explorer.Account.{
    Identity,
    TagAddress,
    TagTransaction,
    Watchlist,
    WatchlistAddress
  }

  alias Explorer.Accounts.{
    User,
    UserContact
  }

  alias Explorer.Admin.Administrator
  alias Explorer.Chain.Beacon.{Blob, BlobTransaction, Deposit}
  alias Explorer.Chain.Blackfort.Validator, as: ValidatorBlackfort
  alias Explorer.Chain.Block.{EmissionReward, Range, Reward}
  alias Explorer.Chain.Arbitrum.BatchBlock, as: ArbitrumBatchBlock
  alias Explorer.Chain.Arbitrum.BatchTransaction, as: ArbitrumBatchTransaction
  alias Explorer.Chain.Arbitrum.L1Batch, as: ArbitrumL1Batch
  alias Explorer.Chain.Arbitrum.LifecycleTransaction, as: ArbitrumLifecycleTransaction
  alias Explorer.Chain.Arbitrum.Message, as: ArbitrumMessage
  alias Explorer.Chain.Arbitrum.RollupBlockConfirmation, as: ArbitrumRollupBlockConfirmation
  alias Explorer.Chain.Scroll.Batch, as: ScrollBatch
  alias Explorer.Chain.Scroll.BatchBundle, as: ScrollBatchBundle
  alias Explorer.Chain.Scroll.Bridge, as: ScrollBridge
  alias Explorer.Chain.Stability.Validator, as: ValidatorStability
  alias Explorer.Chain.ZkSync.LifecycleTransaction, as: ZkSyncLifecycleTransaction
  alias Explorer.Chain.ZkSync.TransactionBatch, as: ZkSyncTransactionBatch

  alias Explorer.Chain.{
    Address,
    Address.CurrentTokenBalance,
    Address.TokenBalance,
    Address.CoinBalance,
    Address.CoinBalanceDaily,
    Address.ScamBadgeToAddress,
    Block,
    ContractMethod,
    Data,
    FheOperation,
    Hash,
    InternalTransaction,
    InternalTransaction.DeleteQueue,
    Log,
    MultichainSearchDb,
    PendingBlockOperation,
    PendingTransactionOperation,
    SignedAuthorization,
    SmartContract,
    SmartContractAdditionalSource,
    Token,
    TokenTransfer,
    Token.Instance,
    Token.UIMultiplierChange,
    Transaction,
    TransactionError,
    UserOperation,
    Wei,
    Withdrawal
  }

  alias Explorer.Chain.Optimism.OutputRoot
  alias Explorer.Chain.SmartContract.Proxy.Models.Implementation
  alias Explorer.Chain.Zilliqa.Hash.BLSPublicKey
  alias Explorer.Chain.Zilliqa.Staker, as: ZilliqaStaker

  alias Explorer.Chain.Optimism.Deposit, as: OptimismDeposit

  alias Explorer.Chain.Celo.AggregatedElectionReward, as: CeloAggregatedElectionReward
  alias Explorer.Chain.Celo.ElectionReward, as: CeloElectionReward
  alias Explorer.Chain.Celo.Epoch, as: CeloEpoch

  alias Explorer.Migrator.MigrationStatus

  alias Explorer.SmartContract.Helper
  alias Explorer.Tags.{AddressTag, AddressToTag}
  alias Explorer.Market.MarketHistory
  alias Explorer.Repo

  alias Explorer.Utility.{
    AddressIdToAddressHash,
    EventNotification,
    InternalTransactionsAddressPlaceholder,
    LogFirstTopic,
    MassiveBlock,
    MissingBalanceOfToken,
    MissingBlockRange
  }

  alias Ueberauth.Strategy.Auth0
  alias Ueberauth.Auth.{Extra, Info}
  alias Ueberauth.Auth

  if @chain_type == :zksync do
    @optimization_runs "1"
  else
    @optimization_runs 1
  end

  def account_identity_factory do
    %Identity{
      uid: sequence("github|"),
      email: sequence(:email, &"me-#{&1}@blockscout.com"),
      name: sequence("John")
    }
  end

  def auth_factory do
    email = sequence(:email, &"test_user-#{&1}@blockscout.com")
    image = sequence("https://example.com/avatar/test_user")
    name = sequence("User Test")
    nickname = sequence("test_user")
    uid = sequence("blockscout|000")
    address_hash = to_string(build(:contract_address).hash)

    %Auth{
      info: %Info{
        birthday: nil,
        description: nil,
        email: email,
        first_name: nil,
        image: image,
        last_name: nil,
        location: nil,
        name: sequence("User Test"),
        nickname: sequence("test_user"),
        phone: nil,
        urls: %{profile: nil, website: nil}
      },
      provider: :auth0,
      strategy: Auth0,
      uid: uid,
      extra: %Extra{
        raw_info: %{
          user: %{
            "created_at" => "2024-09-06T13:49:20.481Z",
            "email" => email,
            "email_verified" => true,
            "identities" => [
              %{
                "connection" => "email",
                "isSocial" => false,
                "provider" => "email",
                "user_id" => "66db0852af53e2c0ae80ddb2"
              }
            ],
            "last_ip" => "42.42.42.42",
            "last_login" => "2024-09-14T12:14:26.965Z",
            "logins_count" => 11,
            "name" => name,
            "nickname" => nickname,
            "picture" => image,
            "updated_at" => "2024-09-14T12:14:26.966Z",
            "user_id" => uid,
            "user_metadata" => %{
              "web3_address_hash" => address_hash
            }
          },
          token: nil
        }
      }
    }
  end

  def watchlist_address_factory do
    notification_settings = %{
      "native" => %{
        "incoming" => random_bool(),
        "outcoming" => random_bool()
      },
      "ERC-20" => %{
        "incoming" => random_bool(),
        "outcoming" => random_bool()
      },
      "ERC-721" => %{
        "incoming" => random_bool(),
        "outcoming" => random_bool()
      },
      "ERC-404" => %{
        "incoming" => random_bool(),
        "outcoming" => random_bool()
      }
    }

    notification_settings_extended =
      if chain_type() == :zilliqa do
        Map.put(notification_settings, "ZRC-2", %{"incoming" => random_bool(), "outcoming" => random_bool()})
      else
        notification_settings
      end

    %{
      "address_hash" => to_string(build(:address).hash),
      "name" => sequence("test"),
      "notification_settings" => notification_settings_extended,
      "notification_methods" => %{
        "email" => random_bool()
      }
    }
  end

  def watchlist_address_db_factory(%{wl_id: id}) do
    hash = insert(:address).hash

    watchlist_address = %WatchlistAddress{
      name: sequence("test"),
      watchlist_id: id,
      address_hash: hash,
      address_hash_hash: hash_to_lower_case_string(hash),
      watch_coin_input: random_bool(),
      watch_coin_output: random_bool(),
      watch_erc_20_input: random_bool(),
      watch_erc_20_output: random_bool(),
      watch_erc_721_input: random_bool(),
      watch_erc_721_output: random_bool(),
      watch_erc_1155_input: random_bool(),
      watch_erc_1155_output: random_bool(),
      watch_erc_404_input: random_bool(),
      watch_erc_404_output: random_bool(),
      notify_email: random_bool()
    }

    watchlist_address_extended =
      if chain_type() == :zilliqa do
        watchlist_address
        |> Map.put(:watch_zrc_2_input, random_bool())
        |> Map.put(:watch_zrc_2_output, random_bool())
      else
        watchlist_address
      end

    watchlist_address_extended
  end

  def custom_abi_factory do
    contract_address_hash = to_string(insert(:contract_address).hash)

    %{"contract_address_hash" => contract_address_hash, "name" => sequence("test"), "abi" => contract_code_info().abi}
  end

  def account_watchlist_factory do
    %Watchlist{
      identity: build(:account_identity)
    }
  end

  def tag_address_factory do
    %{"name" => sequence("name"), "address_hash" => to_string(build(:address).hash)}
  end

  def tag_transaction_factory do
    %{"name" => sequence("name"), "transaction_hash" => to_string(insert(:transaction).hash)}
  end

  def tag_address_db_factory(%{user: user}) do
    %TagAddress{name: sequence("name"), address_hash: build(:address).hash, identity_id: user.id}
  end

  def tag_transaction_db_factory(%{user: user}) do
    %TagTransaction{name: sequence("name"), transaction_hash: insert(:transaction).hash, identity_id: user.id}
  end

  def address_to_tag_factory do
    %AddressToTag{
      tag: build(:address_tag),
      address: build(:address)
    }
  end

  def address_tag_factory do
    %AddressTag{
      label: sequence("label"),
      display_name: sequence("display_name")
    }
  end

  def account_watchlist_address_factory do
    hash = build(:address).hash

    %WatchlistAddress{
      name: "wallet",
      watchlist: build(:account_watchlist),
      address_hash: hash,
      address_hash_hash: hash_to_lower_case_string(hash),
      watch_coin_input: random_bool(),
      watch_coin_output: random_bool(),
      watch_erc_20_input: random_bool(),
      watch_erc_20_output: random_bool(),
      watch_erc_721_input: random_bool(),
      watch_erc_721_output: random_bool(),
      watch_erc_1155_input: random_bool(),
      watch_erc_1155_output: random_bool(),
      watch_erc_404_input: random_bool(),
      watch_erc_404_output: random_bool(),
      notify_email: random_bool()
    }
  end

  def multichain_search_db_export_token_info_queue_factory do
    [data_type] = Enum.take_random([:metadata, :total_supply, :counters, :market_data], 1)

    data =
      case data_type do
        :metadata ->
          %{
            token_type: "ERC-20",
            name: sequence("TokenName"),
            symbol: sequence("TS"),
            decimals: 18,
            total_supply: "1000"
          }

        :total_supply ->
          %{total_supply: "1000"}

        :counters ->
          %{transfers_count: "456", holders_count: "123"}

        :market_data ->
          %{fiat_value: "123.456", circulating_market_cap: "1000.0001"}
      end

    %MultichainSearchDb.TokenInfoExportQueue{
      address_hash: address_hash(),
      data_type: data_type,
      data: data
    }
  end

  def address_factory do
    %Address{
      hash: address_hash()
    }
    |> Map.merge(address_factory_chain_type_fields())
  end

  def address_id_to_address_hash_factory do
    %AddressIdToAddressHash{
      address_id: sequence("address_id", & &1),
      address: build(:address)
    }
  end

  def deleted_internal_transactions_address_placeholder_factory do
    %InternalTransactionsAddressPlaceholder{
      address_id: sequence("address_id", & &1),
      block_number: block_number(),
      count_tos: 1,
      count_froms: 1
    }
  end

  case @chain_type do
    :zksync ->
      defp address_factory_chain_type_fields() do
        %{
          contract_code_refetched: true
        }
      end

    _ ->
      defp address_factory_chain_type_fields(), do: %{}
  end

  def address_name_factory do
    %Address.Name{
      address: build(:address),
      name: "FooContract"
    }
  end

  def unique_address_name_factory do
    %Address.Name{
      address: build(:address),
      name: sequence("FooContract")
    }
  end

  def unfetched_balance_factory do
    %CoinBalance{
      address_hash: address_hash(),
      block_number: block_number()
    }
  end

  def unfetched_balance_daily_factory do
    %CoinBalanceDaily{
      address_hash: address_hash(),
      day: Timex.shift(Timex.now(), days: Enum.random(0..100) * -1)
    }
  end

  def update_balance_value(%CoinBalance{address_hash: address_hash, block_number: block_number}, value) do
    Repo.update_all(
      from(
        balance in CoinBalance,
        where: balance.address_hash == ^address_hash and balance.block_number == ^block_number
      ),
      set: [value: value, value_fetched_at: DateTime.utc_now()]
    )
  end

  def fetched_balance_factory do
    unfetched_balance_factory()
    |> struct!(value: Enum.random(1..100_000))
  end

  def fetched_balance_daily_factory do
    unfetched_balance_daily_factory()
    |> struct!(value: Enum.random(1..100_000))
  end

  def contract_address_factory do
    %Address{
      hash: address_hash(),
      contract_code: Map.fetch!(contract_code_info(), :bytecode)
    }
  end

  def contract_code_info do
    %{
      bytecode:
        "0x6080604052600436106049576000357c0100000000000000000000000000000000000000000000000000000000900463ffffffff16806360fe47b114604e5780636d4ce63c146078575b600080fd5b348015605957600080fd5b5060766004803603810190808035906020019092919050505060a0565b005b348015608357600080fd5b50608a60aa565b6040518082815260200191505060405180910390f35b8060008190555050565b600080549050905600a165627a7a7230582061b7676067d537e410bb704932a9984739a959416170ea17bda192ac1218d2790029",
      tx_input:
        "0x608060405234801561001057600080fd5b5060df8061001f6000396000f3006080604052600436106049576000357c0100000000000000000000000000000000000000000000000000000000900463ffffffff16806360fe47b114604e5780636d4ce63c146078575b600080fd5b348015605957600080fd5b5060766004803603810190808035906020019092919050505060a0565b005b348015608357600080fd5b50608a60aa565b6040518082815260200191505060405180910390f35b8060008190555050565b600080549050905600a165627a7a7230582061b7676067d537e410bb704932a9984739a959416170ea17bda192ac1218d2790029",
      name: "SimpleStorage",
      source_code: """
      pragma solidity ^0.4.24;

      contract SimpleStorage {
          uint storedData;

          function set(uint x) public {
              storedData = x;
          }

          function get() public constant returns (uint) {
              return storedData;
          }
      }
      """,
      abi: [
        %{
          "constant" => false,
          "inputs" => [%{"name" => "x", "type" => "uint256"}],
          "name" => "set",
          "outputs" => [],
          "payable" => false,
          "stateMutability" => "nonpayable",
          "type" => "function"
        },
        %{
          "constant" => true,
          "inputs" => [],
          "name" => "get",
          "outputs" => [%{"name" => "", "type" => "uint256"}],
          "payable" => false,
          "stateMutability" => "view",
          "type" => "function"
        }
      ],
      version: "v0.4.24+commit.e67f0147",
      optimized: false
    }
  end

  def contract_code_info_modern_compiler do
    %{
      bytecode:
        "0x608060405234801561001057600080fd5b50610150806100206000396000f3fe608060405234801561001057600080fd5b50600436106100365760003560e01c806360fe47b11461003b5780636d4ce63c14610057575b600080fd5b610055600480360381019061005091906100c3565b610075565b005b61005f61007f565b60405161006c91906100ff565b60405180910390f35b8060008190555050565b60008054905090565b600080fd5b6000819050919050565b6100a08161008d565b81146100ab57600080fd5b50565b6000813590506100bd81610097565b92915050565b6000602082840312156100d9576100d8610088565b5b60006100e7848285016100ae565b91505092915050565b6100f98161008d565b82525050565b600060208201905061011460008301846100f0565b9291505056fea2646970667358221220d5d429d16f620053da9907372b66303e007b04bfd112159cff82cb67ff40da4264736f6c634300080a0033",
      tx_input:
        "0x608060405234801561001057600080fd5b50610150806100206000396000f3fe608060405234801561001057600080fd5b50600436106100365760003560e01c806360fe47b11461003b5780636d4ce63c14610057575b600080fd5b610055600480360381019061005091906100c3565b610075565b005b61005f61007f565b60405161006c91906100ff565b60405180910390f35b8060008190555050565b60008054905090565b600080fd5b6000819050919050565b6100a08161008d565b81146100ab57600080fd5b50565b6000813590506100bd81610097565b92915050565b6000602082840312156100d9576100d8610088565b5b60006100e7848285016100ae565b91505092915050565b6100f98161008d565b82525050565b600060208201905061011460008301846100f0565b9291505056fea2646970667358221220d5d429d16f620053da9907372b66303e007b04bfd112159cff82cb67ff40da4264736f6c634300080a0033",
      name: "SimpleStorage",
      source_code: """
      pragma solidity ^0.8.10;
      // SPDX-License-Identifier: MIT

      contract SimpleStorage {
          uint storedData;

          function set(uint x) public {
              storedData = x;
          }

          function get() public view returns (uint) {
              return storedData;
          }
      }
      """,
      abi: [
        %{
          "inputs" => [],
          "name" => "get",
          "outputs" => [
            %{
              "internalType" => "uint256",
              "name" => "",
              "type" => "uint256"
            }
          ],
          "stateMutability" => "view",
          "type" => "function"
        },
        %{
          "inputs" => [
            %{
              "internalType" => "uint256",
              "name" => "x",
              "type" => "uint256"
            }
          ],
          "name" => "set",
          "outputs" => [],
          "stateMutability" => "nonpayable",
          "type" => "function"
        }
      ],
      version: "v0.8.10+commit.fc410830",
      optimized: false
    }
  end

  def contract_code_info_with_constructor_arguments do
    %{
      bytecode:
        "0x6080604052600080fdfea26469706673582212209864ab97aa6a0d2c5cc0828f7fbe63df8fb5e90c758d49371edb3184bcc8239664736f6c63430008040033",
      tx_input:
        "0x60806040526315c8dd0d60005534801561001857600080fd5b5060405161053e38038061053e8339810160408190526100379161039b565b855161004a906001906020890190610056565b505050505050506104f1565b828054828255906000526020600020908101928215610091579160200282015b82811115610091578251825591602001919060010190610076565b5061009d9291506100a1565b5090565b5b8082111561009d57600081556001016100a2565b60006001600160401b038311156100cf576100cf6104db565b60206100e3601f8501601f19168201610488565b91508382528484840111156100f757600080fd5b60005b84811015610113578381015183820183015281016100fa565b848111156101245760008286850101525b50509392505050565b600082601f83011261013d578081fd5b8151602061015261014d836104b8565b610488565b80838252828201915082860187848660051b8901011115610171578586fd5b855b858110156101a35781516001600160a01b0381168114610191578788fd5b84529284019290840190600101610173565b5090979650505050505050565b600082601f8301126101c0578081fd5b815160206101d061014d836104b8565b80838252828201915082860187848660051b89010111156101ef578586fd5b855b858110156101a35781518015158114610208578788fd5b845292840192908401906001016101f1565b600082601f83011261022a578081fd5b8151602061023a61014d836104b8565b80838252828201915082860187848660051b8901011115610259578586fd5b855b858110156101a35781516001600160401b03811115610278578788fd5b8801603f81018a13610288578788fd5b6102998a87830151604084016100b6565b855250928401929084019060010161025b565b600082601f8301126102bc578081fd5b815160206102cc61014d836104b8565b80838252828201915082860187848660051b89010111156102eb578586fd5b855b858110156101a3578151845292840192908401906001016102ed565b600082601f830112610319578081fd5b8151602061032961014d836104b8565b80838252828201915082860187848660051b8901011115610348578586fd5b855b858110156101a35781516001600160401b03811115610367578788fd5b8801603f81018a13610377578788fd5b6103888a87830151604084016100b6565b855250928401929084019060010161034a565b60008060008060008060c087890312156103b3578182fd5b86516001600160401b03808211156103c9578384fd5b6103d58a838b016102ac565b975060208901519150808211156103ea578384fd5b6103f68a838b0161012d565b9650604089015191508082111561040b578384fd5b6104178a838b016102ac565b9550606089015191508082111561042c578384fd5b6104388a838b016101b0565b9450608089015191508082111561044d578384fd5b6104598a838b0161021a565b935060a089015191508082111561046e578283fd5b5061047b89828a01610309565b9150509295509295509295565b604051601f8201601f191681016001600160401b03811182821017156104b0576104b06104db565b604052919050565b60006001600160401b038211156104d1576104d16104db565b5060051b60200190565b634e487b7160e01b600052604160045260246000fd5b603f806104ff6000396000f3fe6080604052600080fdfea26469706673582212209864ab97aa6a0d2c5cc0828f7fbe63df8fb5e90c758d49371edb3184bcc8239664736f6c6343000804003300000000000000000000000000000000000000000000000000000000000000c0000000000000000000000000000000000000000000000000000000000000018000000000000000000000000000000000000000000000000000000000000001e000000000000000000000000000000000000000000000000000000000000002a00000000000000000000000000000000000000000000000000000000000000320000000000000000000000000000000000000000000000000000000000000042000000000000000000000000000000000000000000000000000000000000000050000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000000000000000000200000000000000000000000000000000000000000000000000000000000000030000000000000000000000000000000000000000000000000000000000000004000000000000000000000000000000000000000000000000000000000756b5b30000000000000000000000000000000000000000000000000000000000000002000000000000000000000000bb36c792b9b45aaf8b848a1392b0d6559202729e000000000000000000000000bb36c792b9b45aaf8b848a1392b0d6559202729e000000000000000000000000000000000000000000000000000000000000000500000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000004fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffb0000000000000000000000000000000000000000000000000000000000000006ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffd8f0000000000000000000000000000000000000000000000000000000000000000300000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000030000000000000000000000000000000000000000000000000000000000000060000000000000000000000000000000000000000000000000000000000000008000000000000000000000000000000000000000000000000000000000000000a000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000101000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000003000000000000000000000000000000000000000000000000000000000000006000000000000000000000000000000000000000000000000000000000000000a000000000000000000000000000000000000000000000000000000000000000e0000000000000000000000000000000000000000000000000000000000000000371776500000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000003657771000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000097177657177657177650000000000000000000000000000000000000000000000",
      name: "Simple",
      source_code: """
      // SPDX-License-Identifier: GPL-3.0
      pragma solidity >=0.7.0 <0.9.0;

      contract Simple {

          uint256 number = 365485325;
          uint256[] array;


          constructor(uint256[] memory arr, address[] memory addresses,int[] memory ints, bool[] memory bools, bytes[] memory byts, string[]  memory strings) {
              array = arr;
          }

      }
      """,
      abi: [
        %{
          "inputs" => [
            %{
              "internalType" => "uint256[]",
              "name" => "arr",
              "type" => "uint256[]"
            },
            %{
              "internalType" => "address[]",
              "name" => "addresses",
              "type" => "address[]"
            },
            %{
              "internalType" => "int256[]",
              "name" => "ints",
              "type" => "int256[]"
            },
            %{
              "internalType" => "bool[]",
              "name" => "bools",
              "type" => "bool[]"
            },
            %{
              "internalType" => "bytes[]",
              "name" => "byts",
              "type" => "bytes[]"
            },
            %{
              "internalType" => "string[]",
              "name" => "strings",
              "type" => "string[]"
            }
          ],
          "stateMutability" => "nonpayable",
          "type" => "constructor"
        }
      ],
      version: "v0.8.4+commit.c7e474f2",
      optimized: true,
      optimization_runs: @optimization_runs,
      constructor_args:
        "00000000000000000000000000000000000000000000000000000000000000c0000000000000000000000000000000000000000000000000000000000000018000000000000000000000000000000000000000000000000000000000000001e000000000000000000000000000000000000000000000000000000000000002a00000000000000000000000000000000000000000000000000000000000000320000000000000000000000000000000000000000000000000000000000000042000000000000000000000000000000000000000000000000000000000000000050000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000000000000000000200000000000000000000000000000000000000000000000000000000000000030000000000000000000000000000000000000000000000000000000000000004000000000000000000000000000000000000000000000000000000000756b5b30000000000000000000000000000000000000000000000000000000000000002000000000000000000000000bb36c792b9b45aaf8b848a1392b0d6559202729e000000000000000000000000bb36c792b9b45aaf8b848a1392b0d6559202729e000000000000000000000000000000000000000000000000000000000000000500000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000004fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffb0000000000000000000000000000000000000000000000000000000000000006ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffd8f0000000000000000000000000000000000000000000000000000000000000000300000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000030000000000000000000000000000000000000000000000000000000000000060000000000000000000000000000000000000000000000000000000000000008000000000000000000000000000000000000000000000000000000000000000a000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000101000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000003000000000000000000000000000000000000000000000000000000000000006000000000000000000000000000000000000000000000000000000000000000a000000000000000000000000000000000000000000000000000000000000000e0000000000000000000000000000000000000000000000000000000000000000371776500000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000003657771000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000097177657177657177650000000000000000000000000000000000000000000000"
    }
  end

  def contract_code_info_vyper do
    %{
      bytecode:
        "0x5f3560e01c60026001821660011b61005b01601e395f51565b63158ef93e81186100535734610057575f5460405260206040f3610053565b633fa4f245811861005357346100575760015460405260206040f35b5f5ffd5b5f80fd00180037",
      tx_input:
        "0x3461001c57607b6001555f5f5561005f61002060003961005f6000f35b5f80fd5f3560e01c60026001821660011b61005b01601e395f51565b63158ef93e81186100535734610057575f5460405260206040f3610053565b633fa4f245811861005357346100575760015460405260206040f35b5f5ffd5b5f80fd0018003784185f810400a16576797065728300030a0013",
      name: "SimpleContract",
      source_code: """
      initialized: public(bool)
      value: public(uint256)

      @external
      def __init__():
          self.value = 123
          self.initialized = False
      """,
      abi: [
        %{
          "inputs" => [],
          "outputs" => [],
          "stateMutability" => "nonpayable",
          "type" => "constructor"
        },
        %{
          "inputs" => [],
          "name" => "initialized",
          "outputs" => [%{"name" => "", "type" => "bool"}],
          "stateMutability" => "view",
          "type" => "function"
        },
        %{
          "inputs" => [],
          "name" => "value",
          "outputs" => [%{"name" => "", "type" => "uint256"}],
          "stateMutability" => "view",
          "type" => "function"
        }
      ],
      version: "v0.3.10"
    }
  end

  def address_hash do
    {:ok, address_hash} =
      "address_hash"
      |> sequence(& &1)
      |> Hash.Address.cast()

    if to_string(address_hash) == "0x0000000000000000000000000000000000000000" do
      address_hash()
    else
      address_hash
    end
  end

  def block_factory do
    %Block{
      consensus: true,
      number: block_number(),
      hash: block_hash(),
      parent_hash: block_hash(),
      nonce: sequence("block_nonce", & &1),
      miner: build(:address),
      difficulty: Enum.random(1..100_000),
      total_difficulty: Enum.random(1..100_000),
      size: Enum.random(1..100_000),
      gas_limit: Enum.random(1..100_000),
      gas_used: Enum.random(1..100_000),
      timestamp: DateTime.utc_now(),
      refetch_needed: false
    }
    |> Map.merge(block_factory_chain_type_fields())
  end

  case @chain_type do
    :arbitrum ->
      defp block_factory_chain_type_fields() do
        %{
          send_count: Enum.random(1..100_000),
          send_root: block_hash(),
          l1_block_number: Enum.random(1..100_000)
        }
      end

    _ ->
      defp block_factory_chain_type_fields(), do: %{}
  end

  def contract_method_factory() do
    %ContractMethod{
      identifier: Base.decode16!("60fe47b1", case: :lower),
      abi: %{
        "constant" => false,
        "inputs" => [%{"name" => "x", "type" => "uint256"}],
        "name" => "set",
        "outputs" => [],
        "payable" => false,
        "stateMutability" => "nonpayable",
        "type" => "function"
      },
      type: "function"
    }
  end

  def block_hash do
    {:ok, block_hash} =
      "block_hash"
      |> sequence(& &1)
      |> Hash.Full.cast()

    block_hash
  end

  def block_number do
    sequence("block_number", & &1)
  end

  def block_second_degree_relation_factory do
    %Block.SecondDegreeRelation{
      uncle_hash: block_hash(),
      nephew: build(:block),
      index: 0
    }
  end

  def with_block(%Transaction{index: nil} = transaction) do
    with_block(transaction, insert(:block))
  end

  def with_block(transactions) when is_list(transactions) do
    block = insert(:block)
    with_block(transactions, block)
  end

  def with_block(%Transaction{} = transaction, %Block{} = block) do
    with_block(transaction, block, [])
  end

  # The `transaction.block` must be consensus.  Non-consensus blocks can only be associated with the
  # `transaction_forks`.
  def with_block(transactions, %Block{consensus: true} = block) when is_list(transactions) do
    Enum.map(transactions, &with_block(&1, block))
  end

  def with_block(%Transaction{index: nil} = transaction, collated_params) when is_list(collated_params) do
    block = insert(:block)
    with_block(transaction, block, collated_params)
  end

  def with_block(
        %Transaction{index: nil} = transaction,
        # The `transaction.block` must be consensus.  Non-consensus blocks can only be associated with the
        # `transaction_forks`.
        %Block{consensus: true, hash: block_hash, number: block_number, timestamp: timestamp},
        collated_params
      )
      when is_list(collated_params) do
    next_transaction_index = collated_params[:index] || block_hash_to_next_transaction_index(block_hash)

    cumulative_gas_used = collated_params[:cumulative_gas_used] || Enum.random(21_000..100_000)
    gas_used = collated_params[:gas_used] || Enum.random(21_000..100_000)
    status = Keyword.get(collated_params, :status, Enum.random([:ok, :error]))
    block_timestamp = Keyword.get(collated_params, :block_timestamp, timestamp)
    block_consensus = Keyword.get(collated_params, :block_consensus, true)

    error = (status == :error && collated_params[:error]) || nil

    transaction
    |> Transaction.changeset(%{
      block_hash: block_hash,
      block_number: block_number,
      cumulative_gas_used: cumulative_gas_used,
      from_address_hash: transaction.from_address_hash,
      to_address_hash: transaction.to_address_hash,
      error: error,
      gas_used: gas_used,
      index: next_transaction_index,
      status: status,
      block_timestamp: block_timestamp,
      block_consensus: block_consensus
    })
    |> Repo.update!()
    |> Repo.preload(:block)
  end

  @doc """
  Moves the transactions of one block to a new block with the same number and
  shifts their indexes by one, as a reorg may do.
  """
  def with_reorg([%Transaction{block_hash: block_hash, block_number: block_number} | _] = transactions) do
    Block |> Repo.get!(block_hash) |> Ecto.Changeset.change(consensus: false) |> Repo.update!()
    block = insert(:block, number: block_number)

    Enum.map(transactions, fn transaction ->
      transaction
      |> Transaction.changeset(%{block_hash: block.hash, index: Kernel.+(transaction.index, 1)})
      |> Repo.update!()
      |> Repo.preload(:block, force: true)
    end)
  end

  def with_contract_creation(%Transaction{} = transaction, %Address{hash: contract_address_hash}) do
    transaction
    |> Transaction.changeset(%{
      created_contract_address_hash: contract_address_hash
    })
    |> Repo.update!()
  end

  def data(sequence_name) do
    unpadded =
      sequence_name
      |> sequence(& &1)
      |> Integer.to_string(16)

    unpadded_length = String.length(unpadded)

    padded =
      case rem(unpadded_length, 2) do
        0 -> unpadded
        1 -> "0" <> unpadded
      end

    {:ok, data} = Data.cast("0x#{padded}")

    data
  end

  def pending_block_operation_factory do
    %PendingBlockOperation{}
  end

  def pending_transaction_operation_factory do
    %PendingTransactionOperation{}
  end

  def multichain_search_db_main_export_queue_factory do
    %MultichainSearchDb.MainExportQueue{
      hash: address_hash().bytes,
      hash_type: :address
    }
  end

  def multichain_search_db_export_balances_queue_factory do
    %MultichainSearchDb.BalancesExportQueue{
      address_hash: address_hash().bytes,
      token_contract_address_hash_or_native: "native"
    }
  end

  def multichain_search_db_export_counters_queue_factory do
    %MultichainSearchDb.CountersExportQueue{
      timestamp: DateTime.utc_now(),
      counter_type: :global,
      data: %{
        "daily_transactions_count" => 100,
        "total_transactions_count" => 10000,
        "total_addresses_count" => 5000
      }
    }
  end

  def internal_transaction_factory(attrs) do
    gas = Enum.random(21_000..100_000)
    gas_used = Enum.random(0..gas)

    all_attrs =
      attrs
      |> adjust_internal_transaction_addresses_attrs([:from_address, :to_address])
      |> adjust_internal_transaction_error_attr()

    %InternalTransaction{
      call_type: :delegatecall,
      gas: gas,
      gas_used: gas_used,
      input: %Data{bytes: <<1>>},
      output: %Data{bytes: <<2>>},
      # caller MUST supply `index`
      trace_address: nil,
      # caller MUST supply `transaction` because it can't be built lazily to allow overrides without creating an extra
      # transaction
      # caller MUST supply `block_hash` (usually the same as the transaction's)
      type: :call,
      value: sequence("internal_transaction_value", &Decimal.new(&1))
    }
    |> merge_attributes(all_attrs)
    |> evaluate_lazy_attributes()
  end

  def internal_transaction_create_factory(attrs) do
    gas = Enum.random(21_000..100_000)
    gas_used = Enum.random(0..gas)

    contract_code = Map.fetch!(contract_code_info(), :bytecode)

    all_attrs =
      attrs
      |> then(fn attrs ->
        Map.put(attrs, :to_address, Map.get(attrs, :to_address) || Map.get(attrs, :created_contract_address))
      end)
      |> adjust_internal_transaction_addresses_attrs(
        [:from_address, :created_contract_address, :to_address],
        contract_code
      )
      |> adjust_internal_transaction_error_attr()

    %InternalTransaction{
      created_contract_code: contract_code,
      gas: gas,
      gas_used: gas_used,
      # caller MUST supply `index`
      init: data(:internal_transaction_init),
      trace_address: nil,
      # caller MUST supply `transaction` because it can't be built lazily to allow overrides without creating an extra
      # transaction
      # caller MUST supply `block_hash` (usually the same as the transaction's)
      type: :create,
      value: sequence("internal_transaction_value", &Decimal.new(&1))
    }
    |> merge_attributes(all_attrs)
    |> evaluate_lazy_attributes()
  end

  def internal_transaction_selfdestruct_factory(attrs) do
    all_attrs =
      attrs
      |> adjust_internal_transaction_addresses_attrs([:from_address, :to_address])
      |> adjust_internal_transaction_error_attr()

    %InternalTransaction{
      from_address: build(:address),
      trace_address: nil,
      # caller MUST supply `transaction` because it can't be built lazily to allow overrides without creating an extra
      # transaction
      type: :selfdestruct,
      value: sequence("internal_transaction_value", &Decimal.new(&1))
    }
    |> merge_attributes(all_attrs)
    |> evaluate_lazy_attributes()
  end

  def transaction_error_factory do
    %TransactionError{
      message: "error_#{sequence("transaction_error_message", & &1)}"
    }
  end

  def log_factory(attrs) do
    block = build(:block)
    data = data(:log_data)

    all_attrs =
      attrs
      |> adjust_log_address_attrs()
      |> adjust_log_transaction_attrs()
      |> adjust_log_block_attrs()
      |> adjust_log_first_topic_attrs()
      |> adjust_log_data_attrs()

    %Log{
      block: block,
      block_hash: block.hash,
      block_number: block.number,
      data: data,
      compressed_data: data,
      first_topic: nil,
      fourth_topic: nil,
      index: sequence("log_index", & &1),
      second_topic: nil,
      third_topic: nil,
      transaction_index: transaction_index()
    }
    |> merge_attributes(all_attrs)
    |> evaluate_lazy_attributes()
  end

  defp adjust_log_address_attrs(attrs) do
    {address_related_attrs, other_attrs} = Map.split(attrs, [:address, :address_hash])

    address =
      case Map.get(address_related_attrs, :address, false) do
        nil ->
          nil

        false ->
          address_params = if hash = Map.get(address_related_attrs, :address_hash), do: %{hash: hash}, else: %{}

          case Map.get(address_params, :hash) && Repo.get_by(Address, hash: address_params.hash) do
            nil ->
              built_address = build(:address, address_params)
              insert(built_address)
              built_address

            _ ->
              build(:address, address_params)
          end

        address ->
          address
      end

    address_attrs = %{
      address: address,
      address_hash: address && address.hash,
      address_mapping: address && AddressIdToAddressHash.find_or_create(address.hash)
    }

    address_attrs
    |> Map.merge(address_related_attrs)
    |> Map.update!(:address_hash, &cast_log_virtual_field(Hash.Address, &1))
    |> Map.merge(other_attrs)
  end

  defp adjust_log_transaction_attrs(attrs) do
    transaction_attrs =
      case Map.get(attrs, :transaction) do
        %{hash: hash, index: index} when not is_nil(index) -> %{transaction_hash: hash, transaction_index: index}
        %{hash: hash} -> %{transaction_hash: hash}
        _ -> %{}
      end

    Map.merge(attrs, transaction_attrs)
  end

  # The `block` association fills `block_number` on insert, so the default block is dropped when `block_number` is
  # given explicitly or is taken from the collated transaction: otherwise the default block would override it.
  defp adjust_log_block_attrs(attrs) do
    block_attrs =
      case attrs do
        %{block: %{hash: block_hash, number: block_number}} ->
          %{block_hash: block_hash, block_number: block_number}

        %{block: nil} ->
          %{block_hash: nil}

        %{block_number: _} ->
          %{block: nil, block_hash: nil}

        %{transaction: %{block_number: block_number, block_hash: block_hash}} when not is_nil(block_number) ->
          %{block: nil, block_hash: block_hash, block_number: block_number}

        _ ->
          %{}
      end

    Map.merge(attrs, block_attrs)
  end

  defp adjust_log_first_topic_attrs(attrs) do
    first_topic_attrs =
      case Map.get(attrs, :first_topic) do
        nil ->
          %{}

        first_topic ->
          first_topic = cast_log_virtual_field(Hash.Full, first_topic)
          %{first_topic: first_topic, first_topic_id: LogFirstTopic.find_or_create(first_topic).id}
      end

    Map.merge(attrs, first_topic_attrs)
  end

  # `data` is a virtual field that `Explorer.Chain.Log.prepare_data/1` fills from `compressed_data`
  defp adjust_log_data_attrs(attrs) do
    case attrs do
      %{data: data} when not is_nil(data) ->
        data = cast_log_virtual_field(Data, data)

        attrs
        |> Map.put(:data, data)
        |> Map.put_new(:compressed_data, data)

      %{compressed_data: compressed_data} ->
        Map.put_new(attrs, :data, cast_log_virtual_field(Data, compressed_data))

      _ ->
        attrs
    end
  end

  defp cast_log_virtual_field(_type, nil), do: nil

  defp cast_log_virtual_field(type, value) do
    {:ok, casted_value} = type.cast(value)
    casted_value
  end

  def token_factory do
    %Token{
      name: "Infinite Token",
      symbol: "IT",
      total_supply: 1_000_000_000,
      decimals: 18,
      contract_address: build(:address),
      type: "ERC-20",
      cataloged: true,
      icon_url: sequence("https://example.com/icon"),
      fiat_value: 10.1,
      is_verified_via_admin_panel: false
    }
  end

  def token_ui_multiplier_change_factory do
    block = build(:block)

    %UIMultiplierChange{
      token: build(:token),
      block: block,
      block_number: block.number,
      log_index: sequence("token_ui_multiplier_change_log_index", & &1),
      old_multiplier: Decimal.new("1000000000000000000"),
      new_multiplier: Decimal.new("2000000000000000000"),
      effective_at: DateTime.utc_now()
    }
  end

  def unique_token_factory do
    Map.replace(token_factory(), :name, sequence("Infinite Token"))
  end

  def massive_block_factory do
    %MassiveBlock{
      number: block_number()
    }
  end

  def erc7984_token_factory do
    %Token{
      name: "Confidential Token",
      symbol: "CT",
      total_supply: 1_000_000_000,
      decimals: 18,
      contract_address: build(:address),
      type: "ERC-7984",
      cataloged: true
    }
  end

  def token_transfer_log_factory(attrs) do
    to_address = build(:address)
    from_address = build(:address)

    contract_code = Map.fetch!(contract_code_info(), :bytecode)
    token_address = insert(:contract_address, contract_code: contract_code)

    transaction = build(:transaction, to_address: token_address, from_address: from_address)

    log_params = %{
      first_topic: TokenTransfer.constant(),
      second_topic: zero_padded_address_hash_string(from_address.hash),
      third_topic: zero_padded_address_hash_string(to_address.hash),
      address_hash: token_address.hash,
      address: token_address,
      data: "0x0000000000000000000000000000000000000000000000000de0b6b3a7640000",
      transaction: transaction,
      transaction_index: transaction_index()
    }

    build(:log, Map.merge(log_params, attrs))
  end

  def token_transfer_log_with_transaction(%Log{} = log, %Transaction{} = transaction) do
    params = %{
      second_topic: zero_padded_address_hash_string(transaction.from_address.hash),
      transaction: transaction
    }

    struct!(log, params)
  end

  def token_transfer_log_with_to_address(%Log{} = log, %Address{} = to_address) do
    %Log{log | third_topic: zero_padded_address_hash_string(to_address.hash)}
  end

  def token_transfer_factory do
    log = build(:token_transfer_log)
    to_address_hash = address_hash_from_zero_padded_hash_string(log.third_topic)
    from_address_hash = address_hash_from_zero_padded_hash_string(log.second_topic)

    # `to_address` is the only thing that isn't created from the token_transfer_log_factory
    to_address = build(:address, hash: to_address_hash)
    from_address = build(:address, hash: from_address_hash)
    contract_code = Map.fetch!(contract_code_info(), :bytecode)

    token_address = insert(:contract_address, contract_code: contract_code)
    token = insert(:token, contract_address: token_address)
    block = build(:block)

    %TokenTransfer{
      block: block,
      amount: Decimal.new(1),
      block_number: block.number,
      from_address: from_address,
      to_address: to_address,
      token_contract_address: token_address,
      token_type: token.type,
      transaction: log.transaction,
      log_index: log.index,
      block_consensus: true
    }
  end

  def token_transfer_with_predefined_params_factory(%{log: log, block: block}) do
    to_address_hash = address_hash_from_zero_padded_hash_string(to_string(log.third_topic))
    from_address_hash = address_hash_from_zero_padded_hash_string(to_string(log.second_topic))

    # `to_address` is the only thing that isn't created from the token_transfer_log_factory
    to_address = build(:address, hash: to_address_hash)
    from_address = build(:address, hash: from_address_hash)

    token = insert(:token, contract_address: log.address)

    %TokenTransfer{
      block: block,
      amount: Decimal.new(1),
      block_number: block.number,
      from_address: from_address,
      to_address: to_address,
      token_contract_address: log.address,
      token_type: token.type,
      transaction: log.transaction,
      log_index: log.index,
      block_consensus: true
    }
  end

  def erc7984_token_transfer_log_factory(attrs) do
    from_address = build(:address)
    to_address = build(:address)
    token_address = insert(:contract_address)
    transaction = build(:transaction)

    # ConfidentialTransfer(address indexed from, address indexed to, bytes32 indexed amount)
    # Event signature: 0x67500e8d0ed826d2194f514dd0d8124f35648ab6e3fb5e6ed867134cffe661e9
    amount_pointer =
      sequence("erc7984_amount_pointer", &("0x" <> String.pad_leading(Integer.to_string(&1, 16), 64, "0")))

    log_params = %{
      first_topic: "0x67500e8d0ed826d2194f514dd0d8124f35648ab6e3fb5e6ed867134cffe661e9",
      second_topic: zero_padded_address_hash_string(from_address.hash),
      third_topic: zero_padded_address_hash_string(to_address.hash),
      fourth_topic: amount_pointer,
      address_hash: token_address.hash,
      address: token_address,
      data: "0x",
      transaction: transaction
    }

    build(:log, Map.merge(log_params, attrs))
  end

  def erc7984_token_transfer_factory do
    log = build(:erc7984_token_transfer_log)
    to_address_hash = address_hash_from_zero_padded_hash_string(log.third_topic)
    from_address_hash = address_hash_from_zero_padded_hash_string(log.second_topic)

    to_address = build(:address, hash: to_address_hash)
    from_address = build(:address, hash: from_address_hash)

    _token = insert(:erc7984_token, contract_address: log.address)
    block = build(:block)

    %TokenTransfer{
      block: block,
      amount: nil,
      block_number: block.number,
      from_address: from_address,
      to_address: to_address,
      token_contract_address: log.address,
      token_type: "ERC-7984",
      transaction: log.transaction,
      log_index: log.index,
      token_ids: nil,
      block_consensus: true
    }
  end

  def market_history_factory do
    %MarketHistory{
      closing_price: price(),
      opening_price: price(),
      date: Date.utc_today()
    }
  end

  def emission_reward_factory do
    # Generate ranges like 1 - 10,000; 10,001 - 20,000, 20,001 - 30,000; etc
    x = sequence("block_range", & &1)
    lower = x * Kernel.+(10_000, 1)
    upper = Kernel.+(lower, 9_999)

    wei_per_ether = Decimal.new(1_000_000_000_000_000_000)

    reward_multiplier =
      1..5
      |> Enum.random()
      |> Decimal.new()

    reward = Decimal.mult(reward_multiplier, wei_per_ether)

    %EmissionReward{
      block_range: %Range{from: lower, to: upper},
      reward: reward
    }
  end

  def reward_factory do
    %Reward{
      address_hash: build(:address).hash,
      address_type: :validator,
      block_hash: build(:block).hash,
      reward: Decimal.new(3)
    }
  end

  def transaction_factory do
    %Transaction{
      from_address: build(:address),
      fhe_operations_count: 0,
      gas: Enum.random(21_000..100_000),
      gas_price: Enum.random(10..99) * 1_000_000_00,
      hash: transaction_hash(),
      input: transaction_input(),
      nonce: Enum.random(1..1_000),
      r: sequence(:transaction_r, & &1),
      s: sequence(:transaction_s, & &1),
      to_address: build(:address),
      v: Enum.random(27..30),
      value: Enum.random(1..100_000),
      block_timestamp: DateTime.utc_now()
    }
    |> Map.merge(transaction_factory_chain_type_fields())
  end

  case @chain_type do
    :arbitrum ->
      defp transaction_factory_chain_type_fields() do
        %{
          gas_used_for_l1: Enum.random(1..100_000)
        }
      end

    _ ->
      defp transaction_factory_chain_type_fields(), do: %{}
  end

  def transaction_to_verified_contract_factory do
    smart_contract = build(:smart_contract)

    address = %Address{
      hash: address_hash(),
      verified: true,
      contract_code: contract_code_info().bytecode,
      smart_contract: smart_contract
    }

    input_data =
      "set(uint)"
      |> ABI.encode([50])
      |> Base.encode16(case: :lower)

    build(:transaction, to_address: address, input: "0x" <> input_data)
  end

  def user_operation_factory do
    %UserOperation{
      hash: user_operation_hash(),
      sender_address: build(:address),
      entry_point_address: build(:address),
      entry_point_version: "v0.7",
      call_data: "0x",
      bundle_index: 0,
      index: 0,
      user_logs_start_index: 0,
      user_logs_count: 0,
      status: true,
      gas_price: Decimal.new(10),
      gas_used: Decimal.new(100)
    }
  end

  def user_operation_hash do
    {:ok, user_operation_hash} =
      "user_operation_hash"
      |> sequence(& &1)
      |> Hash.Full.cast()

    user_operation_hash
  end

  def transaction_hash do
    {:ok, transaction_hash} =
      "transaction_hash"
      |> sequence(& &1)
      |> Hash.Full.cast()

    transaction_hash
  end

  def transaction_index do
    sequence("transaction_index", & &1)
  end

  def transaction_input do
    data(:transaction_input)
  end

  def transaction_fork_factory do
    %Transaction.Fork{
      hash: transaction_hash(),
      index: 0,
      uncle_hash: block_hash()
    }
  end

  def signed_authorization_factory do
    %SignedAuthorization{
      transaction: build(:transaction),
      index: 0,
      chain_id: 0,
      address: address_hash(),
      nonce: 0,
      r: 0,
      s: 0,
      v: 0,
      authority: address_hash(),
      status: nil
    }
  end

  def smart_contract_factory do
    contract_code_info = contract_code_info()

    {:ok, data} = Explorer.Chain.Data.cast(contract_code_info.bytecode)
    bytecode_md5 = Helper.md5(data.bytes)

    %SmartContract{
      address_hash: insert(:address, contract_code: contract_code_info.bytecode, verified: true).hash,
      compiler_version: contract_code_info.version,
      name: contract_code_info.name,
      contract_source_code: contract_code_info.source_code,
      optimization: contract_code_info.optimized,
      abi: contract_code_info.abi,
      contract_code_md5: bytecode_md5,
      verified_via_sourcify: Enum.random([true, false]),
      language: Enum.random([:solidity, :vyper]),
      verified_via_eth_bytecode_db: Enum.random([true, false]),
      verified_via_verifier_alliance: Enum.random([true, false])
    }
  end

  def smart_contract_additional_source_factory do
    %SmartContractAdditionalSource{}
  end

  def unique_smart_contract_factory do
    Map.replace(smart_contract_factory(), :name, sequence("SimpleStorage"))
  end

  def proxy_implementation_factory do
    %Implementation{}
  end

  def token_instance_factory do
    %Instance{
      token_contract_address_hash: insert(:token).contract_address_hash,
      token_id: sequence("token_id", & &1),
      metadata: %{
        "key" => sequence("value"),
        "image_url" => sequence("image_url"),
        "animation_url" => sequence("image_url"),
        "external_url" => sequence("https://example.com/external_url")
      },
      error: nil,
      owner_address_hash: insert(:address).hash
    }
  end

  def log_index_factory do
    %{
      log_index: sequence("token_id", & &1)
    }
  end

  def token_balance_factory do
    %TokenBalance{
      address: build(:address),
      token_contract_address_hash: insert(:token).contract_address_hash,
      block_number: block_number(),
      value: Enum.random(1..100_000),
      value_fetched_at: DateTime.utc_now(),
      token_type: "ERC-20"
    }
  end

  def address_coin_balance_factory do
    %CoinBalance{
      address: insert(:address),
      block_number: insert(:block).number,
      value: Enum.random(1..100_000_000),
      value_fetched_at: DateTime.utc_now()
    }
  end

  def address_current_token_balance_factory do
    %CurrentTokenBalance{
      address: build(:address),
      token_contract_address_hash: insert(:token).contract_address_hash,
      block_number: block_number(),
      value: Enum.random(1..100_000),
      value_fetched_at: DateTime.utc_now()
    }
  end

  def address_current_token_balance_with_token_id_factory do
    {token_type, token_id} =
      Enum.random([
        {"ERC-20", nil},
        {"ERC-721", nil},
        {"ERC-1155", Enum.random(1..100_000)},
        {"ERC-404", nil},
        {"ERC-404", Enum.random(1..100_000)}
      ])

    %CurrentTokenBalance{
      address: build(:address),
      token_contract_address_hash: insert(:token, type: token_type).contract_address_hash,
      block_number: block_number(),
      value: Enum.random(1_000_000_000_000_000_000..10_000_000_000_000_000_000),
      value_fetched_at: DateTime.utc_now(),
      token_id: token_id,
      token_type: token_type
    }
  end

  def address_current_token_balance_with_token_id_and_fixed_token_type_factory(%{
        token_type: token_type,
        address: address,
        token_id: token_id,
        token_contract_address_hash: token_contract_address_hash,
        value: value
      }) do
    %CurrentTokenBalance{
      address: address,
      token_contract_address_hash: token_contract_address_hash,
      block_number: block_number(),
      value: value,
      value_fetched_at: DateTime.utc_now(),
      token_id: token_id,
      token_type: token_type
    }
  end

  def address_current_token_balance_with_token_id_and_fixed_token_type_factory(%{
        token_type: token_type,
        address: address,
        token_id: token_id,
        token_contract_address_hash: token_contract_address_hash
      }) do
    %CurrentTokenBalance{
      address: address,
      token_contract_address_hash: token_contract_address_hash,
      block_number: block_number(),
      value: Enum.random(1_000_000_000_000_000_000..10_000_000_000_000_000_000),
      value_fetched_at: DateTime.utc_now(),
      token_id: token_id,
      token_type: token_type
    }
  end

  def address_current_token_balance_with_token_id_and_fixed_token_type_factory(%{
        token_type: token_type,
        address: address,
        token_id: token_id
      }) do
    %CurrentTokenBalance{
      address: address,
      token_contract_address_hash: insert(:token, type: token_type).contract_address_hash,
      block_number: block_number(),
      value: Enum.random(1_000_000_000_000_000_000..10_000_000_000_000_000_000),
      value_fetched_at: DateTime.utc_now(),
      token_id: token_id,
      token_type: token_type
    }
  end

  defp adjust_internal_transaction_addresses_attrs(attrs, addresses_fields, contract_code \\ nil) do
    hash_fields = Enum.map(addresses_fields, &String.to_existing_atom("#{&1}_hash"))
    {address_related_attrs, other_attrs} = Map.split(attrs, addresses_fields ++ hash_fields)

    addresses_fields
    |> Enum.reduce(address_related_attrs, fn address_field, acc ->
      hash_field = String.to_existing_atom("#{address_field}_hash")

      additional_fields =
        case address_field do
          :created_contract_address -> %{contract_code: contract_code}
          _ -> %{}
        end

      address =
        case Map.has_key?(acc, address_field) && Map.get(acc, address_field) do
          nil ->
            nil

          false ->
            address_params =
              Map.merge(additional_fields, if(hash = Map.get(acc, hash_field), do: %{hash: hash}, else: %{}))

            case Map.get(address_params, :hash) && Repo.get_by(Address, hash: address_params.hash) do
              nil ->
                built_address = build(:address, address_params)
                insert(built_address)
                built_address

              _ ->
                build(:address, address_params)
            end

          address ->
            address
        end

      Map.merge(acc, %{
        address_field => address,
        hash_field => address && address.hash,
        :"#{address_field}_mapping" => address && AddressIdToAddressHash.find_or_create(address.hash)
      })
    end)
    |> Map.merge(other_attrs)
  end

  defp adjust_internal_transaction_error_attr(attrs) do
    case Map.get(attrs, :error) do
      nil -> attrs
      error -> Map.put(attrs, :error_id, Map.get(attrs, :error_id) || TransactionError.find_or_create(error))
    end
  end

  defp block_hash_to_next_transaction_index(block_hash) do
    import Kernel, except: [+: 2]

    Repo.one!(
      from(
        transaction in Transaction,
        select: coalesce(max(transaction.index), -1) + 1,
        where: transaction.block_hash == ^block_hash
      )
    )
  end

  defp price do
    1..10_000
    |> Enum.random()
    |> Decimal.new()
    |> Decimal.div(Decimal.new(100))
  end

  defp zero_padded_address_hash_string(%Explorer.Chain.Hash{byte_count: 20} = hash) do
    "0x" <> hash_string = Explorer.Chain.Hash.to_string(hash)
    "0x000000000000000000000000" <> hash_string
  end

  defp address_hash_from_zero_padded_hash_string("0x000000000000000000000000" <> hash_string) do
    {:ok, hash} = Explorer.Chain.Hash.cast(Explorer.Chain.Hash.Address, "0x" <> hash_string)
    hash
  end

  def user_factory do
    username = sequence("user", &"user#{&1}")

    %User{
      username: username,
      password_hash: Bcrypt.hash_pwd_salt("password"),
      contacts: [
        %UserContact{
          email: "#{username}@blockscout",
          primary: true,
          verified: true
        }
      ]
    }
  end

  def administrator_factory do
    %Administrator{
      role: "owner",
      user: build(:user)
    }
  end

  def missing_block_range_factory do
    %MissingBlockRange{
      from_number: 1,
      to_number: 0
    }
  end

  def missing_balance_of_token_factory do
    %MissingBalanceOfToken{
      token_contract_address_hash: insert(:token).contract_address_hash,
      block_number: block_number()
    }
  end

  def withdrawal_factory(attrs) do
    block = Map.get_lazy(attrs, :block, fn -> build(:block) end)
    address = Map.get_lazy(attrs, :address, fn -> build(:address) end)

    %Withdrawal{
      index: withdrawal_index(),
      validator_index: withdrawal_validator_index(),
      amount: Enum.random(1..100_000),
      block: block,
      block_hash: block.hash,
      address: address,
      address_hash: address.hash
    }
    |> struct!(withdrawal_factory_chain_type_fields(block))
    |> merge_attributes(attrs)
  end

  if @chain_type == :bera do
    defp withdrawal_factory_chain_type_fields(block), do: %{block_number: block.number}
  else
    defp withdrawal_factory_chain_type_fields(_block), do: %{}
  end

  def withdrawal_index do
    sequence("withdrawal_index", & &1)
  end

  def withdrawal_validator_index do
    sequence("withdrawal_validator_index", & &1)
  end

  def blob_factory do
    kzg_commitment = data(:kzg_commitment)

    %Blob{
      hash: Blob.hash(kzg_commitment.bytes),
      blob_data: data(:blob_data),
      kzg_commitment: kzg_commitment,
      kzg_proof: data(:kzg_proof)
    }
  end

  def blob_transaction_factory do
    %BlobTransaction{
      hash: insert(:transaction) |> with_block() |> Map.get(:hash),
      max_fee_per_blob_gas: Decimal.new(1_000_000_000),
      blob_gas_price: Decimal.new(1_000_000_000),
      blob_gas_used: Decimal.new(131_072),
      blob_versioned_hashes: []
    }
  end

  def op_output_root_factory do
    %OutputRoot{
      l2_output_index: op_output_root_l2_output_index(),
      l2_block_number: insert(:block) |> Map.get(:number),
      l1_transaction_hash: transaction_hash(),
      l1_timestamp: DateTime.utc_now(),
      l1_block_number: op_output_root_l1_block_number(),
      output_root: op_output_root_hash()
    }
  end

  def op_deposit_factory do
    block = insert(:block)
    gas_used = Enum.random(21_000..100_000)

    l2_transaction =
      insert(
        :transaction,
        block_number: block.number,
        block_hash: block.hash,
        cumulative_gas_used: gas_used,
        gas_used: gas_used,
        index: 0,
        status: :ok
      )

    %OptimismDeposit{
      l1_block_number: block_number(),
      l1_block_timestamp: DateTime.utc_now(),
      l1_transaction_hash: transaction_hash(),
      l1_transaction_origin: address_hash(),
      l2_transaction_hash: l2_transaction.hash,
      l2_transaction: l2_transaction
    }
  end

  def db_migration_status_factory do
    %MigrationStatus{
      migration_name: nil,
      status: "started",
      meta: nil
    }
  end

  defp op_output_root_l2_output_index do
    sequence("op_output_root_l2_output_index", & &1)
  end

  defp op_output_root_l1_block_number do
    sequence("op_output_root_l1_block_number", & &1)
  end

  defp op_output_root_hash do
    {:ok, hash} =
      "op_output_root_hash"
      |> sequence(& &1)
      |> Hash.Full.cast()

    hash
  end

  def scroll_bridge_factory do
    %ScrollBridge{
      type: :deposit,
      index: sequence("scroll_bridge_index", & &1),
      l1_transaction_hash: transaction_hash(),
      l2_transaction_hash: transaction_hash(),
      amount: Enum.random(1..100_000),
      block_number: block_number(),
      block_timestamp: DateTime.utc_now(),
      message_hash: transaction_hash()
    }
  end

  def scroll_batch_factory do
    %ScrollBatch{
      number: sequence("scroll_batch_index", & &1),
      commit_transaction_hash: transaction_hash(),
      commit_block_number: block_number(),
      commit_timestamp: DateTime.utc_now(),
      bundle_id: 0,
      container: :in_calldata
    }
  end

  def scroll_batch_bundle_factory do
    %ScrollBatchBundle{
      final_batch_number: 50,
      finalize_transaction_hash: transaction_hash(),
      finalize_block_number: block_number(),
      finalize_timestamp: DateTime.utc_now()
    }
  end

  def random_bool, do: Enum.random([true, false])

  def celo_epoch_factory do
    %CeloEpoch{
      number: sequence("celo_epoch_number", & &1),
      fetched?: false,
      start_block_number: nil,
      end_block_number: nil,
      start_processing_block_hash: nil,
      end_processing_block_hash: nil
    }
  end

  def celo_aggregated_election_reward_factory do
    %CeloAggregatedElectionReward{
      epoch_number: sequence("celo_aggregated_election_reward_epoch_number", & &1),
      type: Enum.random(CeloElectionReward.types()),
      sum: Enum.random(1..100_000),
      count: Enum.random(0..100)
    }
  end

  def celo_election_reward_factory do
    %CeloElectionReward{
      amount: Enum.random(1..100_000),
      type: Enum.random(CeloElectionReward.types()),
      epoch_number: sequence("celo_election_reward_epoch_number", & &1),
      account_address_hash: insert(:address).hash,
      associated_account_address_hash: insert(:address).hash
    }
  end

  def validator_stability_factory do
    address = insert(:address)

    %ValidatorStability{
      address_hash: address.hash,
      state: Enum.random(0..2),
      blocks_validated: Enum.random(0..100)
    }
  end

  def validator_blackfort_factory do
    address = insert(:address)

    %ValidatorBlackfort{
      address_hash: address.hash,
      name: sequence("validator_blackfort_name", &"Validator #{&1}"),
      commission: Enum.random(0..10_000),
      self_bonded_amount: Decimal.new(Enum.random(0..1_000_000)),
      delegated_amount: Decimal.new(Enum.random(0..1_000_000)),
      slashing_status_is_slashed: false,
      slashing_status_by_block: nil,
      slashing_status_multiplier: nil
    }
  end

  def zilliqa_staker_factory do
    control_address = insert(:address)
    reward_address = insert(:address)
    signing_address = insert(:address)

    block = insert(:block)

    %ZilliqaStaker{
      bls_public_key: zilliqa_bls_public_key(),
      index: sequence(:zilliqa_staker_index, & &1),
      control_address_hash: control_address.hash,
      reward_address_hash: reward_address.hash,
      signing_address_hash: signing_address.hash,
      added_at_block_number: block.number,
      stake_updated_at_block_number: block.number,
      balance: Decimal.new(1_000_000)
    }
  end

  def zilliqa_bls_public_key do
    {:ok, bls_public_key} =
      :zilliqa_bls_public_key
      |> sequence(& &1)
      |> BLSPublicKey.cast()

    to_string(bls_public_key)
  end

  def withdrawal_log_factory(params) do
    weth_log(TokenTransfer.weth_withdrawal_signature(), params)
  end

  def deposit_log_factory(params) do
    weth_log(TokenTransfer.weth_deposit_signature(), params)
  end

  defp weth_log(first_topic, %{
         from_address: from_address,
         token_contract_address: token_contract_address,
         amount: amount,
         transaction: transaction,
         block: block
       }) do
    data = "0x" <> (Integer.to_string(amount, 16) |> String.downcase() |> String.pad_leading(64, "0"))

    log_params = %{
      address: token_contract_address,
      address_hash: token_contract_address.hash,
      block: block,
      block_number: block.number,
      data: data,
      first_topic: first_topic,
      second_topic: zero_padded_address_hash_string(from_address.hash),
      third_topic: nil,
      fourth_topic: nil,
      index: sequence("log_index", & &1),
      transaction: transaction,
      transaction_index: transaction.index
    }

    build(:log, log_params)
  end

  def event_notification_factory do
    %EventNotification{
      data: "test_data",
      inserted_at: DateTime.utc_now()
    }
  end

  def scam_badge_to_address_factory do
    %ScamBadgeToAddress{
      address_hash: insert(:address).hash
    }
  end

  def internal_transaction_delete_queue_factory do
    %DeleteQueue{
      block_number: block_number()
    }
  end

  @beacon_deposit_abi ABI.parse_specification(
                        [
                          %{
                            "anonymous" => false,
                            "inputs" => [
                              %{
                                "indexed" => false,
                                "internalType" => "bytes",
                                "name" => "pubkey",
                                "type" => "bytes"
                              },
                              %{
                                "indexed" => false,
                                "internalType" => "bytes",
                                "name" => "withdrawal_credentials",
                                "type" => "bytes"
                              },
                              %{
                                "indexed" => false,
                                "internalType" => "bytes",
                                "name" => "amount",
                                "type" => "bytes"
                              },
                              %{
                                "indexed" => false,
                                "internalType" => "bytes",
                                "name" => "signature",
                                "type" => "bytes"
                              },
                              %{
                                "indexed" => false,
                                "internalType" => "bytes",
                                "name" => "index",
                                "type" => "bytes"
                              }
                            ],
                            "name" => "DepositEvent",
                            "type" => "event"
                          }
                        ],
                        include_events?: true
                      )
                      |> List.first()

  def beacon_deposit_log_factory(attrs) do
    pubkey_raw = Map.get(attrs, :deposit_pubkey, sequence("beacon_deposit_pubkey", &<<&1::384>>))

    withdrawal_credentials_raw =
      Map.get(
        attrs,
        :deposit_withdrawal_credentials,
        sequence("beacon_deposit_withdrawal_credentials", &<<&1::256>>)
      )

    amount = Map.get(attrs, :deposit_amount, sequence("beacon_deposit_amount", & &1))
    signature_raw = Map.get(attrs, :deposit_signature, sequence("beacon_deposit_signature", &<<&1::768>>))
    index = Map.get_lazy(attrs, :deposit_index, fn -> sequence("beacon_deposit_index", & &1) end)

    <<_::bytes-4, data_raw::binary>> =
      ABI.TypeEncoder.encode(
        [
          pubkey_raw,
          withdrawal_credentials_raw,
          <<amount::unsigned-little-64>>,
          signature_raw,
          <<index::unsigned-little-64>>
        ],
        @beacon_deposit_abi
      )

    build(
      :log,
      Map.merge(
        %{
          first_topic: "0x649BBC62D0E31342AFEA4E5CD82D4049E7E1EE912FC0889AA790803BE39038C5",
          second_topic: nil,
          third_topic: nil,
          fourth_topic: nil,
          data: %Data{bytes: data_raw},
          compressed_data: %Data{bytes: data_raw}
        },
        attrs
        |> Map.drop([
          :deposit_pubkey,
          :deposit_withdrawal_credentials,
          :deposit_amount,
          :deposit_signature,
          :deposit_index
        ])
      )
    )
  end

  def beacon_deposit_factory do
    pubkey_raw = sequence("beacon_deposit_pubkey", &<<&1::384>>)
    withdrawal_credentials_raw = sequence("beacon_deposit_withdrawal_credentials", &<<&1::256>>)
    amount = sequence("beacon_deposit_amount", & &1)
    signature_raw = sequence("beacon_deposit_signature", &<<&1::768>>)
    index = sequence("beacon_deposit_index", & &1)

    log =
      insert(:beacon_deposit_log,
        deposit_pubkey: pubkey_raw,
        deposit_withdrawal_credentials: withdrawal_credentials_raw,
        deposit_amount: amount,
        deposit_signature: signature_raw,
        deposit_index: index
      )

    block = insert(:block)
    transaction = insert(:transaction) |> with_block(block)

    %Deposit{
      pubkey: %Data{bytes: pubkey_raw},
      withdrawal_credentials: %Data{bytes: withdrawal_credentials_raw},
      amount: amount |> Decimal.new() |> Wei.from(:wei),
      signature: %Data{bytes: signature_raw},
      index: index,
      block_number: transaction.block.number,
      block_timestamp: transaction.block.timestamp,
      log_index: log.index,
      status: :pending,
      from_address: insert(:address),
      block: transaction.block,
      transaction: transaction
    }
  end

  def fhe_operation_factory do
    transaction = insert(:transaction) |> with_block()
    block = transaction.block
    caller = insert(:address)

    %FheOperation{
      transaction_hash: transaction.hash,
      log_index: sequence("fhe_operation_log_index", & &1),
      block_hash: block.hash,
      block_number: block.number,
      operation: sequence("fhe_operation", fn i -> "FheAdd#{i}" end),
      operation_type: "arithmetic",
      fhe_type: "Uint8",
      is_scalar: false,
      hcu_cost: sequence("fhe_operation_hcu_cost", fn i -> Kernel.+(100, i) end),
      hcu_depth: sequence("fhe_operation_hcu_depth", fn i -> Kernel.+(1, rem(i, 5)) end),
      caller: caller.hash,
      result_handle: sequence("fhe_operation_result_handle", &<<&1::256>>),
      input_handles: %{
        "lhs" => "0x" <> Base.encode16(<<1::256>>, case: :lower),
        "rhs" => "0x" <> Base.encode16(<<2::256>>, case: :lower)
      }
    }
  end

  def migration_status_factory do
    %MigrationStatus{
      migration_name: sequence("migration_", &"migration_#{&1}"),
      status: "started",
      meta: nil
    }
  end

  # The identifier of this table is a plain integer, and no database sequence gives
  # it. The indexer takes the highest identifier of the table and adds one. The counter
  # of the factory does not count the rows which the indexer wrote. Thus this counter
  # gives an identifier which a row holds already. Therefore the factory uses the rule
  # of the indexer. A test which seeds a lifecycle transaction after a run of the
  # indexer needs this rule.
  def arbitrum_lifecycle_transaction_factory do
    %ArbitrumLifecycleTransaction{
      id: next_arbitrum_lifecycle_transaction_id(),
      hash: transaction_hash(),
      block_number: block_number(),
      timestamp: DateTime.utc_now(),
      status: :finalized
    }
  end

  defp next_arbitrum_lifecycle_transaction_id do
    Kernel.+(Repo.aggregate(ArbitrumLifecycleTransaction, :max, :id) || 0, 1)
  end

  def arbitrum_l1_batch_factory do
    lifecycle_tx = insert(:arbitrum_lifecycle_transaction)
    start = Enum.random(1..100_000)

    %ArbitrumL1Batch{
      number: sequence("arbitrum_l1_batch_number", & &1),
      transactions_count: Enum.random(1..100),
      start_block: start,
      end_block: Kernel.+(start, 10),
      before_acc: block_hash(),
      after_acc: block_hash(),
      commitment_id: lifecycle_tx.id
    }
  end

  def zksync_lifecycle_transaction_factory do
    %ZkSyncLifecycleTransaction{
      id: sequence("zksync_lifecycle_tx_id", & &1, start_at: 1),
      hash: transaction_hash(),
      timestamp: DateTime.utc_now()
    }
  end

  def zksync_transaction_batch_factory do
    start_block = Enum.random(1..100_000)

    %ZkSyncTransactionBatch{
      number: sequence("zksync_transaction_batch_number", & &1),
      timestamp: DateTime.utc_now(),
      l1_transaction_count: Enum.random(0..50),
      l2_transaction_count: Enum.random(0..100),
      root_hash: block_hash(),
      l1_gas_price: %Wei{value: Decimal.new(Enum.random(1..1_000_000_000))},
      l2_fair_gas_price: %Wei{value: Decimal.new(Enum.random(1..1_000_000_000))},
      start_block: start_block,
      end_block: Kernel.+(start_block, 10)
    }
  end

  def arbitrum_message_factory do
    %ArbitrumMessage{
      direction: :to_l2,
      message_id: sequence("arbitrum_message_id", & &1, start_at: 1),
      originator_address: address_hash(),
      originating_transaction_hash: transaction_hash(),
      origination_timestamp: DateTime.utc_now(),
      originating_transaction_block_number: block_number(),
      completion_transaction_hash: transaction_hash(),
      status: :relayed
    }
  end

  # Pure association factory — callers must supply `:batch_number` and `:block_number`
  # as overrides referencing existing records. Both are required foreign keys on
  # `Explorer.Chain.Arbitrum.BatchBlock`, so `insert(:arbitrum_batch_block)` without
  # overrides will raise.
  def arbitrum_batch_block_factory do
    %ArbitrumBatchBlock{}
  end

  # Pure association factory — callers must supply `:batch_number` and `:transaction_hash`
  # as overrides referencing existing records. Both are required foreign keys on
  # `Explorer.Chain.Arbitrum.BatchTransaction`, so `insert(:arbitrum_batch_transaction)`
  # without overrides will raise.
  def arbitrum_batch_transaction_factory do
    %ArbitrumBatchTransaction{}
  end

  # A confirmation of the rollup blocks up to `top`. Callers must supply `:top`.
  # The factory always inserts a lifecycle transaction for the confirmation,
  # because ExMachina runs the factory body before it applies the overrides. An
  # override `:confirmation_id` replaces the inserted id, and the inserted
  # transaction stays in the database unused.
  def arbitrum_rollup_block_confirmation_factory do
    %ArbitrumRollupBlockConfirmation{
      confirmation_id: insert(:arbitrum_lifecycle_transaction).id
    }
  end
end
