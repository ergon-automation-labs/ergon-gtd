defmodule BotArmyGtd.TaskStoreCompletionSetTest do
  @moduledoc """
  `.complete` must move `updated_at`, or a caller watching that column reads "nothing
  happened" about a write that landed.

  Measured 2026-12-10T22:22:41Z while proving the read-back contract: the completion
  receipt reported `updated_at` 22:22:41 — the value the row had before the 22:22:49Z
  `.complete`. The artifact was honest (it reported the column), but a caller using
  `updated_at` to detect its own write would have concluded it had not landed.

  Cause: every completion path used `Repo.update_all/3`, which does not run
  `timestamps()`'s update autogenerate — that belongs to `Repo.update/1`. So all four
  paths now share `completion_set/1`, and a path that forgets is not expressible.
  """
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyGtd.TaskStore

  test "the completion set moves updated_at to the completion instant" do
    completed_at = ~N[2026-12-10 22:22:49]

    set = TaskStore.completion_set(completed_at)

    assert set[:status] == "completed"
    assert set[:completed_at] == completed_at
    # Before the fix this key was absent and the column kept its pre-write value.
    assert Keyword.has_key?(set, :updated_at)
    assert set[:updated_at] == completed_at
  end

  test "every completion path builds its set from the one function" do
    # Source-level, because the alternative is four live database paths in the unit
    # suite. A fifth path that writes `set: [status: "completed", …]` by hand would
    # not touch `updated_at`, and this test is the thing that fails when that happens.
    source = File.read!("lib/bot_army_gtd/task_store.ex")

    hand_built =
      Regex.scan(~r/set: \[status: "completed", completed_at:/, source)

    assert hand_built == [],
           "a completion path builds its own set list instead of completion_set/1"
  end
end
