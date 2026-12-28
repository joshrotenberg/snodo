defmodule Snodo.Extensions.Tasks.Store.SQLite.Migration.V3 do
  @moduledoc """
  Adds stable listing positions to the SQLite Tasks schema.

  Apply this module as an application-owned migration for version-two stores
  before enabling legacy `tasks/list`. It leaves task and event records intact.
  """

  use Ecto.Migration

  @schema_version 3
  @dialyzer {:nowarn_function, up: 0, down: 0}

  @spec current_version() :: pos_integer()
  def current_version, do: @schema_version

  @doc "Adds and backfills immutable positions for scoped task listing."
  def up do
    execute("""
    CREATE TABLE mcp_task_listing (
      position INTEGER PRIMARY KEY AUTOINCREMENT,
      task_id TEXT NOT NULL UNIQUE REFERENCES mcp_tasks(task_id) ON DELETE CASCADE,
      generation TEXT NOT NULL UNIQUE DEFAULT (lower(hex(randomblob(16))))
    )
    """)

    execute("""
    INSERT INTO mcp_task_listing (task_id)
    SELECT task_id FROM mcp_tasks ORDER BY created_at_us, task_id
    """)

    execute("""
    CREATE TRIGGER mcp_task_listing_insert AFTER INSERT ON mcp_tasks
    BEGIN
      INSERT INTO mcp_task_listing (task_id) VALUES (NEW.task_id);
    END
    """)

    execute("""
    UPDATE mcp_task_store_metadata
    SET schema_version = #{@schema_version}
    WHERE singleton = 1 AND schema_version = 2
    """)

    assert_version!(@schema_version)
  end

  @doc "Removes task listing positions while preserving task and event records."
  def down do
    execute("""
    UPDATE mcp_task_store_metadata
    SET schema_version = 2
    WHERE singleton = 1 AND schema_version = #{@schema_version}
    """)

    assert_version!(2)

    execute("DROP TRIGGER mcp_task_listing_insert")
    execute("DROP TABLE mcp_task_listing")
  end

  defp assert_version!(version) do
    execute("""
    INSERT INTO mcp_task_store_metadata (singleton, schema_version)
    SELECT 0, 0
    WHERE NOT EXISTS (
      SELECT 1 FROM mcp_task_store_metadata
      WHERE singleton = 1 AND schema_version = #{version}
    )
    """)
  end
end
