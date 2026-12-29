defmodule Snodo.Extensions.Tasks.StatusPublication do
  @moduledoc false

  alias Snodo.Extensions.Tasks.Snapshot
  alias Snodo.Extensions.Tasks.Store
  alias Snodo.Extensions.Tasks.Task, as: ProtocolTask
  alias Snodo.Subscription.Event
  alias Snodo.Subscription.Hub

  @enforce_keys [:hub, :extension_id, :filter, :access, :created_at]
  defstruct [:hub, :extension_id, :filter, :access, :created_at]

  @type t :: %__MODULE__{
          hub: Hub.server(),
          extension_id: String.t(),
          filter: map(),
          access: Store.access(),
          created_at: String.t()
        }

  @type prepare :: (Store.ref(), ProtocolTask.t() -> t() | nil)

  def prepare(nil, _context), do: nil

  # Stores may need the persisted task to decide whether its creator can read
  # it. Resolve the request context after the task is stored and claimed.
  def prepare(target, context) do
    fn store, task -> authorize(target, store, context, task) end
  end

  defp authorize(target, store, context, %ProtocolTask{} = task) do
    case Store.authorize(store, context, {:get, task.id}) do
      {:ok, access} ->
        struct!(__MODULE__, Map.merge(target, %{access: access, created_at: task.created_at}))

      {:error, _reason} ->
        nil
    end
  end

  # Queue only the identity of the committed version, not the task result or
  # the request context. Recheck the authorized view before submitting to the hub.
  def marker(%Snapshot{task: task, revision: revision}),
    do: {task.id, revision, task.created_at, task.last_updated_at}

  def publish(%__MODULE__{} = publication, store, {id, revision, created_at, last_updated_at}) do
    with true <- created_at == publication.created_at,
         {:ok,
          %Snapshot{
            revision: ^revision,
            task:
              %ProtocolTask{id: ^id, created_at: ^created_at, last_updated_at: ^last_updated_at} =
                task
          }} <- Store.get(store, id, publication.access) do
      event = Event.extension(publication.extension_id, publication.filter, task)
      _result = Hub.publish(publication.hub, event)
      :ok
    else
      _stale_or_unavailable -> :ok
    end
  rescue
    _exception -> :ok
  catch
    _kind, _reason -> :ok
  end
end
