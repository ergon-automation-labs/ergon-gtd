defmodule BotArmyGtd.ProjectNoteStore do
  @moduledoc """
  Dated notes on a project — the same shape as `BotArmyGtd.TaskNoteStore`, keyed by
  `project_id`, and the same rule: a note never raises into the write it documents.
  """

  import Ecto.Query

  require Logger

  alias BotArmyGtd.Repo
  alias BotArmyGtd.Schemas.ProjectNote

  def append(project_id, tenant_id, attrs) do
    %ProjectNote{}
    |> ProjectNote.changeset(
      Map.merge(attrs, %{"project_id" => project_id, "tenant_id" => tenant_id})
    )
    |> Repo.insert()
  rescue
    error ->
      Logger.warning(
        "ProjectNoteStore.append(#{inspect(project_id)}) failed: #{Exception.message(error)}"
      )

      {:error, error}
  end

  @doc """
  The notes on one project, newest first.

  `Repo.all` raises when the database circuit breaker is open (that is the runtime's
  contract for reads), and a raise here would take down the consumer that asked. So the
  failure is a value: `{:error, reason}`.
  """
  def list(project_id, tenant_id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)

    notes =
      from(n in ProjectNote,
        where: n.project_id == ^project_id and n.tenant_id == ^tenant_id,
        order_by: [desc: n.inserted_at, desc: n.id],
        limit: ^limit
      )
      |> Repo.all()

    {:ok, notes}
  rescue
    error ->
      Logger.warning(
        "ProjectNote list(#{inspect(project_id)}) failed: #{Exception.message(error)}"
      )

      {:error, :database_unavailable}
  end
end
