defmodule BotArmyGtd.Schemas.Task do
  @moduledoc """
  Ecto schema for GTD tasks.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: true}
  @foreign_key_type Ecto.UUID

  # The statuses that mean "not finished". A row that moves back into one of these is a
  # reopened task, and it may not keep the day it was finished — see
  # `clear_completed_at_when_open/1`.
  @open_statuses ~w(inbox next_action active claimed waiting_for someday_maybe reference)

  @set_aside_statuses ~w(someday_maybe waiting_for reference)

  @doc "The statuses that mean \"not finished\"."
  def open_statuses, do: @open_statuses

  @doc "Open, but not something to do now."
  def set_aside_statuses, do: @set_aside_statuses

  schema "tasks" do
    field(:title, :string)
    field(:description, :string)
    field(:status, :string, default: "active")
    field(:priority, :string, default: "normal")
    field(:context, :string)
    field(:source, :string, default: "user")
    field(:source_metadata, :map)
    field(:due_date, :date)
    field(:completed_at, :naive_datetime)
    field(:project_id, :string)
    field(:goal_id, :string)
    field(:parent_task_id, Ecto.UUID)
    field(:labels, {:array, :string}, default: [])
    field(:tenant_id, Ecto.UUID)
    field(:user_id, Ecto.UUID)
    field(:result, :map)
    field(:generated_by_ai, :boolean, default: false)
    field(:plan_id, Ecto.UUID)
    field(:plan_order, :integer)
    field(:verified_by, :string)
    field(:verification, :map, default: nil)

    # Relationships - parent_task_id stored as string for simplicity
    belongs_to(:parent_task, __MODULE__,
      foreign_key: :parent_task_id,
      type: Ecto.UUID,
      define_field: false
    )

    has_many(:subtasks, __MODULE__, foreign_key: :parent_task_id)

    # Plan relationship
    belongs_to(:plan, BotArmyGtd.Schemas.Plan,
      foreign_key: :plan_id,
      type: Ecto.UUID,
      define_field: false
    )

    timestamps()
  end

  @doc false
  def changeset(task, attrs) do
    task
    |> cast(attrs, [
      :title,
      :description,
      :status,
      :priority,
      :context,
      :source,
      :source_metadata,
      :due_date,
      :completed_at,
      # Cast so `TaskStore.completion_fields/2` can make a completion's
      # `updated_at` the same instant as its `completed_at`. No payload maps
      # straight onto this key, so a caller cannot set it.
      :updated_at,
      :project_id,
      :goal_id,
      :parent_task_id,
      :labels,
      :tenant_id,
      :user_id,
      :result,
      :generated_by_ai,
      :plan_id,
      :plan_order,
      :verified_by,
      :verification
    ])
    |> validate_required([:title, :tenant_id])
    |> validate_inclusion(:status, [
      "inbox",
      "next_action",
      "waiting_for",
      "someday_maybe",
      "reference",
      "done",
      "deleted",
      "active",
      "claimed",
      "completed",
      "archived"
    ])
    |> validate_inclusion(:priority, ["low", "normal", "high", "urgent"])
    |> clear_completed_at_when_open()
  end

  # `completed_at` is the day she finished it, and readers count closures by that date
  # rather than by status (`BotArmyGtd.GraphSource`), so a reopened task that kept it would
  # still be counted as finished on every graph. One rule, in the one place every write
  # goes through, so an undo — from the bridge, her panel, or a bot — cannot leave the two
  # facts disagreeing.
  #
  # The rule is "clear on an open status", not "set only when completed": archiving a
  # finished task keeps the day it was finished, which is a fact worth keeping.
  defp clear_completed_at_when_open(changeset) do
    if get_field(changeset, :status) in @open_statuses and
         get_field(changeset, :completed_at) != nil do
      put_change(changeset, :completed_at, nil)
    else
      changeset
    end
  end
end
