# Heavy Database Index Operations

This document describes the framework for managing heavy database index operations in Blockscout, particularly focusing on creating, dropping and rebuilding indexes on large tables, and vacuuming those tables.

## Overview

The modules under `Explorer.Migrator.HeavyDbIndexOperation` provide a standardized way to perform and track resource-intensive database index operations. These operations are particularly important for large tables like `logs`, `internal_transactions`, `token_transfers`, and `addresses` but are not limited to them.

## Operation Types

The framework supports five types of operations (`@operation_type`):

- `:create` - Creates a new index on a table
- `:drop` - Removes an existing index from a table
- `:rename` - Renames an existing index (typically used as the final step in a create → drop → rename workflow for zero-downtime index replacement)
- `:reindex` - Rebuilds an existing index with `REINDEX INDEX CONCURRENTLY`
- `:vacuum` - Vacuums a table with `VACUUM`

## Index Creation Methods

There are two approaches to define index creation:

### 1. Using `@query_string`

```elixir
@query_string """
CREATE INDEX #{HeavyDbIndexOperationHelper.add_concurrently_flag?()} IF NOT EXISTS #{@index_name}
ON #{@table_name} (confirmation_id, block_number DESC)
WHERE confirmation_id IS NULL;
"""
```

This approach is preferred when:
- You need a partial index (with WHERE clause)
- You need to specify column order or sort direction (ASC/DESC)
- You need to combine multiple columns in a specific way
- You need fine-grained control over the index creation SQL
- You want to add custom index options or conditions

### 2. Using `@table_columns`

```elixir
@table_columns [:column1, :column2]
# Optional: build a UNIQUE index
@unique_index true
```

This approach is simpler and more suitable when:
- You're creating a straightforward index on one or more columns
- No special conditions or expressions are needed
- The index is not partial
- Default column ordering is acceptable

### 3. Rename Operations

For rename operations, you don't use `@query_string` or `@table_columns`. Instead, you define the old and new index names and implement custom SQL:

```elixir
@old_index_name "transactions_2nd_created_contract_address_hash_with_pending_index_a"
@new_index_name "transactions_created_contract_address_hash_with_pending_index_a"
@operation_type :rename

def db_index_operation do
  case Repo.query("ALTER INDEX \"#{@old_index_name}\" RENAME TO \"#{@new_index_name}\";", [], timeout: :infinity) do
    {:ok, _} ->
      :ok
    {:error, error} ->
      Logger.error("Failed to rename index: #{inspect(error)}")
      :error
  end
end
```

**Note:** For rename operations:
- `index_name/0` should return the **new** (final) index name
- The migration name will be `heavy_indexes_rename_{new_index_name_lowercase}`
- Rename operations are typically dependent on a drop operation completing first
- `db_index_operation_status/0` should check both old and new index existence to determine status

### 4. Reindex Operations

A reindex operation only needs the table, the index and the operation type; all the callbacks are generated:

```elixir
@table_name :token_transfers
@index_name "token_transfers_token_contract_address_hash_token_ids_index"
@operation_type :reindex
```

The migration name is `heavy_indexes_reindex_{lower_case_index_name}`.

- If the index doesn't exist, the operation is completed without a rebuild.
- A `REINDEX INDEX CONCURRENTLY` which was interrupted (e.g. by an application restart) leaves an invalid index with the `_ccnew` or `_ccold` suffix behind. Such leftovers of the index being rebuilt (matched by the name derived from the index name and by the index definition) are dropped before the rebuild is started again. Invalid indexes of the other operations on the table are left untouched, and the cleanup waits until the operation is ready to start: its dependencies are completed and no other heavy operation is running on the table. The operation is marked as started before the cleanup, so the other heavy operations on the table wait for it.
- The rebuild needs free disk space for a second copy of the index.

### 5. Vacuum Operations

A vacuum operation has no index. Instead of `@index_name`, it declares `@migration_name_suffix`, which tells one vacuum of the table from another:

```elixir
@table_name :token_transfers
@operation_type :vacuum
@migration_name_suffix "after_eip7708_sanitizing"
```

The migration name is `heavy_indexes_vacuum_{table_name}_{migration_name_suffix}`.

A plain `VACUUM` skips index vacuuming when less than 2% of the table pages hold dead rows. If the goal is to remove the entries of the deleted rows from an index of a large table, follow the vacuum with a reindex operation of that index, which depends on the vacuum through `dependent_from_migrations/0`.

