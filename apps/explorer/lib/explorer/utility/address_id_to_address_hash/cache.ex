# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Utility.AddressIdToAddressHash.Cache do
  @moduledoc """
  Keeps the most recently used `address_hash` ↔ `address_id` mappings of
  `Explorer.Utility.AddressIdToAddressHash` in ETS, so that resolving them does
  not query the database every time.

  The application never changes or deletes a mapping once it is created, so a
  cached one needs no invalidation as long as the database keeps it too. A cached
  mapping the database has lost is dangerous: the `address_id` sequence gives its
  id to another hash, and rows written with the cached id are attributed to the
  wrong address, since nothing references the mappings with a foreign key. The
  database loses mappings in two ways:

    * A mapping created inside a transaction is gone if the transaction rolls
      back, so only the mappings read or created outside of a transaction are
      cached, see `put/3`.
    * A failover to a lagging asynchronous replica, or a restore, loses the
      latest committed mappings, and so can a crash of a server that doesn't
      flush its commits (`synchronous_commit = off`). The application reaches
      the new database only through new connections, so every connection of
      `Explorer.Repo` or `Explorer.Repo.Replica1` asks the server it has reached
      for its identity, before it serves any query, and the cache is invalidated
      whenever the identity is one that no connection has seen since the cache
      started, see `add_invalidation_on_connect/1` and
      `invalidate_on_new_server/1`. The identity changes whenever the server
      process is started, the server recovers from the crash of a backend, a
      replica is promoted, the connection reaches another server, or the
      database is created anew. A server that doesn't tell its identity in full
      is taken for a new one every time. A reconnect to a server that is
      already known, after a client-side timeout for instance, keeps the cache:
      connections are dropped all the time, and that server has lost nothing.

  An invalidation starts a new epoch rather than emptying the tables. Every entry
  keeps the epoch in which the read that it came from began, and lookups take
  only the entries of the current epoch. So a read that is under way while the
  cache is invalidated never fills it, even if the read ends after the
  invalidation, and a lookup that overlaps an invalidation misses. The entries of
  past epochs are never accessed again, so they are the first ones to be evicted.

  A connection pooler (PgBouncer and the like) can keep the connections of the
  application open through a failover or a restore. The cache can't notice it
  then, so the instances have to be restarted after a failover to an
  asynchronous replica, or a restore, unless the cache is disabled. The same
  goes for mappings that are deleted or replaced in a running database by hand.

  Each direction is kept in its own table. A table holds at most `:cache_max_size`
  entries of the `Explorer.Utility.AddressIdToAddressHash` config
  (`CACHE_ADDRESS_ID_MAX_SIZE`); a pair cached in both tables takes about 240
  bytes. Every entry keeps the time of its last access, and once a table outgrows
  the limit, its least recently used entries are evicted until it is 10% below
  the limit.

  The cache is started only when `:cache_max_size` is positive. While it is not
  running, every lookup misses and nothing is cached.
  """

  use GenServer

  alias Explorer.Chain.Hash
  alias Explorer.Utility.AddressIdToAddressHash

  @ids_table :address_hash_to_address_id_cache
  @hashes_table :address_id_to_address_hash_cache
  @epoch_table :address_id_to_address_hash_cache_epoch

  # What tells the database a connection has reached from the ones that may hold
  # other mappings: the time the cumulative statistics were reset (see below), the
  # start of the server process (a restart, a restore, another server), whether it
  # is a replica (a promotion happens without a restart), its address (servers
  # behind one host name), and the oid of the database (dropped and created anew).
  #
  # When a backend crashes, the postmaster stays up and only recovers the
  # database, so its start time stays the same, though the recovery can lose
  # commits just like a restart. The server discards its cumulative statistics on
  # every crash recovery, which sets their reset time, and that is the one sign of
  # the recovery a connection can see. It comes first: a server that doesn't tell
  # it has no identity, see `server_identity/1`. A reset of the statistics by hand
  # changes the identity as well, which costs only cache hits.
  @server_identity_query """
  SELECT (SELECT stats_reset FROM pg_stat_bgwriter),
         pg_postmaster_start_time(),
         pg_is_in_recovery(),
         inet_server_addr(),
         inet_server_port(),
         (SELECT oid FROM pg_database WHERE datname = current_database())
  """

  @byte_count Hash.Address.byte_count()

  # The number of entries the eviction estimates the cutoff access from.
  @sample_size 10_000

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @impl true
  def init(_) do
    :ets.new(@ids_table, [:set, :named_table, :public, write_concurrency: true])
    :ets.new(@hashes_table, [:set, :named_table, :public, write_concurrency: true])

    # Created last: the cache takes and stores nothing until the epoch is set.
    :ets.new(@epoch_table, [:set, :named_table, :public, read_concurrency: true])
    :ets.insert(@epoch_table, {:epoch, new_epoch()})

    {:ok, nil}
  end

  @impl true
  def handle_cast(:evict, state) do
    max_size = max_size()

    evict(@ids_table, max_size)
    evict(@hashes_table, max_size)

    {:noreply, state}
  end

  @doc """
  Makes the given repo options run `invalidate_on_new_server/1` whenever a
  connection of the repo pool connects, before the connection serves any query:
  DBConnection gives a connection to its clients only once its `:after_connect`
  callback returns. A callback the options already have runs after it.

  The options are returned as they are while the cache is disabled.
  """
  @spec add_invalidation_on_connect(Keyword.t()) :: Keyword.t()
  def add_invalidation_on_connect(repo_options) do
    if enabled?() do
      Keyword.update(repo_options, :after_connect, with_invalidation(nil), &with_invalidation/1)
    else
      repo_options
    end
  end

  @doc """
  Invalidates the cache unless the database server that `connection` has reached
  is one that a connection has reached before, see the moduledoc. The cache is
  invalidated as well if the server doesn't tell its identity.

  It is the `:after_connect` callback of the repo pools, so it never raises: a
  callback that raises makes the connection reconnect over and over.
  """
  @spec invalidate_on_new_server(DBConnection.conn()) :: :ok
  def invalidate_on_new_server(connection) do
    case server_identity(connection) do
      {:ok, identity} ->
        # Invalidated before the server is recorded, so that a connection that
        # finds the server known never serves a query ahead of the invalidation.
        if not known_server?(identity) do
          invalidate()
          remember_server(identity)
        end

      :error ->
        invalidate()
    end

    :ok
  end

  @doc """
  Invalidates every cached mapping by starting a new epoch, see the moduledoc.
  """
  @spec invalidate() :: :ok
  def invalidate do
    :ets.insert(@epoch_table, {:epoch, new_epoch()})

    :ok
  rescue
    # Nothing is cached while the cache isn't running.
    ArgumentError -> :ok
  end

  @doc """
  Returns the current epoch, see the moduledoc, or `nil` while the cache isn't
  running. Take it before reading mappings from the database, and pass it to
  `put/3` along with them.
  """
  @spec epoch() :: pos_integer() | nil
  def epoch do
    :ets.lookup_element(@epoch_table, :epoch, 2)
  rescue
    ArgumentError -> nil
  end

  @doc """
  Tells whether the cache is configured to run, that is, whether its size limit is
  positive.
  """
  @spec enabled?() :: boolean()
  def enabled?, do: max_size() > 0

  @doc """
  Looks up the address ids of the given address hashes.

  Returns the ids found, by address hash, and the values that are not cached, in
  the given order. Values other than `Hash.Address` structs are never cached, so
  they are always among the latter.
  """
  @spec get_ids([Hash.Address.t() | term()]) :: {%{Hash.Address.t() => non_neg_integer()}, [term()]}
  def get_ids(address_hashes) do
    get(address_hashes, fn
      %Hash{bytes: bytes}, epoch -> access(@ids_table, bytes, epoch)
      _, _epoch -> nil
    end)
  end

  @doc """
  Looks up the address hashes of the given address ids.

  Returns the hashes found, by address id, and the values that are not cached, in
  the given order. Values other than integers are never cached, so they are
  always among the latter.
  """
  @spec get_hashes([non_neg_integer() | term()]) :: {%{non_neg_integer() => Hash.Address.t()}, [term()]}
  def get_hashes(address_ids) do
    get(address_ids, fn
      address_id, epoch when is_integer(address_id) ->
        with bytes when is_binary(bytes) <- access(@hashes_table, address_id, epoch) do
          %Hash{byte_count: @byte_count, bytes: bytes}
        end

      _, _epoch ->
        nil
    end)
  end

  @doc """
  Caches the given `{address_id, address_hash}` mappings, which `repo` has just
  returned for a read that began in `read_epoch`, see `epoch/0`.

  Nothing is cached if the cache has been invalidated since the read began, or if
  `repo` returned the mappings inside a transaction: they are committed only with
  the transaction, which can still roll back.
  """
  @spec put([{non_neg_integer(), Hash.Address.t()}], Ecto.Repo.t(), pos_integer() | nil) :: :ok
  def put([], _repo, _read_epoch), do: :ok
  def put(_mappings, _repo, nil), do: :ok

  def put(mappings, repo, read_epoch) do
    # The entries keep `read_epoch`, so they are never taken if the cache is
    # invalidated after this check, even while they are being inserted.
    if read_epoch == epoch() and not repo.in_transaction?() do
      insert(mappings, read_epoch)
    end

    :ok
  end

  defp get(keys, access_fun) do
    case epoch() do
      nil -> {%{}, keys}
      lookup_epoch -> get_in_epoch(keys, access_fun, lookup_epoch)
    end
  rescue
    # The tables go away with the process.
    ArgumentError -> {%{}, keys}
  end

  # A lookup that overlaps an invalidation may have taken entries of the epoch
  # that the invalidation ended, so it misses entirely then.
  defp get_in_epoch(keys, access_fun, lookup_epoch) do
    result = split_found(keys, &access_fun.(&1, lookup_epoch))

    if epoch() == lookup_epoch, do: result, else: {%{}, keys}
  end

  defp split_found(keys, access_fun) do
    {found, missing} =
      Enum.reduce(keys, {%{}, []}, fn key, {found, missing} ->
        case access_fun.(key) do
          nil -> {found, [key | missing]}
          value -> {Map.put(found, key, value), missing}
        end
      end)

    {found, Enum.reverse(missing)}
  end

  # Returns the value cached for `key` in `epoch`, and records the access. The
  # access doesn't change the epoch of the entry, so it can't revive an entry that
  # an invalidation ended in the meantime.
  defp access(table, key, epoch) do
    case :ets.lookup(table, key) do
      [{^key, value, _last_access, ^epoch}] ->
        :ets.update_element(table, key, {3, next_access()})
        value

      _ ->
        nil
    end
  end

  defp insert(mappings, epoch) do
    :ets.insert(
      @ids_table,
      Enum.map(mappings, fn {address_id, %Hash{bytes: bytes}} -> {bytes, address_id, next_access(), epoch} end)
    )

    :ets.insert(
      @hashes_table,
      Enum.map(mappings, fn {address_id, %Hash{bytes: bytes}} -> {address_id, bytes, next_access(), epoch} end)
    )

    max_size = max_size()

    if :ets.info(@ids_table, :size) > max_size or :ets.info(@hashes_table, :size) > max_size do
      GenServer.cast(__MODULE__, :evict)
    end
  rescue
    # The tables go away with the process.
    ArgumentError -> :ok
  end

  # The `:after_connect` callback that invalidates the cache if the connection
  # has reached a new server, and then runs the given one, if any.
  defp with_invalidation(nil), do: {__MODULE__, :invalidate_on_new_server, []}

  defp with_invalidation(after_connect) do
    fn connection ->
      invalidate_on_new_server(connection)
      run_after_connect(after_connect, connection)
    end
  end

  # Without the reset time of the statistics a crash recovery can't be told from
  # a reconnect, so the server has no identity then.
  defp server_identity(connection) do
    case Postgrex.query(connection, @server_identity_query, []) do
      {:ok, %Postgrex.Result{rows: [[statistics_reset | _] = identity]}} when not is_nil(statistics_reset) ->
        {:ok, identity}

      _ ->
        :error
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  # The servers are kept in the epoch table, so they are forgotten along with the
  # cached mappings if the process is started anew.
  defp known_server?(identity) do
    :ets.member(@epoch_table, {:server, identity})
  rescue
    # Nothing is cached while the cache isn't running.
    ArgumentError -> false
  end

  defp remember_server(identity) do
    :ets.insert(@epoch_table, {{:server, identity}, true})

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp run_after_connect({module, function, args}, connection), do: apply(module, function, [connection | args])
  defp run_after_connect(fun, connection), do: fun.(connection)

  # Unique within the runtime, so that an epoch never comes back, not even in the
  # cache started anew after a crash.
  defp new_epoch, do: :erlang.unique_integer([:positive])

  # Strictly increasing, so that no two entries share their last access and the
  # eviction cutoff separates the entries exactly.
  defp next_access, do: :erlang.unique_integer([:monotonic, :positive])

  defp evict(table, max_size) do
    size = :ets.info(table, :size)

    if size > max_size do
      # Going below the limit leaves room for new entries, so that the eviction
      # doesn't run again after every insert.
      count = size - (max_size - div(max_size, 10))

      if delete_least_recently_used(table, size, count) > 0, do: evict(table, max_size)
    end

    :ok
  end

  # Deletes about `count` of the `size` entries of `table`, those accessed least
  # recently, and returns the number of deleted entries.
  #
  # Sorting the whole table by access would take too long and too much memory, so
  # the access below which `count` entries lie is estimated from a sample. The
  # entries are spread over the table by the hash of their key, so its first
  # entries are a random sample with respect to their accesses. A table that fits
  # into the sample is sorted whole, so exactly `count` entries are deleted there.
  defp delete_least_recently_used(table, size, count) when count >= size do
    :ets.delete_all_objects(table)

    size
  end

  defp delete_least_recently_used(table, size, count) do
    case :ets.select(table, [{{:_, :_, :"$1", :_}, [], [:"$1"]}], @sample_size) do
      {accesses, _continuation} ->
        sample_size = length(accesses)
        index = (count * sample_size) |> div(size) |> max(1) |> min(sample_size - 1)
        cutoff = accesses |> Enum.sort() |> Enum.at(index)

        :ets.select_delete(table, [{{:_, :_, :"$1", :_}, [{:<, :"$1", cutoff}], [true]}])

      :"$end_of_table" ->
        0
    end
  end

  defp max_size do
    Application.get_env(:explorer, AddressIdToAddressHash, [])[:cache_max_size] || 0
  end
end
