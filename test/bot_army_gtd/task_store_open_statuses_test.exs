defmodule BotArmyGtd.TaskStoreOpenStatusesTest do
  use ExUnit.Case

  @moduletag :stores

  alias BotArmyGtd.Schemas.Task
  alias BotArmyGtd.TaskStore

  @tenant "00000000-0000-0000-0000-000000000001"

  setup do
    if Process.whereis(TaskStore) == nil, do: start_supervised!({TaskStore, []})
    original_state = :sys.get_state(TaskStore)

    on_exit(fn ->
      if Process.whereis(TaskStore), do: :sys.replace_state(TaskStore, fn _ -> original_state end)
    end)

    :ok
  end

  test "a restart loads every open status, someday included, and nothing finished" do
    [%{params: [{statuses, _type}]}] = TaskStore.open_tasks_query().wheres

    assert "someday_maybe" in statuses
    assert Enum.sort(statuses) == Enum.sort(Task.open_statuses())
    refute Enum.any?(~w(done deleted completed archived), &(&1 in statuses))
  end

  test "no load path keeps its own list of statuses" do
    source = File.read!("lib/bot_army_gtd/task_store.ex")

    refute source =~ ~s(t.status in ["active", "inbox"])
    assert length(Regex.scan(~r/open_tasks_query\(\)\n\s+\|> BotArmyGtd\.Repo\.all/, source)) == 4
  end

  test "set-aside tasks are listed, after everything that can be done now" do
    put_tasks([{"a", "someday_maybe"}, {"b", "inbox"}, {"c", "waiting_for"}, {"d", "active"}])

    {:ok, tasks} = TaskStore.list_prioritized(@tenant)

    assert Enum.map(tasks, & &1["id"]) == ["b", "d", "a", "c"]
  end

  test "someday tasks can be asked for by name" do
    put_tasks([{"a", "someday_maybe"}, {"b", "inbox"}])

    assert {:ok, [%{"id" => "a"}]} = TaskStore.list(@tenant, %{"status" => "someday_maybe"})

    assert {:ok, {[%{"id" => "a"}], 1}} =
             TaskStore.search(@tenant, "*", %{"status" => "someday_maybe"})
  end

  defp put_tasks(rows) do
    :sys.replace_state(TaskStore, fn _ ->
      Map.new(rows, fn {id, status} ->
        {id, %{"id" => id, "tenant_id" => @tenant, "title" => id, "status" => status}}
      end)
    end)
  end
end