### Completion of Reindex and Vacuum Operations

A finished `REINDEX` or `VACUUM` cannot be told from the one which hasn't been started by looking at the DB schema, unlike a created or dropped index. That's why these operations record their completion in the `meta` of the migration status (`"db_operation_finished": true`) once the statement returns, and the migration is marked as completed based on it. If the application is restarted before that, the operation is run again from scratch.

## Zero-Downtime Index Replacement Workflow

When you need to replace an existing index with a modified version (different columns, sort order, WHERE clause, etc.), use the create → drop → rename workflow to ensure zero downtime:

### Workflow Steps

1. **Create** - Build a new index with a temporary name (e.g., using `_2nd_` prefix)
2. **Drop** - Remove the old index (queries can now use the new index)
3. **Rename** - Rename the temporary index to the original name (restores the original index name)

### Example: Replacing `my_table_column_index`

```elixir
# Step 1: Create new index with temporary name
defmodule Explorer.Migrator.HeavyDbIndexOperation.CreateMyTable2ndColumnIndex do
  use Explorer.Migrator.HeavyDbIndexOperation
  
  @table_name :my_table
  @index_name "my_table_2nd_column_index"  # Temporary name with _2nd_ prefix
  @operation_type :create
  
  @query_string """
  CREATE INDEX CONCURRENTLY IF NOT EXISTS "#{@index_name}"
  ON #{@table_name} (column_a, column_b DESC)
  WHERE column_a IS NOT NULL;
  """
  
  def dependent_from_migrations, do: []  # Or depend on previous migrations
end

# Step 2: Drop old index
defmodule Explorer.Migrator.HeavyDbIndexOperation.DropMyTableColumnIndex do
  use Explorer.Migrator.HeavyDbIndexOperation
  
  @table_name :my_table
  @index_name "my_table_column_index"  # Original index name
  @operation_type :drop
  
  def dependent_from_migrations do
    # Wait for new index to be created
    [CreateMyTable2ndColumnIndex.migration_name()]
  end
end

# Step 3: Rename temporary index to original name
defmodule Explorer.Migrator.HeavyDbIndexOperation.RenameMyTable2ndColumnIndex do
  use Explorer.Migrator.HeavyDbIndexOperation
  
  @table_name :my_table
  @old_index_name "my_table_2nd_column_index"
  @new_index_name "my_table_column_index"  # Restore original name
  @operation_type :rename
  
  def index_name, do: @new_index_name  # Return the final name
  
  def dependent_from_migrations do
    # Wait for old index to be dropped
    [DropMyTableColumnIndex.migration_name()]
  end
  
  def db_index_operation do
    case Repo.query("ALTER INDEX \"#{@old_index_name}\" RENAME TO \"#{@new_index_name}\";", [], timeout: :infinity) do
      {:ok, _} -> 
        :ok
      {:error, error} -> 
        Logger.error("Failed to rename: #{inspect(error)}")
        :error
    end
  end
  
  def db_index_operation_status do
    old_exists = HeavyDbIndexOperationHelper.db_index_exists_and_valid?(@old_index_name)
    new_exists = HeavyDbIndexOperationHelper.db_index_exists_and_valid?(@new_index_name)
    
    cond do
      # Completed: old gone, new exists
      old_exists == %{exists?: false, valid?: nil} and 
      new_exists == %{exists?: true, valid?: true} -> :completed
      
      # Not started: old exists, new doesn't
      old_exists == %{exists?: true, valid?: true} and 
      new_exists == %{exists?: false, valid?: nil} -> :not_initialized
      
      true -> :unknown
    end
  end
  
  def restart_db_index_operation do
    # Rename back to old name to retry
    case Repo.query("ALTER INDEX \"#{@new_index_name}\" RENAME TO \"#{@old_index_name}\";", [], timeout: :infinity) do
      {:ok, _} -> :ok
      {:error, error} -> 
        Logger.error("Failed to reverse rename: #{inspect(error)}")
        :error
    end
  end
end
```

### Benefits of This Approach

- **Zero Downtime** - The database always has an index available (either old or new)
- **Safe Rollback** - If the new index is invalid, the old index is still available
- **Query Compatibility** - Queries continue working throughout the migration
- **Progressive Migration** - Each step completes independently with dependency tracking

**Note:** For rename operations:
- `index_name/0` should return the **new** (final) index name
- The migration name will be `heavy_indexes_rename_{new_index_name_lowercase}`
- Rename operations are typically dependent on a drop operation completing first
- `db_index_operation_status/0` should check both old and new index existence to determine status

