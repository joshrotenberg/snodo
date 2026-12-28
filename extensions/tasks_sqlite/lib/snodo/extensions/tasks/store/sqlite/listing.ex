defmodule Snodo.Extensions.Tasks.Store.SQLite.Listing do
  @moduledoc false

  import Ecto.Query

  alias Snodo.Extensions.Tasks.Store.SQLite.MetadataRow
  alias Snodo.Extensions.Tasks.Store.SQLite.Persistence
  alias Snodo.Extensions.Tasks.Store.SQLite.TaskRow
  alias Snodo.Extensions.Tasks.Store.SQLite.Timestamp

  @cursor_prefix "sqlite-tasks1."
  @scan_size 100

  def decode_cursor(_identity, nil), do: {:ok, nil}

  def decode_cursor(identity, @cursor_prefix <> encoded)
      when byte_size(encoded) + byte_size(@cursor_prefix) <= 2_048 do
    with {:ok, json} <- Base.url_decode64(encoded, padding: false),
         {:ok, [token, position, record]} when is_binary(record) <- JSON.decode(json),
         true <- token == identity_token(identity),
         {:ok, position} <- Timestamp.bounded(position) do
      {:ok, {position, record}}
    else
      _invalid -> {:error, :invalid_cursor}
    end
  end

  def decode_cursor(_identity, _cursor), do: {:error, :invalid_cursor}

  def page(config, anchor, scope, size, now_us) do
    live = live_metadata(now_us)

    with :ok <- check_listing_membership(config, scope, now_us),
         {:ok, position} <- validate_anchor(config, live, anchor, scope),
         keys = collect_visible(config, live, scope, position, size + 1, []),
         {page, remaining} = Enum.split(keys, size),
         {:ok, tasks} <- read_page(config, page) do
      next_cursor = if remaining != [], do: encode_cursor(config.identity, List.last(page))
      {:ok, tasks, next_cursor}
    end
  end

  defp check_listing_membership(config, scope, now_us) do
    count_matches =
      from metadata in MetadataRow,
        where: metadata.singleton == 1,
        select:
          fragment("(SELECT count(*) FROM mcp_tasks) = (SELECT count(*) FROM mcp_task_listing)")

    if config.repo.one(count_matches, timeout: config.timeout) == 1 do
      :ok
    else
      missing =
        from task in TaskRow,
          left_join: listing in "mcp_task_listing",
          on: listing.task_id == task.task_id,
          where: is_nil(listing.position),
          where: is_nil(task.expires_at_us) or task.expires_at_us > ^now_us,
          order_by: [asc: task.task_id],
          select: {task.task_id, task.authorization_scope},
          limit: @scan_size

      check_missing_rows(config, missing, scope, nil)
    end
  end

  defp check_missing_rows(config, missing, scope, after_id) do
    query =
      if is_nil(after_id),
        do: missing,
        else: from(task in missing, where: task.task_id > ^after_id)

    rows = config.repo.all(query, timeout: config.timeout)

    case Enum.find(rows, fn {_id, encoded} ->
           Persistence.authorization_scope_matches?(encoded, scope)
         end) do
      {id, _encoded} ->
        {:error, {:corrupt_store, id, :missing_listing_position}}

      nil when length(rows) == @scan_size ->
        {last_id, _encoded} = List.last(rows)
        check_missing_rows(config, missing, scope, last_id)

      nil ->
        :ok
    end
  end

  defp live_metadata(now_us) do
    from task in TaskRow,
      join: listing in "mcp_task_listing",
      on: listing.task_id == task.task_id,
      where: is_nil(task.expires_at_us) or task.expires_at_us > ^now_us,
      select: {listing.position, listing.generation, task.task_id, task.authorization_scope}
  end

  defp validate_anchor(_config, _live, nil, _scope), do: {:ok, nil}

  defp validate_anchor(config, live, {position, record}, scope) do
    query = from [_task, listing] in live, where: listing.position == ^position

    with {^position, ^record, _id, encoded_scope} <-
           config.repo.one(query, timeout: config.timeout),
         true <- Persistence.authorization_scope_matches?(encoded_scope, scope) do
      {:ok, position}
    else
      _invalid -> {:error, :invalid_cursor}
    end
  end

  # Read only scope and cursor metadata until there is a full, authorized page.
  defp collect_visible(config, live, scope, position, count, rows) do
    query =
      live
      |> after_position(position)
      |> order_by([_task, listing], asc: listing.position)
      |> limit(@scan_size)

    batch = config.repo.all(query, timeout: config.timeout)

    page =
      batch
      |> Enum.filter(fn {_position, _generation, _id, encoded_scope} ->
        Persistence.authorization_scope_matches?(encoded_scope, scope)
      end)
      |> Enum.take(count)

    retained = Enum.reverse(page, rows)
    remaining = count - length(page)

    if length(batch) == @scan_size and remaining > 0 do
      {last_position, _generation, _id, _scope} = List.last(batch)
      collect_visible(config, live, scope, last_position, remaining, retained)
    else
      Enum.reverse(retained)
    end
  end

  defp after_position(query, nil), do: query

  defp after_position(query, position) do
    from [_task, listing] in query, where: listing.position > ^position
  end

  defp read_page(_config, []), do: {:ok, []}

  defp read_page(config, keys) do
    ids = Enum.map(keys, &elem(&1, 2))

    query =
      from task in TaskRow,
        join: listing in "mcp_task_listing",
        on: listing.task_id == task.task_id,
        where: task.task_id in ^ids,
        order_by: [asc: listing.position]

    query
    |> config.repo.all(timeout: config.timeout)
    |> Enum.reduce_while({:ok, []}, fn row, {:ok, tasks} ->
      case Persistence.decode_task_row(row) do
        {:ok, snapshot} -> {:cont, {:ok, [snapshot.task | tasks]}}
        {:error, reason} -> {:halt, {:error, {:corrupt_store, row.task_id, reason}}}
      end
    end)
    |> reverse_tasks()
  end

  defp reverse_tasks({:ok, tasks}), do: {:ok, Enum.reverse(tasks)}
  defp reverse_tasks(error), do: error

  defp encode_cursor(identity, {position, generation, _id, _scope}) do
    data = [identity_token(identity), position, generation]
    @cursor_prefix <> Base.url_encode64(JSON.encode!(data), padding: false)
  end

  defp identity_token(identity),
    do: Base.url_encode64(:erlang.term_to_binary(identity), padding: false)
end
