defmodule Snodo.Extensions.Tasks.Store.Postgres.Migration.V3 do
  @moduledoc """
  Adds stable pagination to the PostgreSQL Tasks schema.

  Apply this module as a separate application-owned migration after version
  two and before enabling legacy `tasks/list`. All task and event data is kept
  on upgrade and rollback.
  """

  use Ecto.Migration

  @schema_version 3
  @dialyzer {:nowarn_function, up: 0, up: 1, down: 0, down: 1}

  @spec current_version() :: pos_integer()
  def current_version, do: @schema_version

  @doc "Assigns a durable listing identity to each task insertion."
  def up(opts \\ []) when is_list(opts) do
    table_prefix = Keyword.get(opts, :prefix, prefix())
    change_version(table_prefix, 2, @schema_version)

    alter table(:mcp_tasks, prefix: table_prefix) do
      add(:listing_generation, :uuid)
    end

    table = qualified_table(table_prefix, "mcp_tasks")

    # An UPDATE keeps existing tasks visible to transactions with older snapshots.
    execute("UPDATE #{table} SET listing_generation = pg_catalog.gen_random_uuid()")

    execute("""
    ALTER TABLE #{table}
      ALTER COLUMN listing_generation SET DEFAULT pg_catalog.gen_random_uuid(),
      ALTER COLUMN listing_generation SET NOT NULL
    """)

    create(
      unique_index(:mcp_tasks, [:listing_generation],
        prefix: table_prefix,
        name: :mcp_tasks_listing_generation
      )
    )

    create(
      index(:mcp_tasks, [:inserted_at, :listing_generation],
        prefix: table_prefix,
        name: :mcp_tasks_listing_order
      )
    )
  end

  @doc "Removes listing metadata while retaining task and event records."
  def down(opts \\ []) when is_list(opts) do
    table_prefix = Keyword.get(opts, :prefix, prefix())
    change_version(table_prefix, @schema_version, 2)

    alter table(:mcp_tasks, prefix: table_prefix) do
      remove(:listing_generation)
    end
  end

  defp change_version(table_prefix, from, to) do
    execute("""
    DO $$
    BEGIN
      UPDATE #{qualified_table(table_prefix, "mcp_task_store_metadata")}
      SET schema_version = #{to}
      WHERE singleton = TRUE AND schema_version = #{from};

      IF NOT FOUND THEN
        RAISE EXCEPTION 'expected snodo Tasks schema version #{from}';
      END IF;
    END
    $$
    """)
  end

  defp qualified_table(nil, table), do: table

  defp qualified_table(table_prefix, table) do
    escaped = String.replace(table_prefix, "\"", "\"\"")
    "\"#{escaped}\".#{table}"
  end
end
