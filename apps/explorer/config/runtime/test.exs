# SPDX-License-Identifier: LicenseRef-Blockscout
import Config

alias EthereumJSONRPC.Variant

config :explorer, Explorer.Market.Fetcher.Coin, enabled: false, store: :ets, fetch_btc_value: true
config :explorer, Explorer.Market.Fetcher.History, enabled: false
config :explorer, Explorer.Market.Fetcher.Token, enabled: false

config :explorer, Explorer.Chain.Cache.BlockNumber, enabled: false

config :explorer, Explorer.Chain.Cache.Counters.AverageBlockTime, enabled: false

# This historian is a GenServer whose init uses a Repo in a Task process.
# This causes a ConnectionOwnership error
config :explorer, Explorer.Chain.Transaction.History.Historian, enabled: false

config :explorer, Explorer.Chain.Cache.Counters.AddressCounters, enabled: false
config :explorer, Explorer.Chain.Cache.Counters.AddressCountersConsolidator, enabled: false
config :explorer, Explorer.Chain.Cache.Counters.TokenCounters, enabled: false
config :explorer, Explorer.Chain.Cache.Counters.TokenCountersConsolidator, enabled: false

for counter <- [
      Explorer.Chain.Cache.Counters.Optimism.LastOutputRootSizeCount,
      Explorer.Chain.Cache.Counters.Optimism.DepositsCount,
      Explorer.Chain.Cache.Counters.Transactions24hCount,
      Explorer.Chain.Cache.Counters.NewPendingTransactionsCount,
      Explorer.Chain.Cache.Counters.ContractsCount,
      Explorer.Chain.Cache.Counters.NewContractsCount,
      Explorer.Chain.Cache.Counters.VerifiedContractsCount,
      Explorer.Chain.Cache.Counters.NewVerifiedContractsCount,
      Explorer.Chain.Cache.Counters.WithdrawalsSum
    ] do
  config :explorer, counter,
    enabled: false,
    enable_consolidation: false
end

config :explorer, Explorer.Chain.Cache.Counters.Rootstock.LockedBTCCount,
  enabled: true,
  global_ttl: :timer.minutes(10),
  locking_cap: 21_000_000

config :explorer, Explorer.Market.History.Cataloger, enabled: false
config :explorer, Explorer.SmartContract.CertifiedSmartContractCataloger, enabled: false

config :explorer, Explorer.Tracer, disabled?: false

config :explorer, Explorer.TokenInstanceOwnerAddressMigration.Supervisor, enabled: false

config :explorer, Explorer.Utility.RateLimiter, enabled: false

config :explorer, Explorer.Utility.Hammer.Redis, enabled: false
config :explorer, Explorer.Utility.Hammer.ETS, enabled: true

config :explorer, Explorer.Chain.Health.Monitor, enabled: false

# The cache would outlive the data of a test, which is rolled back at its end,
# and share it with the tests running at the same time.
config :explorer, Explorer.Utility.AddressIdToAddressHash, cache_max_size: 0

