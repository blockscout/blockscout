# SPDX-License-Identifier: LicenseRef-Blockscout
# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.
import Config

[__DIR__ | ~w(.. .. .. config config_helper.exs)]
|> Path.join()
|> Code.eval_file()

# General application configuration
config :explorer,
  chain_type: ConfigHelper.chain_type(),
  chain_identity: ConfigHelper.chain_identity(),
  ecto_repos: ConfigHelper.repos(),
  token_functions_reader_max_retries: 3,
  # for not fully indexed blockchains
  decode_not_a_contract_calls: ConfigHelper.parse_bool_env_var("DECODE_NOT_A_CONTRACT_CALLS")

config :explorer, Explorer.ChainSpec.GenesisData, enabled: true

config :explorer, Explorer.Chain.Cache.BlockNumber, enabled: true

config :explorer, Explorer.Chain.Cache.ContractMethods, enabled: true

config :explorer, Explorer.Chain.Cache.AddressTags, enabled: true

config :explorer, Explorer.Chain.Cache.Accounts.Refresher, enabled: true

config :explorer, Explorer.Chain.Cache.Counters.TransactionsCount, enable_consolidation: true

config :explorer, Explorer.Chain.Cache.Counters.AddressCounters, enabled: true

config :explorer, Explorer.Chain.Cache.Counters.AddressCountersConsolidator, enabled: true

config :explorer, Explorer.Chain.Cache.Counters.AddressTokensUsdSum,
  enabled: true,
  enable_consolidation: true

update_interval_in_milliseconds_default = 30 * 60 * 1000

config :explorer, Explorer.Chain.Cache.Counters.ContractsCount,
  enabled: true,
  enable_consolidation: true,
  update_interval_in_milliseconds: update_interval_in_milliseconds_default

config :explorer, Explorer.Chain.Cache.Counters.NewContractsCount,
  enabled: true,
  enable_consolidation: true,
  update_interval_in_milliseconds: update_interval_in_milliseconds_default

config :explorer, Explorer.Chain.Cache.Counters.VerifiedContractsCount,
  enabled: true,
  enable_consolidation: true,
  update_interval_in_milliseconds: update_interval_in_milliseconds_default

config :explorer, Explorer.Chain.Cache.Counters.NewVerifiedContractsCount,
  enabled: true,
  enable_consolidation: true,
  update_interval_in_milliseconds: update_interval_in_milliseconds_default

config :explorer, Explorer.Chain.Cache.Counters.WithdrawalsSum,
  enabled: true,
  enable_consolidation: true,
  update_interval_in_milliseconds: update_interval_in_milliseconds_default

config :explorer, Explorer.Chain.Cache.Counters.Stability.ValidatorsCount,
  enabled: true,
  enable_consolidation: true,
  update_interval_in_milliseconds: update_interval_in_milliseconds_default

config :explorer, Explorer.Chain.Cache.Counters.Blackfort.ValidatorsCount,
  enabled: true,
  enable_consolidation: true,
  update_interval_in_milliseconds: update_interval_in_milliseconds_default

config :explorer, Explorer.Market.Fetcher.Token, enabled: true

config :explorer, Explorer.Chain.Cache.Counters.TokenCounters, enabled: true

config :explorer, Explorer.Chain.Cache.Counters.TokenCountersConsolidator, enabled: true

config :explorer, Explorer.Chain.Cache.Counters.BlockBurntFeeCount,
  enabled: true,
  enable_consolidation: true

config :explorer, Explorer.Chain.Cache.Counters.BlockPriorityFeeCount,
  enabled: true,
  enable_consolidation: true

config :explorer, Explorer.TokenInstanceOwnerAddressMigration.Supervisor, enabled: true

config :explorer, Explorer.Migrator.DeleteZeroValueInternalTransactions, enabled: false

# ERC-404 tokens exist on a few chains only, so the sanitizer is opt-in
config :explorer, Explorer.Migrator.SanitizeErc404Tokens, enabled: false

config :explorer, Explorer.Utility.VersionConstantsUpdater, enabled: true

config :explorer, Explorer.Utility.VersionUpgrade, enabled: true

