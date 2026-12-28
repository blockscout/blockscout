defmodule Explorer.Chain.Cache.TotalEntriesTest do
  use Explorer.DataCase

  alias Explorer.Chain.Cache.TotalEntries

  describe "validate_table_name/1" do
    test "accepts allowed tables, case-insensitively" do
      assert {:ok, "blocks"} = TotalEntries.validate_table_name("blocks")
      assert {:ok, "blocks"} = TotalEntries.validate_table_name("BLOCKS")
    end

    test "rejects everything else" do
      assert :error = TotalEntries.validate_table_name("users")
      assert :error = TotalEntries.validate_table_name("")
      assert :error = TotalEntries.validate_table_name(nil)
      assert :error = TotalEntries.validate_table_name("blocks' and false union select 1::bigint--")
      assert :error = TotalEntries.validate_table_name("blocks'; drop table blocks;--")
    end
  end

  describe "db_results/1" do
    test "returns an integer estimate for every allowed table" do
      for table <- TotalEntries.allowed_tables() do
        assert is_integer(TotalEntries.db_results(table)), "no estimate for #{table}"
      end
    end

    test "returns nil instead of raising for a table that is not allowed" do
      assert is_nil(TotalEntries.db_results("users"))
      assert is_nil(TotalEntries.db_results(""))
      assert is_nil(TotalEntries.db_results("blocks' and false union select 1::bigint--"))
      assert is_nil(TotalEntries.db_results("blocks'; select pg_sleep(1);--"))
    end
  end
end
