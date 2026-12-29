defmodule Snodo.Extensions.Tasks.Store.Listing do
  @moduledoc false

  @cursor_prefix "tasks1."
  @scan_batch_size 100

  @enforce_keys [:token]
  defstruct [:token, ordered: :gb_trees.empty(), keys: %{}]

  def new(epoch) do
    %__MODULE__{token: Base.url_encode64(:erlang.term_to_binary(epoch), padding: false)}
  end

  def from_tree(epoch, tree) do
    keys = Map.new(:gb_trees.to_list(tree), fn {key, id} -> {id, key} end)
    %{new(epoch) | ordered: tree, keys: keys}
  end

  def rebuild(epoch, entries) do
    entries
    |> Enum.sort_by(fn {id, _scope, created_at} ->
      {:ok, datetime, _offset} = DateTime.from_iso8601(created_at)
      {DateTime.to_unix(datetime, :microsecond), id}
    end)
    |> Enum.reduce(new(epoch), fn {id, scope, _created_at}, index -> insert(index, scope, id) end)
  end

  def insert(index, scope, id) do
    index = delete(index, id)
    key = {scope, System.unique_integer([:positive, :monotonic])}

    %{
      index
      | ordered: :gb_trees.insert(key, id, index.ordered),
        keys: Map.put(index.keys, id, key)
    }
  end

  def ensure(index, scope, id) do
    case index.keys do
      %{^id => {existing_scope, _position}} when existing_scope == scope -> index
      _missing_or_changed -> insert(index, scope, id)
    end
  end

  def delete(index, id) do
    case Map.pop(index.keys, id) do
      {nil, _keys} -> index
      {key, keys} -> %{index | ordered: :gb_trees.delete(key, index.ordered), keys: keys}
    end
  end

  def page(store, cursor, size, access) do
    with {:ok, position} <- decode_cursor(cursor),
         {:ok, rows, token} <- collect_page(store, {:first, position}, size + 1, access, []) do
      {page, remaining} = Enum.split(rows, size)
      next_cursor = if remaining != [], do: encode_cursor(token, page)
      {:ok, Enum.map(page, &elem(&1, 1)), next_cursor}
    end
  end

  def batch(index, scope, position, count, positions, fetch_visible) do
    with {:ok, iterator} <- iterator(index, scope, position, fetch_visible),
         {:ok, retained} <- retain(index, scope, positions, fetch_visible),
         {:ok, rows, next} <-
           collect(
             iterator,
             scope,
             count - length(retained),
             @scan_batch_size,
             retained,
             fetch_visible
           ) do
      case next do
        nil -> {:ok, rows, index.token}
        position -> {:continue, {index.token, position}, Enum.map(rows, &elem(&1, 0))}
      end
    end
  end

  defp iterator(index, scope, {:first, nil}, _fetch),
    do: {:ok, :gb_trees.iterator_from({scope, 0}, index.ordered)}

  defp iterator(%{token: token} = index, scope, {:scan, {token, position}}, _fetch),
    do: {:ok, :gb_trees.iterator_from({scope, position}, index.ordered)}

  defp iterator(_index, _scope, {:scan, {_token, _position}}, _fetch),
    do: {:error, :invalid_cursor}

  # A Memory page already in flight during upgrade may still carry a bare position.
  defp iterator(index, scope, {:scan, position}, _fetch) when is_integer(position),
    do: {:ok, :gb_trees.iterator_from({scope, position}, index.ordered)}

  defp iterator(index, scope, {:first, {token, position}}, fetch) do
    with true <- token == index.token,
         iterator = :gb_trees.iterator_from({scope, position}, index.ordered),
         {{cursor_scope, ^position}, id, next} when cursor_scope == scope <-
           :gb_trees.next(iterator),
         {:ok, _task} <- fetch.(id) do
      {:ok, next}
    else
      {:error, _reason} = error -> error
      _invalid -> {:error, :invalid_cursor}
    end
  end

  # Yield the store between batches, even with many expired, unreaped entries.
  defp collect_page(store, position, count, access, positions) do
    case GenServer.call(store, {:list_batch, position, count, positions, access}, :infinity) do
      {:continue, next, retained} -> collect_page(store, {:scan, next}, count, access, retained)
      result -> result
    end
  end

  defp retain(index, scope, positions, fetch) do
    Enum.reduce_while(positions, {:ok, []}, fn position, {:ok, rows} ->
      case fetch_position(index, scope, position, fetch) do
        {:ok, task} -> {:cont, {:ok, [{position, task} | rows]}}
        :not_found -> {:cont, {:ok, rows}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp fetch_position(index, scope, position, fetch) do
    case :gb_trees.lookup({scope, position}, index.ordered) do
      {:value, id} -> fetch.(id)
      :none -> :not_found
    end
  end

  defp collect(_iterator, _scope, 0, _budget, rows, _fetch),
    do: {:ok, Enum.reverse(rows), nil}

  defp collect(iterator, scope, _count, 0, rows, _fetch) do
    next =
      case :gb_trees.next(iterator) do
        {{entry_scope, position}, _id, _rest} when entry_scope == scope -> position
        _outside_scope -> nil
      end

    {:ok, Enum.reverse(rows), next}
  end

  defp collect(iterator, scope, count, budget, rows, fetch) do
    case :gb_trees.next(iterator) do
      {{entry_scope, position}, id, next} when entry_scope == scope ->
        case fetch.(id) do
          {:ok, task} ->
            collect(next, scope, count - 1, budget - 1, [{position, task} | rows], fetch)

          :not_found ->
            collect(next, scope, count, budget - 1, rows, fetch)

          {:error, _reason} = error ->
            error
        end

      _outside_scope ->
        {:ok, Enum.reverse(rows), nil}
    end
  end

  defp encode_cursor(token, page) do
    {position, _task} = List.last(page)
    @cursor_prefix <> Base.url_encode64(JSON.encode!([token, position]), padding: false)
  end

  defp decode_cursor(nil), do: {:ok, nil}

  defp decode_cursor(@cursor_prefix <> encoded)
       when byte_size(encoded) + byte_size(@cursor_prefix) <= 2_048 do
    with {:ok, json} <- Base.url_decode64(encoded, padding: false),
         {:ok, [token, position]} when is_binary(token) and is_integer(position) and position > 0 <-
           JSON.decode(json) do
      {:ok, {token, position}}
    else
      _invalid -> {:error, :invalid_cursor}
    end
  end

  defp decode_cursor(_cursor), do: {:error, :invalid_cursor}
end
