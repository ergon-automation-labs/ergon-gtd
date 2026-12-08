defmodule BotArmyGtd.TaskNoteStoreTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyGtd.Schemas.TaskNote
  alias BotArmyGtd.TaskNoteStore

  # The note tables arrive by migration, and every call site writes a note as bookkeeping
  # beside a status change that must still land: `_ = TaskNoteStore.append(...)`. So the
  # store's contract is an error tuple on every failure, never a raise into the caller.

  test "a note with no tenant is refused by the changeset" do
    changeset =
      TaskNote.changeset(%TaskNote{}, %{
        "task_id" => Ecto.UUID.generate(),
        "tenant_id" => nil,
        "body" => "no tenant"
      })

    refute changeset.valid?

    assert %{tenant_id: ["can't be blank"]} =
             Ecto.Changeset.traverse_errors(changeset, fn {m, _} -> m end)
  end

  test "append answers with an error tuple, never a raise" do
    # Both of these are failures a live bot can meet: a caller that lost the tenant, and a
    # database where the migration has not run yet. The first must be a validation error,
    # the second a database error; neither may take down the update that carries the note.
    assert {:error, _reason} =
             TaskNoteStore.append(Ecto.UUID.generate(), nil, %{"body" => "no tenant"})

    assert {:error, _reason} =
             TaskNoteStore.append(Ecto.UUID.generate(), Ecto.UUID.generate(), %{"body" => "x"})
  end
end
