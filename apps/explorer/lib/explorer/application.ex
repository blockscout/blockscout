# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Application do
  @moduledoc """
  This is the Application module for Explorer.
  """

  use Application

  alias Explorer.{Admin, Helper}

  alias Explorer.Chain.Cache.{
    Accounts,
    BackgroundMigrations,
    BlockNumber,
    Blocks,
    ChainId,
    GasPriceOracle,
    MinMissingBlockNumber,
    StateChanges,
    Transactions,
    Uncles
  }

  alias Explorer.Chain.Cache.Counters.{
    AddressesAggregates,
    AddressTabsElementsCount,
    BlocksCount,
    PendingBlockOperationCount,
    PendingTransactionOperationCount,
    TransactionsCount
  }

  alias Explorer.Chain.Cache.AddressTags, as: AddressTagsCache
  alias Explorer.Chain.Cache.ContractMethods, as: ContractMethodsCache
  alias Explorer.Chain.Supply.RSK

  alias Explorer.Market.MarketHistoryCache
  alias Explorer.MicroserviceInterfaces.{HttpClient, MultichainSearch}
  alias Explorer.Prometheus.Instrumenter
  alias Explorer.Repo.PrometheusLogger
  alias Explorer.Stats.HotSmartContractsCache
  alias Explorer.Utility.AddressIdToAddressHash.Cache, as: AddressIdToAddressHashCache
  alias Explorer.Utility.Hammer
  alias Oban.Telemetry, as: ObanTelemetry
  alias Utils.ConfigHelper

  @impl Application
  def start(_type, _args) do
    PrometheusLogger.setup()
    Instrumenter.setup()

    if Application.get_env(:explorer, Oban, [])[:enabled] && Explorer.mode() in [:api, :all] do
      ObanTelemetry.attach_default_logger()
    end

    :telemetry.attach(
      "prometheus-ecto",
      [:explorer, :repo, :query],
      &PrometheusLogger.handle_event/4,
      %{}
    )

    children = children()

    opts = [strategy: :one_for_one, name: Explorer.Supervisor, max_restarts: 1_000]

    if Application.get_env(:nft_media_handler, :standalone_media_worker?) do
      Supervisor.start_link([libcluster()] |> List.flatten(), opts)
    else
      Supervisor.start_link(children, opts)
    end
  end

  # The child list of the supervision tree for the current mode, exposed so a
  # test can check that every entry is something a supervisor accepts. The
  # mode- and chain-type-dependent helpers return `[]` for children that do not
  # apply, and a bare `[]` crashes the supervisor unless the list holding it is
  # flattened first — so those helpers belong in `configurable_children/0`.
  @doc false
  @spec children() :: [Supervisor.child_spec() | {module(), term()} | module()]
  def children do
    base_children() ++ configurable_children()
  end

  # Children to start in all environments
  defp base_children do
    [
      Explorer.Repo,
      Explorer.Repo.Replica1,
      Explorer.Vault,
      Supervisor.child_spec({SpandexDatadog.ApiServer, datadog_opts()}, id: SpandexDatadog.ApiServer),
      Supervisor.child_spec({Task.Supervisor, name: Explorer.HistoryTaskSupervisor},
        id: Explorer.HistoryTaskSupervisor
      ),
      Supervisor.child_spec({Task.Supervisor, name: Explorer.MarketTaskSupervisor},
        id: Explorer.MarketTaskSupervisor
      ),
      Supervisor.child_spec({Task.Supervisor, name: Explorer.GenesisDataTaskSupervisor},
        id: GenesisDataTaskSupervisor
      ),
      Supervisor.child_spec({Task.Supervisor, name: Explorer.TaskSupervisor}, id: Explorer.TaskSupervisor),
      Supervisor.child_spec({Task.Supervisor, name: Explorer.LookUpSmartContractSourcesTaskSupervisor},
        id: LookUpSmartContractSourcesTaskSupervisor
      ),
      Supervisor.child_spec({Task.Supervisor, name: Explorer.WETHMigratorSupervisor}, id: WETHMigratorSupervisor),
      {Registry, keys: :duplicate, name: Registry.ChainEvents, id: Registry.ChainEvents},
      Explorer.Chain.Cache.Propagator,
      Accounts,
      AddressesAggregates,
      BackgroundMigrations,
      BlocksCount,
      BlockNumber,
      Blocks,
      ChainId,
      GasPriceOracle,
      PendingBlockOperationCount,
      PendingTransactionOperationCount,
      TransactionsCount,
      StateChanges,
      Transactions,
      Uncles,
      AddressTabsElementsCount,
      con_cache_child_spec(MarketHistoryCache.cache_name()),
      con_cache_child_spec(HotSmartContractsCache.cache_name(),
        ttl_check_interval: :timer.seconds(1),
        global_ttl: :infinity
      ),
      con_cache_child_spec(RSK.cache_name(), ttl_check_interval: :timer.minutes(1), global_ttl: :timer.minutes(30)),
      con_cache_child_spec(ContractMethodsCache.cache_name(),
        ttl_check_interval: :timer.minutes(1),
        global_ttl: :infinity
      ),
      {Redix, redix_opts()},
      {Explorer.Utility.ReplicaAccessibilityManager, []},
      :hackney_pool.child_spec(:default,
        recv_timeout: 60_000,
        timeout: 60_000,
        max_connections: Application.get_env(:explorer, :hackney_default_pool_size)
      ),
      Explorer.Promo.Autoscout
    ] ++ HttpClient.pool_child_specs()
  end

  defp configurable_children do
    configurable_children_set =
      [
        configure_address_id_to_address_hash_cache(),
        configure(Explorer.Chain.Health.Monitor),
        only_in_mode(Explorer.SmartContract.SolcDownloader, :api),
        only_in_mode(Explorer.SmartContract.VyperDownloader, :api),
        only_in_mode({Admin.Recovery, [[], [name: Admin.Recovery]]}, :api),
        # only the web layer reads public address tags; this list is flattened,
        # so the `[]` returned outside API mode is dropped rather than passed
        # to the supervisor
        AddressTagsCache.cache_name()
        |> con_cache_child_spec(
          ttl_check_interval: :timer.minutes(1),
          global_ttl: :infinity
        )
        |> only_in_mode(:api),
        configure(Explorer.Utility.VersionUpgrade),
        configure_mode_dependent_process(Explorer.Utility.VersionConstantsUpdater, :indexer),
        configure_mode_dependent_process(Explorer.Market.Fetcher.Coin, :api),
        configure_mode_dependent_process(Explorer.Market.Fetcher.Token, :indexer),
        configure_mode_dependent_process(Explorer.Market.Fetcher.TokenList, :indexer),
        configure_mode_dependent_process(Explorer.Market.Fetcher.History, :indexer),
        configure_mode_dependent_process(Explorer.Market, :api),
        configure_mode_dependent_process(Explorer.ChainSpec.GenesisData, :indexer),
        configure_mode_dependent_process(Explorer.Chain.Cache.Counters.ContractsCount, :indexer),
        configure_mode_dependent_process(Explorer.Chain.Cache.Counters.NewContractsCount, :indexer),
        configure_mode_dependent_process(Explorer.Chain.Cache.Counters.VerifiedContractsCount, :indexer),
        configure_mode_dependent_process(Explorer.Chain.Cache.Counters.NewVerifiedContractsCount, :indexer),
        configure_mode_dependent_process(Explorer.Chain.Cache.Counters.WithdrawalsSum, :indexer),
        configure_mode_dependent_process(Explorer.Chain.Transaction.History.Historian, :indexer),
        configure(Explorer.Chain.Events.Listener),
        configure(Explorer.Chain.Cache.Counters.AddressCounters),
        configure_mode_dependent_process(Explorer.Chain.Cache.Counters.AddressCountersConsolidator, :indexer),
        configure_mode_dependent_process(Explorer.Chain.Cache.Counters.AddressTokensUsdSum, :api),
        configure(Explorer.Chain.Cache.Counters.TokenCounters),
        configure_mode_dependent_process(Explorer.Chain.Cache.Counters.TokenCountersConsolidator, :indexer),
        configure_mode_dependent_process(Explorer.Chain.Cache.Counters.BlockBurntFeeCount, :api),
        configure_mode_dependent_process(Explorer.Chain.Cache.Counters.BlockPriorityFeeCount, :api),
        configure(Explorer.Chain.Cache.Counters.AverageBlockTime),
        Explorer.Chain.Cache.Counters.Optimism.LastOutputRootSizeCount
        |> configure_mode_dependent_process(:indexer)
        |> configure_chain_type_dependent_process(:optimism),
        Explorer.Chain.Cache.Counters.Optimism.DepositsCount
        |> configure_mode_dependent_process(:indexer)
        |> configure_chain_type_dependent_process(:optimism),
        configure_mode_dependent_process(Explorer.Chain.Cache.Counters.NewPendingTransactionsCount, :indexer),
        configure_mode_dependent_process(Explorer.Chain.Cache.Counters.Transactions24hCount, :indexer),
        configure_mode_dependent_process(Explorer.Validator.MetadataProcessor, :indexer),
        configure_mode_dependent_process(Explorer.Tags.AddressTag.Cataloger, :indexer),
        configure_mode_dependent_process(Explorer.SmartContract.CertifiedSmartContractCataloger, :indexer),
        configure_mode_dependent_process(MinMissingBlockNumber, :indexer),
        configure_mode_dependent_process(Explorer.Chain.Fetcher.CheckBytecodeMatchingOnDemand, :api),
        configure(Explorer.Chain.Fetcher.FetchValidatorInfoOnDemand),
        configure_mode_dependent_process(Explorer.TokenInstanceOwnerAddressMigration.Supervisor, :indexer),
        Explorer.Chain.Fetcher.LookUpSmartContractSourcesOnDemand
        |> configure_sc_microservice()
        |> only_in_mode(:api),
        configure_mode_dependent_process(Explorer.Chain.Cache.Counters.Rootstock.LockedBTCCount, :api),
        configure_mode_dependent_process(Explorer.Chain.Cache.OptimismFinalizationPeriod, :api),
        configure_mode_dependent_process(Explorer.Chain.Cache.CeloEpochs, :api),
        configure_mode_dependent_process(Explorer.Migrator.TransactionsDenormalization, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.AddressCurrentTokenBalanceTokenType, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.AddressTokenBalanceTokenType, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.SanitizeMissingBlockRanges, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.SanitizeIncorrectNFTTokenTransfers, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.TokenTransferTokenType, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.BackfillScaledUIAmountTokens, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.SanitizeScaledUIAmountTokenTransferTypes, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.SanitizeIncorrectWETHTokenTransfers, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.SanitizeEip7708TokenTransfers, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.SanitizeErc404Tokens, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.BackfillERC8167ProxyImplementations, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.TransactionBlockConsensus, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.TokenTransferBlockConsensus, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.RestoreOmittedWETHTransfers, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.FilecoinPendingAddressOperations, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.BackfillAddressCounters, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.BackfillTokenCounters, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.CeloL2Epochs, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.CeloAccounts, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.CeloAggregatedElectionRewards, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.SanitizeErc1155TokenBalancesWithoutTokenIds, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.SanitizeErc721TokenInstanceOwners, :indexer),
        configure_mode_dependent_process(
          Explorer.Migrator.SanitizeErc1155CurrentTokenBalancesWithoutTokenIds,
          :indexer
        ),
        configure_mode_dependent_process(Explorer.Migrator.TransactionHasTokenTransfers, :indexer),
        Explorer.Migrator.BackfillMultichainSearchDB
        |> configure_mode_dependent_process(:indexer)
        |> configure_multichain_search_microservice(),
        Explorer.Migrator.BackfillMultichainSearchDbCurrentTokenBalances
        |> configure_mode_dependent_process(:indexer)
        |> configure_multichain_search_microservice(),
        configure_mode_dependent_process(Explorer.Migrator.ArbitrumDaRecordsNormalization, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.ShrinkInternalTransactions, :indexer),
        Explorer.Chain.Cache.Counters.Blackfort.ValidatorsCount
        |> configure_chain_type_dependent_process(:blackfort)
        |> only_in_mode(:indexer),
        Explorer.Chain.Cache.Counters.Stability.ValidatorsCount
        |> configure_chain_type_dependent_process(:stability)
        |> only_in_mode(:indexer),
        Explorer.Chain.Cache.LatestL1BlockNumber
        |> configure_chain_type_dependent_process([
          :optimism,
          :shibarium
        ])
        |> only_in_mode(:indexer),
        Explorer.Migrator.SanitizeDuplicatedLogIndexLogs
        |> configure_mode_dependent_process(:indexer)
        |> configure_chain_type_dependent_process([
          :rsk,
          :filecoin
        ]),
        configure_mode_dependent_process(Explorer.Migrator.SanitizeMissingTokenBalances, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.SanitizeReplacedTransactions, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.SanitizeVerifiedAddresses, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.SanitizeEmptyContractCodeAddresses, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.ReindexInternalTransactionsWithIncompatibleStatus, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.MergeAdjacentMissingBlockRanges, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.UnescapeQuotesInTokens, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.UnescapeAmpersandsInTokens, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.ReindexBlocksWithMissingTransactions, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.ReindexBlocksWithUncatalogedTokenTransfers, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.ReindexBlocksWithStaleInternalTransactions, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.SanitizeDuplicateSmartContractAdditionalSources, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.SanitizeSourcifyConstructorArguments, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.DeleteZeroValueInternalTransactions, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.EmptyInternalTransactionsData, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.FillInternalTransactionsAddressIds, :indexer),
        configure_mode_dependent_process(Explorer.Migrator.DeleteNonConsensusLogs, :indexer),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateAddressesVerifiedIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropLogsBlockNumberAscIndexAscIndex,
          :indexer
        ),
        configure_mode_dependent_process(Explorer.Migrator.HeavyDbIndexOperation.CreateLogsBlockHashIndex, :indexer),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateLogsAddressHashBlockNumberDescIndexDescIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropLogsAddressHashIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropLogsAddressHashTransactionHashIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropLogsIndexIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateLogsAddressHashFirstTopicBlockNumberIndexIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropTokenTransfersBlockNumberAscLogIndexAscIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropTokenTransfersFromAddressHashTransactionHashIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropTokenTransfersToAddressHashTransactionHashIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropTokenTransfersTokenContractAddressHashTransactionHashIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropTokenTransfersBlockNumberIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsFromAddressHashIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropAddressesVerifiedIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateAddressesVerifiedHashIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateAddressesVerifiedTransactionsCountDescHashIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateAddressesVerifiedFetchedCoinBalanceDescHashIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateSmartContractsLanguageIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateArbitrumBatchL2BlocksUnconfirmedBlocksIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropArbitrumBatchL2BlocksUnconfirmedBlocksIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.RemoveArbitrumBatchL2BlocksConfirmationId,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropTransactionsCreatedContractAddressHashWithPendingIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropTransactionsFromAddressHashWithPendingIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropTransactionsToAddressHashWithPendingIndex,
          :indexer
        ),
        configure_mode_dependent_process(Explorer.Migrator.BackfillMetadataURL, :indexer),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateLogsDepositsWithdrawalsIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateAddressesTransactionsCountDescPartialIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateUnfetchedAddressTokenBalancesV3Index,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropUnfetchedAddressTokenBalancesV2Index,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateAddressesTransactionsCountAscCoinBalanceDescHashPartialIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateInternalTransactionsBlockNumberTransactionIndexIndexUniqueIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.ValidateInternalTransactionsBlockNumberTransactionIndexNotNull,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateSmartContractAdditionalSourcesUniqueIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropTransactionsOperatorFeeConstantIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropTokenInstancesTokenIdIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsCreatedContractAddressHashPartialIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateTokensNamePartialFtsIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateSmartContractsNameSimpleFtsIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateTokensSymbolNameSimpleFtsIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateTokensNamePartialSimpleFtsIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropSmartContractsTrgmIdx,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropTokensTrgmIdx,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropTokensNamePartialFtsIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateTokensNoMarketDataHolderCountNameHashIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateTokensMarketDataPartialIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.UpdateInternalTransactionsPrimaryKey,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsBlockHashTransactionIndexIndexIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateTransactionsCreatedContractAddressHashWPendingIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropTransactionsCreatedContractAddressHashWithPendingIndexA,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateInternalTransactionsFromAddressIdPartialIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateInternalTransactionsToAddressIdPartialIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateInternalTransactionsCreatedContractAddressIdIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateInternalTransactionsBlockNumberCreatedContractAddressIdPartialIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.RemoveInternalTransactionsBlockHashTransactionHashBlockIndexError,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.RemoveInternalTransactionsAddressHashes,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsBlockNumberCreatedContractAddressHashIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsCreatedContractAddressHashIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsFromAddressHashPartialIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsToAddressHashPartialIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateInternalTransactionsToAddressIdNonzeroPartialIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateAddressesHashContractCodeNotNullIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateLogsAddressHashFirstTopicSecondTopicBlockNumberIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateAddressCurrentTokenBalancesAddressHashBlockNumberIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateTransactionsTokenTransferMethodIdOrderedIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateLogsBlockNumberTransactionIndexIndexUniqueIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateLogsAddressIdBlockNumberDescIndexDescIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateLogsAddressIdFirstTopicBlockNumberIndexIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateLogsAddressIdFirstTopicIdSecondTopicBlockNumberIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateLogsFirstTopicIdIndex,
          :indexer
        ),
        configure_mode_dependent_process(Explorer.Migrator.FillLogsOptimizedFields, :indexer),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.ValidateLogsBlockNumberTransactionIndexNotNull,
          :indexer
        ),
        configure_mode_dependent_process(Explorer.Migrator.FillLogsCompressedData, :indexer),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropLogsAddressHashBlockNumberDescIndexDescIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropLogsAddressHashFirstTopicBlockNumberIndexIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropLogsAddressHashFirstTopicSecondTopicBlockNumberIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropLogsDepositsWithdrawalsIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.ValidateLogsFirstTopicIdFkey,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.UpdateLogsPrimaryKey,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateLogsDepositsWithdrawalsIndexWithUpdatedPk,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.RemoveLogsObsoleteColumns,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.CreateAddressCurrentTokenBalancesTokenHoldersIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.DropAddressCurrentTokenBalancesTokenContractAddressHashValueIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.VacuumTokenTransfersAfterEip7708Sanitizing,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.ReindexTokenTransfersTokenContractAddressHashBlockNumberDescLogIndexDescIndex,
          :indexer
        ),
        configure_mode_dependent_process(
          Explorer.Migrator.HeavyDbIndexOperation.ReindexTokenTransfersTokenContractAddressHashTokenIdsIndex,
          :indexer
        ),
        Explorer.Migrator.RefetchContractCodes
        |> configure_mode_dependent_process(:indexer)
        |> configure_chain_type_dependent_process(:zksync),
        configure_mode_dependent_process(Explorer.Chain.Fetcher.AddressesBlacklist, :api),
        configure_mode_dependent_process(Explorer.Chain.Cache.ScamAddresses, :api),
        configure_mode_dependent_process(Accounts.Refresher, :api),
        only_in_mode(Explorer.Migrator.SwitchPendingOperations, :indexer),
        configure_mode_dependent_process(Explorer.Utility.RateLimiter, :api),
        Hammer.child_for_supervisor() |> configure_mode_dependent_process(:api),
        configure_mode_dependent_process(Explorer.ThirdPartyIntegrations.Dynamic.Strategy, :api),
        # keep at the end
        configure_libcluster(),
        configure_mode_dependent_process(
          {Oban, :explorer |> Application.fetch_env!(Oban) |> Keyword.delete(:enabled)},
          :api
        )
      ]
      |> List.flatten()

    repos_by_chain_type() ++ account_repo() ++ event_notification_repo() ++ configurable_children_set
  end

  defp repos_by_chain_type do
    if Mix.env() == :test do
      [
        Explorer.Repo.Arbitrum,
        Explorer.Repo.Beacon,
        Explorer.Repo.Blackfort,
        Explorer.Repo.BridgedTokens,
        Explorer.Repo.Celo,
        Explorer.Repo.Filecoin,
        Explorer.Repo.Optimism,
        Explorer.Repo.PolygonEdge,
        Explorer.Repo.RSK,
        Explorer.Repo.Shibarium,
        Explorer.Repo.ShrunkInternalTransactions,
        Explorer.Repo.Stability,
        Explorer.Repo.Suave,
        Explorer.Repo.ZkSync
      ]
    else
      []
    end
  end

  defp account_repo do
    if Application.get_env(:explorer, Explorer.Account)[:enabled] || Mix.env() == :test do
      [Explorer.Repo.Account]
    else
      []
    end
  end

  defp event_notification_repo do
    if Application.get_env(:explorer, :realtime_events_sender) == Explorer.Chain.Events.DBSender || Mix.env() == :test do
      [Explorer.Repo.EventNotifications]
    else
      []
    end
  end

  defp should_start?({process, _opts}) do
    Application.get_env(:explorer, process, [])[:enabled] == true
  end

  defp should_start?(process) do
    Application.get_env(:explorer, process, [])[:enabled] == true
  end

  defp configure(process) do
    if should_start?(process) do
      process
    else
      []
    end
  end

  defp configure_chain_type_dependent_process(process, chain_types) when is_list(chain_types) do
    if Application.get_env(:explorer, :chain_type) in chain_types do
      process
    else
      []
    end
  end

  defp configure_chain_type_dependent_process(process, chain_type) do
    if Application.get_env(:explorer, :chain_type) == chain_type do
      process
    else
      []
    end
  end

  defp configure_address_id_to_address_hash_cache do
    if AddressIdToAddressHashCache.enabled?(), do: AddressIdToAddressHashCache, else: []
  end

  defp configure_mode_dependent_process(process, mode) do
    process |> configure() |> only_in_mode(mode)
  end

  defp only_in_mode(process, mode) do
    if Explorer.mode() in [mode, :all] do
      process
    else
      []
    end
  end

  defp configure_sc_microservice(process) do
    if Application.get_env(:explorer, Explorer.SmartContract.RustVerifierInterfaceBehaviour)[:eth_bytecode_db?] do
      process
    else
      []
    end
  end

  defp configure_multichain_search_microservice(process) do
    if MultichainSearch.enabled?() do
      process
    else
      []
    end
  end

  defp datadog_port do
    Application.get_env(:explorer, :datadog)[:port]
  end

  defp spandex_batch_size do
    Application.get_env(:explorer, :spandex)[:batch_size]
  end

  defp spandex_sync_threshold do
    Application.get_env(:explorer, :spandex)[:sync_threshold]
  end

  defp datadog_opts do
    datadog_port = datadog_port()

    spandex_batch_size = spandex_batch_size()

    spandex_sync_threshold = spandex_sync_threshold()

    [
      host: System.get_env("DATADOG_HOST") || "localhost",
      port: datadog_port,
      batch_size: spandex_batch_size,
      sync_threshold: spandex_sync_threshold,
      http: HTTPoison
    ]
  end

  defp con_cache_child_spec(name, params \\ [ttl_check_interval: false]) do
    params = Keyword.put(params, :name, name)

    Supervisor.child_spec(
      {
        ConCache,
        params
      },
      id: {ConCache, name}
    )
  end

  defp redix_opts do
    "ACCOUNT_REDIS_URL"
    |> ConfigHelper.parse_url_env_var("redis://127.0.0.1:6379")
    |> Helper.redix_opts(
      String.downcase(ConfigHelper.safe_get_env("ACCOUNT_REDIS_SSL_ENABLED", "false")) == "true",
      ConfigHelper.safe_get_env("ACCOUNT_REDIS_SENTINEL_URLS", ""),
      ConfigHelper.safe_get_env("ACCOUNT_REDIS_SENTINEL_MASTER_NAME", "")
    )
    |> Keyword.merge(name: :redix)
  end

  defp configure_libcluster do
    if Explorer.mode() in [:indexer, :api] do
      libcluster()
    else
      []
    end
  end

  defp libcluster,
    do: {Cluster.Supervisor, [Application.get_env(:libcluster, :topologies), [name: Explorer.ClusterSupervisor]]}
end
