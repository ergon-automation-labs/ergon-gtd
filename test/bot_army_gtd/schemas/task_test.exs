defmodule BotArmyGtd.Schemas.TaskTest do
  use ExUnit.Case, async: true
  @moduletag :schemas

  alias BotArmyGtd.Schemas.Task

  @tenant "00000000-0000-0000-0000-000000000001"
  @finished ~N[2026-11-26 04:49:09]

  defp completed do
    %Task{
      id: Ecto.UUID.generate(),
      title: "Sweep the porch",
      status: "completed",
      completed_at: @finished,
      tenant_id: @tenant
    }
  end

  defp changeset(task, attrs), do: Task.changeset(task, Map.put(attrs, :tenant_id, @tenant))

  test "a task reopened to an open status forgets the day it was finished" do
    for status <- ~w(inbox next_action active claimed waiting_for someday_maybe reference) do
      changeset = changeset(completed(), %{status: status})

      assert changeset.valid?, "#{status} should be a legal status"

      assert Ecto.Changeset.get_change(changeset, :completed_at, :none) == nil,
             "#{status} must clear completed_at"
    end
  end

  test "an update that does not name a status keeps the completion it had" do
    # A patch that only renames a finished task must not quietly reopen it.
    changeset = changeset(completed(), %{title: "Sweep the porch and the steps"})

    assert Ecto.Changeset.get_field(changeset, :status) == "completed"
    assert Ecto.Changeset.get_field(changeset, :completed_at) == @finished
  end

  test "archiving a finished task keeps the day it was finished" do
    changeset = changeset(completed(), %{status: "archived"})

    assert Ecto.Changeset.get_field(changeset, :completed_at) == @finished
  end

  test "a task that was never completed is unaffected by the rule" do
    task = %Task{
      id: Ecto.UUID.generate(),
      title: "Sweep the porch",
      status: "active",
      tenant_id: @tenant
    }

    changeset = changeset(task, %{status: "next_action"})

    assert Ecto.Changeset.get_field(changeset, :completed_at) == nil
    assert Ecto.Changeset.get_change(changeset, :completed_at) == nil
  end
end