for migrator <- [
      # Background migrations
      Explorer.Migrator.TransactionsDenormalization,
      Explorer.Migrator.AddressCurrentTokenBalanceTokenType,
      Explorer.Migrator.AddressTokenBalanceTokenType,
      Explorer.Migrator.SanitizeMissingBlockRanges,
      Explorer.Migrator.SanitizeIncorrectNFTTokenTransfers,
      Explorer.Migrator.TokenTransferTokenType,
      Explorer.Migrator.SanitizeIncorrectWETHTokenTransfers,
      Explorer.Migrator.TransactionBlockConsensus,
      Explorer.Migrator.TokenTransferBlockConsensus,
      Explorer.Migrator.ShrinkInternalTransactions,
      Explorer.Migrator.RestoreOmittedWETHTransfers,
      Explorer.Migrator.SanitizeMissingTokenBalances,
      Explorer.Migrator.SanitizeReplacedTransactions,
      Explorer.Migrator.ReindexInternalTransactionsWithIncompatibleStatus,
      Explorer.Migrator.SanitizeDuplicatedLogIndexLogs,
      Explorer.Migrator.RefetchContractCodes,
      Explorer.Migrator.BackfillMultichainSearchDB,
      Explorer.Migrator.SanitizeVerifiedAddresses,
      Explorer.Migrator.SanitizeEmptyContractCodeAddresses,
      Explorer.Migrator.BackfillMetadataURL,
      Explorer.Migrator.SanitizeErc1155TokenBalancesWithoutTokenIds,
      Explorer.Migrator.SanitizeErc721TokenInstanceOwners,
      Explorer.Migrator.SanitizeErc1155CurrentTokenBalancesWithoutTokenIds,
      Explorer.Migrator.SanitizeEip7708TokenTransfers,
      Explorer.Migrator.SanitizeErc404Tokens,
      Explorer.Migrator.BackfillERC8167ProxyImplementations,
      Explorer.Migrator.MergeAdjacentMissingBlockRanges,
      Explorer.Migrator.UnescapeQuotesInTokens,
      Explorer.Migrator.UnescapeAmpersandsInTokens,
      Explorer.Migrator.SanitizeDuplicateSmartContractAdditionalSources,
      Explorer.Migrator.SanitizeSourcifyConstructorArguments,
      Explorer.Migrator.ReindexBlocksWithUncatalogedTokenTransfers,
      Explorer.Migrator.ReindexBlocksWithStaleInternalTransactions,
      Explorer.Migrator.DeleteZeroValueInternalTransactions,
      Explorer.Migrator.EmptyInternalTransactionsData,
      Explorer.Migrator.FillInternalTransactionsAddressIds,
      Explorer.Migrator.TransactionHasTokenTransfers,
      Explorer.Migrator.DeleteNonConsensusLogs,
      Explorer.Migrator.FillLogsOptimizedFields,
      Explorer.Migrator.FillLogsCompressedData,
      Explorer.Migrator.BackfillAddressCounters,
      Explorer.Migrator.BackfillTokenCounters,

      # Heavy DB index operations
      Explorer.Migrator.HeavyDbIndexOperation.CreateLogsBlockHashIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropLogsBlockNumberAscIndexAscIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateLogsAddressHashBlockNumberDescIndexDescIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropLogsAddressHashIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropLogsAddressHashTransactionHashIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropLogsIndexIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateLogsAddressHashFirstTopicBlockNumberIndexIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsFromAddressHashIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropTokenTransfersBlockNumberAscLogIndexAscIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropTokenTransfersFromAddressHashTransactionHashIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropTokenTransfersToAddressHashTransactionHashIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropTokenTransfersTokenContractAddressHashTransactionHashIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropTokenTransfersBlockNumberIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateAddressesVerifiedIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropAddressesVerifiedIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateAddressesVerifiedHashIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateAddressesVerifiedTransactionsCountDescHashIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateAddressesVerifiedFetchedCoinBalanceDescHashIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateSmartContractsLanguageIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropTransactionsCreatedContractAddressHashWithPendingIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropTransactionsFromAddressHashWithPendingIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropTransactionsToAddressHashWithPendingIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateLogsDepositsWithdrawalsIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateAddressesTransactionsCountDescPartialIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateAddressesTransactionsCountAscCoinBalanceDescHashPartialIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateInternalTransactionsBlockNumberTransactionIndexIndexUniqueIndex,
      Explorer.Migrator.HeavyDbIndexOperation.ValidateInternalTransactionsBlockNumberTransactionIndexNotNull,
      Explorer.Migrator.HeavyDbIndexOperation.CreateSmartContractAdditionalSourcesUniqueIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropTokenInstancesTokenIdIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateTokensNamePartialFtsIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateSmartContractsNameSimpleFtsIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateTokensSymbolNameSimpleFtsIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateTokensNamePartialSimpleFtsIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropSmartContractsTrgmIdx,
      Explorer.Migrator.HeavyDbIndexOperation.DropTokensTrgmIdx,
      Explorer.Migrator.HeavyDbIndexOperation.DropTokensNamePartialFtsIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateTokensNoMarketDataHolderCountNameHashIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateTokensMarketDataPartialIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateTransactionsCreatedContractAddressHashWPendingIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropTransactionsCreatedContractAddressHashWithPendingIndexA,
      Explorer.Migrator.HeavyDbIndexOperation.UpdateInternalTransactionsPrimaryKey,
      Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsBlockHashTransactionIndexIndexIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsCreatedContractAddressHashPartialIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateInternalTransactionsFromAddressIdPartialIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateInternalTransactionsToAddressIdPartialIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateInternalTransactionsCreatedContractAddressIdIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateInternalTransactionsBlockNumberCreatedContractAddressIdPartialIndex,
      Explorer.Migrator.HeavyDbIndexOperation.RemoveInternalTransactionsBlockHashTransactionHashBlockIndexError,
      Explorer.Migrator.HeavyDbIndexOperation.RemoveInternalTransactionsAddressHashes,
      Explorer.Migrator.HeavyDbIndexOperation.CreateAddressesHashContractCodeNotNullIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsBlockNumberCreatedContractAddressHashIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsCreatedContractAddressHashIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsFromAddressHashPartialIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsToAddressHashPartialIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateInternalTransactionsToAddressIdNonzeroPartialIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateLogsAddressHashFirstTopicSecondTopicBlockNumberIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateAddressCurrentTokenBalancesAddressHashBlockNumberIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateTransactionsTokenTransferMethodIdOrderedIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateLogsBlockNumberTransactionIndexIndexUniqueIndex,
      Explorer.Migrator.HeavyDbIndexOperation.ValidateLogsBlockNumberTransactionIndexNotNull,
      Explorer.Migrator.HeavyDbIndexOperation.UpdateLogsPrimaryKey,
      Explorer.Migrator.HeavyDbIndexOperation.CreateLogsAddressIdBlockNumberDescIndexDescIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateLogsAddressIdFirstTopicBlockNumberIndexIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateLogsDepositsWithdrawalsIndexWithUpdatedPk,
      Explorer.Migrator.HeavyDbIndexOperation.DropLogsAddressHashBlockNumberDescIndexDescIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropLogsAddressHashFirstTopicBlockNumberIndexIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropLogsAddressHashFirstTopicSecondTopicBlockNumberIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropLogsDepositsWithdrawalsIndex,
      Explorer.Migrator.HeavyDbIndexOperation.ValidateLogsFirstTopicIdFkey,
      Explorer.Migrator.HeavyDbIndexOperation.CreateLogsFirstTopicIdIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateLogsAddressIdFirstTopicIdSecondTopicBlockNumberIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropArbitrumBatchL2BlocksUnconfirmedBlocksIndex,
      Explorer.Migrator.HeavyDbIndexOperation.RemoveArbitrumBatchL2BlocksConfirmationId,
      Explorer.Migrator.HeavyDbIndexOperation.VacuumTokenTransfersAfterEip7708Sanitizing,
      Explorer.Migrator.HeavyDbIndexOperation.ReindexTokenTransfersTokenContractAddressHashBlockNumberDescLogIndexDescIndex,
      Explorer.Migrator.HeavyDbIndexOperation.ReindexTokenTransfersTokenContractAddressHashTokenIdsIndex,
      Explorer.Migrator.HeavyDbIndexOperation.RemoveLogsObsoleteColumns
    ] do
  config :explorer, migrator, enabled: false
end

config :explorer,
  realtime_events_sender: Explorer.Chain.Events.SimpleSender

config :indexer, Indexer.Fetcher.TokenInstance.Helper, host_filtering_enabled?: false

# Enable Oban for async CSV export controller tests (testing: :manual from config/test.exs
# ensures jobs are not auto-executed)
config :explorer, Oban,
  enabled: true,
  queues: [csv_export: 1, csv_export_sanitize: 1]

variant = Variant.get()

Code.require_file("#{variant}.exs", "#{__DIR__}/../../../explorer/config/test")
Code.require_file("#{variant}.exs", "#{__DIR__}/../../../indexer/config/test")
