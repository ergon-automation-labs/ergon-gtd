defmodule BotArmyGtd.InboxItemStore do
  @moduledoc """
  In-memory inbox item storage for the GTD bot.

  This GenServer maintains the in-memory state of all inbox items while Ecto handles
  persistence to PostgreSQL. On init, it loads all inbox items from the database.
  Every mutation (create, update) is persisted to the database before updating state.

  ## API

  - `create/1` - Create a new inbox item
  - `claim_for_parse/1` - Claim an item for its one parse (idempotence)
  - `mark_processed/1` - Mark item as processed
  - `mark_discarded/1` - Mark item as discarded
  - `get/1` - Retrieve an inbox item by ID
  - `list_pending/0` - List all pending inbox items
  - `list_all/0` - List all inbox items
  """

  use GenServer
  require Logger
  import Ecto.Query, only: [from: 2]
  alias BotArmyGtd.Repo
  alias BotArmyGtd.Schemas.InboxItem

  @server __MODULE__

  # API

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: @server)
  end

  @doc """
  Create a new inbox item from payload.

  Returns `{:ok, item}` with the created item, or `{:error, reason}`.
  """
  def create(payload) when is_map(payload) do
    GenServer.call(@server, {:create, payload})
  end

  @doc """
  Claim an inbox item for its one parse, atomically.

  The LLM parse is a fan-out: on 2026-12-14 two `llm_proxy` instances each
  answered one `llm.response.parse` and GTD created two tasks for one inbox
  item, because nothing recorded that the item had already been parsed. The
  status transition `pending -> clarified` is a single conditional UPDATE, so
  exactly one caller can win regardless of how many handlers, nodes or
  redeliveries see the same item.

  Returns `{:ok, item}` for the winner, `{:error, :already_claimed}` for a
  duplicate parse, `{:error, :not_found}` for an id this store has never seen.
  """
  @spec claim_for_parse(String.t()) ::
          {:ok, map()} | {:error, :already_claimed | :not_found | :database_error}
  def claim_for_parse(item_id) when is_binary(item_id) do
    GenServer.call(@server, {:claim_for_parse, item_id})
  end

  @doc """
  Return a claimed item to `pending`, so a parse that failed can be retried.

  The claim is the retry guard: leaving an item `clarified` after its task
  failed to store would turn the next attempt into a "duplicate".
  """
  @spec reopen(String.t()) :: {:ok, map()} | {:error, :not_found | :database_error}
  def reopen(item_id) when is_binary(item_id) do
    GenServer.call(@server, {:reopen, item_id})
  end

  @doc """
  Mark an inbox item as processed.

  Returns `{:ok, item}` or `{:error, :not_found}`.
  """
  def mark_processed(item_id) when is_binary(item_id) do
    GenServer.call(@server, {:mark_processed, item_id})
  end

  @doc """
  Mark an inbox item as discarded.

  Returns `{:ok, item}` or `{:error, :not_found}`.
  """
  def mark_discarded(item_id) when is_binary(item_id) do
    GenServer.call(@server, {:mark_discarded, item_id})
  end

  @doc """
  Retrieve an inbox item by ID, scoped to a tenant.

  Returns `{:ok, item}` or `{:error, :not_found}`.
  """
  def get(tenant_id, item_id) when is_binary(tenant_id) and is_binary(item_id) do
    GenServer.call(@server, {:get, tenant_id, item_id})
  end

  @doc """
  List all pending inbox items for a tenant.

  Returns `{:ok, items}`.
  """
  def list_pending(tenant_id) when is_binary(tenant_id) do
    GenServer.call(@server, {:list_pending, tenant_id})
  end

  @doc """
  List all inbox items for a tenant including processed and discarded.

  Returns `{:ok, items}`.
  """
  def list_all(tenant_id) when is_binary(tenant_id) do
    GenServer.call(@server, {:list_all, tenant_id})
  end

  @doc """
  Clear all inbox items (for testing).

  Returns `:ok`.
  """
  def clear do
    GenServer.call(@server, :clear)
  end

  # Callbacks

  @impl true
  def init(_opts) do
    Logger.info("InboxItemStore started")
    # Load all inbox items from database
    # Gracefully handle database unavailability (e.g., in tests)
    state =
      try do
        items = Repo.all(InboxItem)

        Enum.reduce(items, %{}, fn item, acc ->
          Map.put(acc, item.id |> to_string(), schema_to_map(item))
        end)
      rescue
        _ ->
          Logger.warning(
            "Could not load inbox items from database (database unavailable). Starting with empty state."
          )

          %{}
      end

    {:ok, state}
  end

  @impl true
  def handle_call({:create, payload}, _from, state) do
    item_id = Ecto.UUID.generate()
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    changeset =
      InboxItem.changeset(
        %InboxItem{id: item_id},
        %{
          "tenant_id" => payload["tenant_id"],
          "user_id" => Map.get(payload, "user_id"),
          "raw_text" => payload["raw_text"],
          "source" => Map.get(payload, "source", "user"),
          "source_metadata" => Map.get(payload, "source_metadata"),
          "received_at" => now,
          "status" => "pending"
        }
      )

    case Repo.insert(changeset) do
      {:ok, db_item} ->
        item = schema_to_map(db_item)
        new_state = Map.put(state, item_id, item)
        Logger.info("Created inbox item in database: #{item_id}")
        {:reply, {:ok, item}, new_state}

      {:error, changeset} ->
        Logger.error("Failed to create inbox item: #{inspect(changeset.errors)}")
        {:reply, {:error, :database_error}, state}
    end
  end

  @impl true
  def handle_call({:claim_for_parse, item_id}, _from, state) do
    case Ecto.UUID.cast(item_id) do
      :error ->
        {:reply, {:error, :not_found}, state}

      {:ok, item_uuid} ->
        now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

        query =
          from(i in InboxItem,
            where: i.id == ^item_uuid and i.status == "pending"
          )

        case Repo.update_all(query,
               set: [status: "clarified", processed_at: now, updated_at: now]
             ) do
          {1, nil} ->
            case Repo.get(InboxItem, item_uuid) do
              nil ->
                {:reply, {:error, :not_found}, state}

              db_item ->
                item = schema_to_map(db_item)
                Logger.info("Claimed inbox item for parsing: #{item_id}")
                {:reply, {:ok, item}, Map.put(state, item_id, item)}
            end

          {0, nil} ->
            # Zero rows means either the item is gone or it is no longer pending.
            # Those are different answers for the caller: a replayed parse is not
            # an error, and an unknown id must not be reported as one.
            case Repo.get(InboxItem, item_uuid) do
              nil ->
                {:reply, {:error, :not_found}, state}

              _already ->
                {:reply, {:error, :already_claimed}, state}
            end
        end
    end
  rescue
    error ->
      Logger.error("Failed to claim inbox item #{item_id}: #{Exception.message(error)}")
      {:reply, {:error, :database_error}, state}
  end

  @impl true
  def handle_call({:reopen, item_id}, _from, state) do
    case Ecto.UUID.cast(item_id) do
      :error ->
        {:reply, {:error, :not_found}, state}

      {:ok, item_uuid} ->
        now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

        query =
          from(i in InboxItem,
            where: i.id == ^item_uuid and i.status == "clarified"
          )

        case Repo.update_all(query, set: [status: "pending", processed_at: nil, updated_at: now]) do
          {1, nil} ->
            case Repo.get(InboxItem, item_uuid) do
              nil ->
                {:reply, {:error, :not_found}, state}

              db_item ->
                item = schema_to_map(db_item)
                Logger.info("Reopened inbox item after a failed parse: #{item_id}")
                {:reply, {:ok, item}, Map.put(state, item_id, item)}
            end

          {0, nil} ->
            {:reply, {:error, :not_found}, state}
        end
    end
  rescue
    error ->
      Logger.error("Failed to reopen inbox item #{item_id}: #{Exception.message(error)}")
      {:reply, {:error, :database_error}, state}
  end

  @impl true
  def handle_call({:mark_processed, item_id}, _from, state) do
    case Map.get(state, item_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      _item ->
        item_uuid = Ecto.UUID.cast!(item_id)

        case execute_mark_processed_transaction(item_uuid) do
          {:ok, updated_db_item} ->
            updated_item = schema_to_map(updated_db_item)
            new_state = Map.put(state, item_id, updated_item)
            Logger.info("Marked inbox item as processed: #{item_id}")
            {:reply, {:ok, updated_item}, new_state}

          {:error, :not_found} ->
            {:reply, {:error, :not_found}, state}

          {:error, changeset} ->
            Logger.error("Failed to mark inbox item as processed: #{inspect(changeset.errors)}")
            {:reply, {:error, :database_error}, state}
        end
    end
  end

  @impl true
  def handle_call({:mark_discarded, item_id}, _from, state) do
    case Map.get(state, item_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      _item ->
        item_uuid = Ecto.UUID.cast!(item_id)

        case execute_mark_discarded_transaction(item_uuid) do
          {:ok, updated_db_item} ->
            updated_item = schema_to_map(updated_db_item)
            new_state = Map.put(state, item_id, updated_item)
            Logger.info("Marked inbox item as discarded: #{item_id}")
            {:reply, {:ok, updated_item}, new_state}

          {:error, :not_found} ->
            {:reply, {:error, :not_found}, state}

          {:error, changeset} ->
            Logger.error("Failed to mark inbox item as discarded: #{inspect(changeset.errors)}")
            {:reply, {:error, :database_error}, state}
        end
    end
  end

  @impl true
  def handle_call({:get, tenant_id, item_id}, _from, state) do
    case Map.get(state, item_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      item ->
        # Verify tenant_id matches
        if item["tenant_id"] == tenant_id do
          {:reply, {:ok, item}, state}
        else
          {:reply, {:error, :not_found}, state}
        end
    end
  end

  @impl true
  def handle_call({:list_pending, tenant_id}, _from, state) do
    # If state is empty, try to load from database (handles startup failure scenario)
    state_to_use =
      if map_size(state) == 0 do
        try do
          items = Repo.all(InboxItem)
          Logger.info("InboxItemStore recovered #{length(items)} items from database")

          Enum.reduce(items, %{}, fn item, acc ->
            Map.put(acc, item.id |> to_string(), schema_to_map(item))
          end)
        rescue
          _ ->
            Logger.warning("InboxItemStore recovery from database failed, using empty state")
            state
        end
      else
        state
      end

    items =
      state_to_use
      |> Map.values()
      |> Enum.filter(fn item -> item["tenant_id"] == tenant_id and item["status"] == "pending" end)

    {:reply, {:ok, items}, state_to_use}
  end

  @impl true
  def handle_call({:list_all, tenant_id}, _from, state) do
    # If state is empty, try to load from database (handles startup failure scenario)
    state_to_use =
      if map_size(state) == 0 do
        try do
          items = Repo.all(InboxItem)
          Logger.info("InboxItemStore recovered #{length(items)} items from database")

          Enum.reduce(items, %{}, fn item, acc ->
            Map.put(acc, item.id |> to_string(), schema_to_map(item))
          end)
        rescue
          _ ->
            Logger.warning("InboxItemStore recovery from database failed, using empty state")
            state
        end
      else
        state
      end

    items = state_to_use |> Map.values() |> Enum.filter(&(&1["tenant_id"] == tenant_id))
    {:reply, {:ok, items}, state_to_use}
  end

  @impl true
  def handle_call(:clear, _from, _state) do
    Logger.debug("Clearing all inbox items")
    Repo.delete_all(InboxItem)
    {:reply, :ok, %{}}
  end

  # Helper function to convert Ecto schema to map for GenServer state
  defp schema_to_map(%InboxItem{} = item) do
    %{
      "id" => Ecto.UUID.cast!(item.id) |> to_string(),
      "tenant_id" => item.tenant_id |> to_string(),
      "user_id" => if(item.user_id, do: item.user_id |> to_string(), else: nil),
      "raw_text" => item.raw_text,
      "source" => item.source,
      "source_metadata" => item.source_metadata,
      "received_at" => item.received_at |> BotArmyLibraryRuntime.Timestamp.utc_iso8601(),
      "processed_at" =>
        if(item.processed_at,
          do: item.processed_at |> BotArmyLibraryRuntime.Timestamp.utc_iso8601(),
          else: nil
        ),
      "status" => item.status,
      "created_at" => item.inserted_at |> BotArmyLibraryRuntime.Timestamp.utc_iso8601(),
      "updated_at" => item.updated_at |> BotArmyLibraryRuntime.Timestamp.utc_iso8601()
    }
  end

  defp execute_mark_processed_transaction(item_uuid) do
    BotArmyGtd.Repo.transaction(fn ->
      with db_item when db_item != nil <- Repo.get(InboxItem, item_uuid),
           now <- NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second),
           changeset <-
             InboxItem.changeset(db_item, %{"status" => "clarified", "processed_at" => now}),
           {:ok, updated} <- Repo.update(changeset) do
        updated
      else
        nil -> BotArmyGtd.Repo.rollback(:not_found)
        {:error, changeset} -> BotArmyGtd.Repo.rollback(changeset)
      end
    end)
  end

  defp execute_mark_discarded_transaction(item_uuid) do
    BotArmyGtd.Repo.transaction(fn ->
      with db_item when db_item != nil <- Repo.get(InboxItem, item_uuid),
           changeset <- InboxItem.changeset(db_item, %{"status" => "discarded"}),
           {:ok, updated} <- Repo.update(changeset) do
        updated
      else
        nil -> BotArmyGtd.Repo.rollback(:not_found)
        {:error, changeset} -> BotArmyGtd.Repo.rollback(changeset)
      end
    end)
  end
end