for migrator <- [
      # Background migrations
      Explorer.Migrator.TransactionsDenormalization,
      Explorer.Migrator.AddressCurrentTokenBalanceTokenType,
      Explorer.Migrator.AddressTokenBalanceTokenType,
      Explorer.Migrator.SanitizeMissingBlockRanges,
      Explorer.Migrator.SanitizeIncorrectNFTTokenTransfers,
      Explorer.Migrator.TokenTransferTokenType,
      Explorer.Migrator.BackfillScaledUIAmountTokens,
      Explorer.Migrator.SanitizeScaledUIAmountTokenTransferTypes,
      Explorer.Migrator.SanitizeIncorrectWETHTokenTransfers,
      Explorer.Migrator.TransactionBlockConsensus,
      Explorer.Migrator.TokenTransferBlockConsensus,
      Explorer.Migrator.RestoreOmittedWETHTransfers,
      Explorer.Migrator.SanitizeMissingTokenBalances,
      Explorer.Migrator.SanitizeReplacedTransactions,
      Explorer.Migrator.ReindexInternalTransactionsWithIncompatibleStatus,
      Explorer.Migrator.SanitizeDuplicatedLogIndexLogs,
      Explorer.Migrator.RefetchContractCodes,
      Explorer.Migrator.BackfillMultichainSearchDB,
      Explorer.Migrator.BackfillMultichainSearchDbCurrentTokenBalances,
      Explorer.Migrator.SanitizeVerifiedAddresses,
      Explorer.Migrator.SanitizeEmptyContractCodeAddresses,
      Explorer.Migrator.BackfillMetadataURL,
      Explorer.Migrator.SanitizeErc1155TokenBalancesWithoutTokenIds,
      Explorer.Migrator.SanitizeErc721TokenInstanceOwners,
      Explorer.Migrator.SanitizeErc1155CurrentTokenBalancesWithoutTokenIds,
      Explorer.Migrator.SanitizeEip7708TokenTransfers,
      Explorer.Migrator.BackfillERC8167ProxyImplementations,
      Explorer.Migrator.MergeAdjacentMissingBlockRanges,
      Explorer.Migrator.UnescapeQuotesInTokens,
      Explorer.Migrator.UnescapeAmpersandsInTokens,
      Explorer.Migrator.SanitizeDuplicateSmartContractAdditionalSources,
      Explorer.Migrator.SanitizeSourcifyConstructorArguments,
      Explorer.Migrator.ReindexBlocksWithUncatalogedTokenTransfers,
      Explorer.Migrator.ReindexBlocksWithStaleInternalTransactions,
      Explorer.Migrator.EmptyInternalTransactionsData,
      Explorer.Migrator.FillInternalTransactionsAddressIds,
      Explorer.Migrator.TransactionHasTokenTransfers,
      Explorer.Migrator.DeleteNonConsensusLogs,
      Explorer.Migrator.FillLogsOptimizedFields,
      Explorer.Migrator.FillLogsCompressedData,
      Explorer.Migrator.BackfillAddressCounters,
      Explorer.Migrator.BackfillTokenCounters
    ] do
  config :explorer, migrator, enabled: true
end

for index_operation <- [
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
      Explorer.Migrator.HeavyDbIndexOperation.CreateUnfetchedAddressTokenBalancesV3Index,
      Explorer.Migrator.HeavyDbIndexOperation.DropUnfetchedAddressTokenBalancesV2Index,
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
      Explorer.Migrator.HeavyDbIndexOperation.RemoveLogsObsoleteColumns,
      Explorer.Migrator.HeavyDbIndexOperation.CreateAddressCurrentTokenBalancesTokenHoldersIndex,
      Explorer.Migrator.HeavyDbIndexOperation.DropAddressCurrentTokenBalancesTokenContractAddressHashValueIndex,
      Explorer.Migrator.HeavyDbIndexOperation.VacuumTokenTransfersAfterEip7708Sanitizing,
      Explorer.Migrator.HeavyDbIndexOperation.ReindexTokenTransfersTokenContractAddressHashBlockNumberDescLogIndexDescIndex,
      Explorer.Migrator.HeavyDbIndexOperation.ReindexTokenTransfersTokenContractAddressHashTokenIdsIndex
    ] do
  config :explorer, index_operation, enabled: true
end

config :explorer, Explorer.Chain.Fetcher.CheckBytecodeMatchingOnDemand, enabled: true

config :explorer, Explorer.Chain.Fetcher.FetchValidatorInfoOnDemand, enabled: true

config :explorer, Explorer.Integrations.EctoLogger, query_time_ms_threshold: :timer.seconds(2)

config :explorer, Explorer.Tags.AddressTag.Cataloger, enabled: true

config :explorer, Explorer.SmartContract.CertifiedSmartContractCataloger, enabled: true

config :explorer, Explorer.Utility.RateLimiter, enabled: true

config :explorer, Explorer.Utility.Hammer.Redis, enabled: true
config :explorer, Explorer.Utility.Hammer.ETS, enabled: true

config :explorer, Explorer.Chain.Health.Monitor, enabled: true

config :explorer, Explorer.Repo,
  migration_timestamps: [type: :utc_datetime_usec],
  disconnect_on_error_codes: [:query_canceled]

config :explorer, Explorer.Tracer,
  service: :explorer,
  adapter: SpandexDatadog.Adapter,
  trace_key: :blockscout

config :explorer,
  solc_bin_api_url: "https://binaries.soliditylang.org"

config :explorer, :http_client, Explorer.HttpClient.Tesla

config :explorer, Explorer.Chain.BridgedToken, enabled: ConfigHelper.parse_bool_env_var("BRIDGED_TOKENS_ENABLED")

config :logger, :explorer,
  metadata: ConfigHelper.logger_metadata(),
  metadata_filter: [application: :explorer]

config :spandex_ecto, SpandexEcto.EctoLogger,
  service: :ecto,
  tracer: Explorer.Tracer,
  otp_app: :explorer

config :tesla, adapter: Tesla.Adapter.Mint

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
