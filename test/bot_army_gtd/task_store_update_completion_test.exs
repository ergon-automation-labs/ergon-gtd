defmodule BotArmyGtd.TaskStoreUpdateCompletionTest do
  @moduledoc """
  A task closed through the generic update path must carry its completion time.

  Measured 2026-12-11T14:22:55Z, closing AAR item 10: `gtd.task.update` with
  `status: "completed"` answered `ok: true`, `gtd.task.get` reported
  `status: "completed"` — and `completed_at: null`, because the four `.complete`
  paths used `completion_set/1` while the fifth (update) set only the status.
  Every task closed with `make gtd-task-update … status=completed` in this
  session carries a null completion time for that reason.

  The suite here is hermetic (no database), so this asserts the pure function and
  the one call site, the same shape as `task_store_completion_set_test.exs`.
  """
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyGtd.TaskStore

  describe "completion_fields/2" do
    test "moving an open task to completed sets the instant on both columns" do
      fields = TaskStore.completion_fields(%{status: "active"}, "completed")

      assert Map.has_key?(fields, "completed_at")
      assert fields["completed_at"] != nil
      # The completion IS the modification, the same rule `completion_set/1` holds.
      assert fields["updated_at"] == fields["completed_at"]
    end

    test "re-saving an already completed task does not reset when it finished" do
      assert TaskStore.completion_fields(%{status: "completed"}, "completed") == %{}
    end

    test "a status that is not completed adds nothing, leaving the schema to clear it" do
      # `Schemas.Task.clear_completed_at_when_open/1` owns reopening: this function
      # must not invent a second opinion about `completed_at`.
      assert TaskStore.completion_fields(%{status: "completed"}, "next_action") == %{}
      assert TaskStore.completion_fields(%{status: "active"}, "waiting_for") == %{}
    end
  end

  test "the update path merges the completion fields into its attrs" do
    source = File.read!("lib/bot_army_gtd/task_store.ex")

    # A fifth completion path that sets the status and forgets the instant is
    # exactly the bug this file was written for.
    assert source =~ ~r/\|>\s*Map\.merge\(completion_fields\(db_task, status\)\)/
    # And the status the merge decides on is the one the changeset writes.
    assert source =~ ~r/status = Map\.get\(payload, "status", db_task\.status\)/
  end

  test "the schema casts updated_at, or the merge would be dropped silently" do
    source = File.read!("lib/bot_army_gtd/schemas/task.ex")

    assert source =~ ~r/:completed_at,\s*\n\s*#.*\n(\s*#.*\n)*\s*:updated_at,/
  end
end