## Cache Management

The `update_cache/0` callback is used to maintain the in-memory cache of migration completion status.

### Empty Implementation

The `update_cache/0` callback can be empty when:
- The index operation doesn't affect runtime performance-critical operations
- Other parts of the system don't need to quickly check if this migration is complete
- The index is purely for maintenance or optimization purposes

### Non-Empty Implementation

You should implement `update_cache/0` when:
- The index is used in performance-critical queries
- Other system components need to quickly verify if the index exists
- The migration status affects the behavior of other operations

Example:
```elixir
def update_cache do
  BackgroundMigrations.set_heavy_indexes_create_logs_block_hash_index_finished(true)
end
```

## Creating a New Heavy Index Operation Module

1. Create a new module in `apps/explorer/lib/explorer/migrator/heavy_db_index_operation/`:
   ```elixir
   defmodule Explorer.Migrator.HeavyDbIndexOperation.CreateYourNewIndex do
     use Explorer.Migrator.HeavyDbIndexOperation

     alias Explorer.Migrator.HeavyDbIndexOperation

     @table_name :your_table
     @index_name "your_index_name"
     @operation_type :create

     # Choose one approach:
     @table_columns [:column1, :column2]
     # or
     @query_string """
     CREATE INDEX ...
     """

     # Only the callbacks that differ from the defaults need to be defined
     @impl HeavyDbIndexOperation
     def dependent_from_migrations, do: [SomeOtherMigration.migration_name()]
   end
   ```

   For a plain `:drop` operation only `@table_name`, `@index_name` and `@operation_type :drop` are needed.

2. Callbacks and their defaults:

   `use Explorer.Migrator.HeavyDbIndexOperation` generates a default implementation for every callback
   the module does not define itself (see `Explorer.Migrator.HeavyDbIndexOperation.__before_compile__/1`).
   Define a callback explicitly only when the default does not fit.

   Basic callbacks (default: return the module attribute):
   - `table_name/0` - Returns `@table_name`
   - `operation_type/0` - Returns `@operation_type` (`:create`, `:drop`, or `:rename`)
   - `index_name/0` - Returns `@index_name`. For `:rename` operations, define it to return the **new** index name

   Operation-specific callbacks:
   - `dependent_from_migrations/0` - Returns list of migration names that must complete before this one (default: `[]`)
   - `update_cache/0` - Updates the in-memory cache when migration completes (default: no-op)
   - `running_other_heavy_migration_exists?/1` - Checks for conflicting migrations; it's called while the table is locked for the other heavy operations (default: `MigrationStatus.running_other_heavy_migration_for_table_exists?/2` on `@table_name`)

   Index operation callbacks. Defaults are generated for `:create` operations that declare `@query_string` or `@table_columns` (optionally `@unique_index true`) and for `:drop` operations. `:rename` operations and any other custom operation (constraint validation, column removal, primary key change, ...) must implement all four:
   - `db_index_operation/0` - Executes the index creation/deletion (default: `HeavyDbIndexOperationHelper.create_db_index/1` or `HeavyDbIndexOperationHelper.safely_drop_db_index/1`)
   - `check_db_index_operation_progress/0` - Checks if operation is in progress (default: `HeavyDbIndexOperationHelper.check_db_index_operation_progress/2` with the create/drop query string). In order to build a custom query string, you can use `HeavyDbIndexOperationHelper.create_index_query_string/3` or `HeavyDbIndexOperationHelper.drop_index_query_string/1`.
   - `db_index_operation_status/0` - Gets current operation status (default: `HeavyDbIndexOperationHelper.db_index_creation_status/1` or `HeavyDbIndexOperationHelper.db_index_dropping_status/1`)
   - `restart_db_index_operation/0` - Handles operation restart (default: `HeavyDbIndexOperationHelper.safely_drop_db_index/1`)

## Configuration Updates

### 1. Application.ex

Add your module to the `configurable_children` list in `apps/explorer/lib/explorer/application.ex`:

```elixir
configure_mode_dependent_process(
  Explorer.Migrator.HeavyDbIndexOperation.YourNewIndex,
  :indexer
)
```

### 2. Config Files

The configuration approach depends on whether the index operation should run on all instances or only for specific chain types:

#### Universal Index Operations (config.exs)

If the index operation should run on all Blockscout instances regardless of chain type, add it to the list of index operations in `apps/explorer/config/config.exs`:

