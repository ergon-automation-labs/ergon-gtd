defmodule BotArmyGtd.TaskStoreMissIsNotAbsenceTest do
  @moduledoc """
  A snapshot miss must not be reported as "this row does not exist".

  Measured 2026-12-11T14:30Z on air (0.9.28), a minute after the deploy restarted
  gtd: `gtd.task.get` answered `not_found` for every task completed before the
  boot — including one closed at 14:22:55Z that the same door had answered
  correctly four minutes earlier. `gtd.task.list` with `status: ["completed"]`
  answered `total_count 0` while the rows were in the database.

  Cause: `TaskStore` loads its snapshot from the ACTIVE statuses only
  (`Enum.reject(&(&1["status"] in ["deleted", "completed"]))`), and `:get`,
  `:update` and `:update_scoped` treated a snapshot miss as proof of absence. So
  the door that reads a closed task back was blind to exactly the records a
  read-back contract exists to check — and it went blind on restart, which is when
  someone audits. `{:complete, ...}` already had a database fallback; these three
  did not.
  """
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyGtd.TaskStore

  describe "task_uuid_or_nil/1" do
    test "casts a uuid" do
      assert TaskStore.task_uuid_or_nil("4e23b405-6e29-4da9-b1fb-4cbc24935c42") ==
               "4e23b405-6e29-4da9-b1fb-4cbc24935c42"
    end

    test "answers nil for anything that is not one, instead of raising" do
      # Before this change the snapshot was the cast guard: a bad id only reached
      # `Ecto.UUID.cast!/1` when the task was already known, so a raise was
      # unreachable. Without the snapshot in front, this is the only guard.
      assert TaskStore.task_uuid_or_nil("62b2f108") == nil
      assert TaskStore.task_uuid_or_nil("") == nil
      assert TaskStore.task_uuid_or_nil(nil) == nil
    end
  end

  describe "fetch_persisted/2" do
    test "a non-uuid answers :not_found without asking the database" do
      # The `with` refuses before `Repo.get/2`, so this test is safe without a
      # database — which is also why the gtd suite stays hermetic.
      assert TaskStore.fetch_persisted("default", "not-a-uuid") == {:error, :not_found}
    end
  end

  test "every existence check in the read and update paths asks the database" do
    source = File.read!("lib/bot_army_gtd/task_store.ex")

    # `:get` — the read-back door.
    assert source =~ ~r/\{:reply, fetch_persisted\(tenant_id, task_id\), state\}/

    # `:update` — no snapshot lookahead at all; the transaction asks the database.
    assert source =~ ~r/case task_uuid_or_nil\(task_id\) do/

    # `:update_scoped` — the transaction verifies the tenant in SQL, so it decides.
    assert source =~
             ~r/do_update_scoped_task\(Map\.get\(state, task_id\), task_id, tenant_id, payload, state\)/
  end

  test "the two handlers stop trusting the snapshot for existence" do
    source = File.read!("lib/bot_army_gtd/task_store.ex")

    # `:get` still reads the snapshot first — it is the fast path — but its miss
    # now asks the database instead of answering `not_found`.
    assert source =~
             ~r/case Map\.get\(state, task_id\) do\s*\n\s*nil ->\s*\n\s*# A miss is not evidence of absence/

    # `:update` does not look at the snapshot at all any more.
    assert source =~
             ~r/def handle_call\(\{:update, task_id, payload\}[\s\S]{0,600}?case task_uuid_or_nil\(task_id\) do/

    update_start =
      :binary.match(source, "def handle_call({:update, task_id, payload}") |> elem(0)

    next_handler =
      :binary.match(source, "def handle_call({:update_scoped,") |> elem(0)

    update_block = binary_part(source, update_start, next_handler - update_start)

    refute update_block =~ "Map.get(state, task_id)"
  end
end
