defmodule BotArmyGtd.TaskNoteStore do
  @moduledoc """
  Dated notes on a task, appended without rewriting the description.

  Every call site treats a note as bookkeeping: `_ = TaskNoteStore.append(...)`. So this
  module never raises into the write it documents. A missing table, a down database or a
  row with no tenant is a `{:error, _}` and a log line — the status change still lands, and
  the operator can see that the note did not.

  That matters because the tables arrive by migration: until `task_notes` exists in the
  deployed database, every append fails, and the only difference between "notes work" and
  "notes vanish" is whether the failure is loud.

  `BotArmyGtd.Repo` already answers with tuples instead of raising (the circuit-breaker
  repo), so the `rescue` here is the backstop for a store pointed at a plain repo or for a
  failure outside the adapter — not the primary contract.
  """

  import Ecto.Query

  require Logger

  alias BotArmyGtd.Repo
  alias BotArmyGtd.Schemas.TaskNote

  def append(task_id, tenant_id, attrs) do
    %TaskNote{}
    |> TaskNote.changeset(Map.merge(attrs, %{"task_id" => task_id, "tenant_id" => tenant_id}))
    |> Repo.insert()
  rescue
    error ->
      Logger.warning(
        "TaskNoteStore.append(#{inspect(task_id)}) failed: #{Exception.message(error)}"
      )

      {:error, error}
  end

  @doc """
  The notes on one task, newest first.

  `Repo.all` raises when the database circuit breaker is open (that is the runtime's
  contract for reads), and a raise here would take down the consumer that asked. So the
  failure is a value: `{:error, reason}`.
  """
  def list(task_id, tenant_id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)

    notes =
      from(n in TaskNote,
        where: n.task_id == ^task_id and n.tenant_id == ^tenant_id,
        order_by: [desc: n.inserted_at, desc: n.id],
        limit: ^limit
      )
      |> Repo.all()

    {:ok, notes}
  rescue
    error ->
      Logger.warning("TaskNote list(#{inspect(task_id)}) failed: #{Exception.message(error)}")
      {:error, :database_unavailable}
  end
end
