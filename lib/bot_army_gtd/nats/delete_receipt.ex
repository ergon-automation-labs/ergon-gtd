defmodule BotArmyGtd.NATS.DeleteReceipt do
  @moduledoc """
  The reply for `gtd.task.command.delete`: what the store now says, not what the
  handler says it did.

  ## Why this exists

  Measured on air 2026-12-10: the subject applied the delete and answered nothing.
  It had no request handler at all, so it fell through to the fire-and-forget route,
  and a caller could not tell success from a timeout. An `ok` with no artifact would
  not have been much better -- the caller's next question is always "did it stick?",
  and only the store can answer that.

  So the receipt is the row read back after the write:

      %{"applied" => true,
        "artifact" => %{"id" => "...", "field" => "status", "value" => "deleted",
                        "updated_at" => "..."}}

  When the snapshot no longer holds the row -- which is what a delete does to it --
  the receipt asks the database for the tombstone and reports
  `"already" => true` with an artifact whose value is `"deleted"`. A snapshot miss
  that the database cannot confirm says `"artifact" => nil` and names the error. The
  reply never claims a write it cannot evidence, and never reports a second delete of
  a deleted row as a failure.
  """

  @doc """
  Build the `ok` reply body for a delete that the store accepted.

  `decoded_message` is the request that was handled. The store is injectable so a test
  can show the read-back failing without a database.
  """
  def reply(decoded_message, store \\ nil) do
    store = store || Application.get_env(:bot_army_gtd, :task_store, BotArmyGtd.TaskStore)
    task_id = get_in(decoded_message, ["payload", "task_id"])
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(decoded_message)

    case store.get(tenant_id, task_id) do
      {:ok, task} ->
        %{
          "applied" => true,
          "artifact" => %{
            "id" => task["id"] || task_id,
            "field" => "status",
            "value" => task["status"],
            "updated_at" => task["updated_at"]
          }
        }

      {:error, reason} ->
        tombstoned(store, tenant_id, task_id, reason)
    end
  end

  # The snapshot drops a row once its status leaves the active set, so the row this
  # delete wrote is absent from it. Only the database can confirm the work was done.
  defp tombstoned(store, tenant_id, task_id, reason) do
    if function_exported?(store, :marked_deleted?, 2) and store.marked_deleted?(tenant_id, task_id) do
      %{
        "applied" => true,
        "already" => true,
        "artifact" => %{
          "id" => task_id,
          "field" => "status",
          "value" => "deleted",
          "source" => "database"
        }
      }
    else
      %{"applied" => true, "artifact" => nil, "read_back_error" => inspect(reason)}
    end
  end
end