```elixir
for index_operation <- [
      # Heavy DB index operations
      Explorer.Migrator.HeavyDbIndexOperation.CreateAddressesVerifiedIndex,
      Explorer.Migrator.HeavyDbIndexOperation.CreateLogsBlockHashIndex,
      # ... other index operations ...
      Explorer.Migrator.HeavyDbIndexOperation.YourNewIndex  # Add your module here
    ] do
  config :explorer, index_operation, enabled: true
end
```

This is appropriate for indexes that are fundamental to Blockscout's operation, such as those on `logs`, `internal_transactions`, or `token_transfers` tables.

#### Chain-Specific Index Operations (runtime.exs)

If the index operation is specific to certain chain types (e.g., only for Arbitrum or only for Optimism), configure it in `config/runtime.exs`:

```elixir
# Example for an Arbitrum-specific index
config :explorer, Explorer.Migrator.HeavyDbIndexOperation.YourNewIndex,
  enabled: ConfigHelper.chain_type() == :some_chain_type
```

This approach allows you to:
- Enable indexes only for specific chain types
- Use runtime environment variables for configuration of index operation

## Setting Up Cache Tracking

1. Add a new key to the MapCache in `apps/explorer/lib/explorer/chain/cache/background_migrations.ex`:
```elixir
use Explorer.Chain.MapCache,
  # ... existing keys ...
  key: :heavy_indexes_your_new_index_finished
```

2. Add a fallback handler:
```elixir
defp handle_fallback(:heavy_indexes_your_new_index_finished) do
  start_migration_status_task(
    YourNewIndex,
    &set_heavy_indexes_your_new_index_finished/1
  )
end
```

3. The cache value can then be accessed:
```elixir
# Check status
BackgroundMigrations.heavy_indexes_your_new_index_finished?()
```

## Operation Flow and Status Updates

The heavy index operation follows a specific state flow managed by a GenServer:

1. Initial Flow:
   ```
   :continue -> :initiate_index_operation -> :check_if_db_operation_need_to_be_started -> :check_db_index_operation_progress
   ```

2. Operation Execution:
   - When conditions are met (no conflicting operations, all dependencies completed), the migration is marked as `started` and `db_index_operation/0` is called
   - The conditions are checked and the migration is marked as `started` in one transaction holding an advisory lock on the table (`HeavyDbIndexOperationHelper.lock_table_for_heavy_db_operations/1`), so two heavy operations on the same table are never started at the same time, even on different nodes. The operation itself runs after the transaction
   - The `started` status stays after an application restart. A migration which is already started waits only for the heavy migrations on the table started before it, so several migrations found started on the same table are resumed one by one instead of waiting for each other forever
   - The next status check is scheduled using `check_interval` configuration (defaults to 10 minutes)

3. Status Updates:
   **Important Note:** Due to the default 10-minute check interval, there might be a delay between when an index operation actually completes and when its status is updated in the cache. For example, if an index creation takes only 1-2 seconds (common in new instances with empty databases), the cache will still not be updated for up to 10 minutes.

   Consider this when:
   - Implementing features that depend on index availability
   - Setting up development/testing environments
   - Configuring the check interval for your deployment needs

   You can adjust the check interval by setting the `MIGRATION_HEAVY_INDEX_OPERATIONS_CHECK_INTERVAL` environment variable.

## Best Practices

1. Consider dependencies between migrations carefully - ensure proper ordering of index operations when one depends on another.

2. Consider impact on Blockscout functionality:
   - Identify features that depend on the index being created
   - Implement appropriate handling for when the index is not yet available:
     ```elixir
     # Example of handling index-dependent functionality
     def fetch_data(params) do
       if BackgroundMigrations.heavy_indexes_your_new_index_finished?() do
         # Use optimized query that relies on the index
         fetch_with_index(params)
       else
         # Fallback behavior:
         # - Return limited/partial results
         # - Show "functionality temporarily unavailable" message
         # - Use alternative query path that doesn't require the index
         # - Return error with appropriate message
         handle_index_not_ready(params)
       end
     end
     ```
   - Consider adding index status checks to prevent:
     - Query timeouts
     - Excessive DB load from unindexed queries
     - Poor user experience
   - Document which features might be affected during index creation/deletion

3. Document index dependencies:
   - Which queries rely on this index
   - What performance impact to expect if the index is missing
   - Which features might need modification to handle index absence