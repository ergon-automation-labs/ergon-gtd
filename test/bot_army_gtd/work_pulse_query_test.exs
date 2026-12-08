defmodule BotArmyGtd.WorkPulseQueryTest do
  use ExUnit.Case, async: true

  @moduletag :work_pulse

  import Ecto.Query, only: [from: 2, dynamic: 2]

  alias BotArmyGtd.Schemas.Task
  alias BotArmyGtd.WorkPulse

  @tenant "00000000-0000-0000-0000-000000000001"
  @monday ~D[2026-10-19]

  # `gtd.work.weekly` shipped a `fragment("CASE WHEN ? ...", ^a_dynamic)`, which is not a query at
  # all: it raised on the first call over the wire while every pure test over `build/3` passed,
  # because nothing had ever handed that query to Ecto. These two queries are built at runtime —
  # a field name spliced into `field/2`, a status list spliced into an aggregate filter — so the
  # only thing that proves they are queries is compiling them. `Plan` does that without a
  # database: it is the same planner that refused the broken one.
  defp plan(query) do
    {planned, params, _cache} = Ecto.Query.Planner.plan(query, :all, Ecto.Adapters.Postgres)
    {planned, params}
  end

  defp plans?(query) do
    plan(query)
    true
  rescue
    _ -> false
  end

  test "the project aggregate query compiles" do
    query = WorkPulse.aggregate_query(@tenant)
    {_planned, params} = plan(query)

    # Both the open count and the oldest open date have to be conditional, or "open" silently
    # becomes "total" and the page calls a finished project dormant.
    ast = inspect(query, limit: :infinity)
    assert length(String.split(ast, "filter(")) - 1 == 2

    # The status list is bound once per conditional, then the tenant.
    closed = ["done", "completed", "deleted", "archived"]
    assert [{^closed, ^closed}, {^closed, ^closed}, {_cast, dumped_tenant}] = params
    assert byte_size(dumped_tenant) == 16
  end

  test "both queries count a task against the project row that owns it" do
    # `tasks.project_id` is text and holds sentinels: `_inbox` (1,154 rows), `system-improvement`,
    # and ids whose project row is gone. Grouping by the column put a 399-arrival "(unnamed
    # project)" at the top of /circling. The join is the definition, so both queries need it.
    for query <- [
          WorkPulse.aggregate_query(@tenant),
          WorkPulse.weekly_query(@tenant, :inserted_at, @monday)
        ] do
      ast = inspect(query, limit: :infinity)
      assert ast =~ "left_join: p1 in BotArmyGtd.Schemas.Project"
      assert ast =~ "p1.tenant_id == t0.tenant_id"
      assert ast =~ "?::text"
    end
  end

  test "both weekly queries compile, one per date column" do
    for field <- [:inserted_at, :completed_at] do
      query = WorkPulse.weekly_query(@tenant, field, @monday)
      {_planned, params} = plan(query)
      ast = inspect(query, limit: :infinity)

      assert ast =~ "date_trunc('week'"
      assert ast =~ to_string(field)
      assert inspect(params) =~ @tenant
    end
  end

  test "the check would have caught the query that shipped broken" do
    # The shape that failed: a `dynamic` handed to a fragment as an argument.
    filter = dynamic([t], t.status not in ^["done"])

    broken =
      from(t in Task,
        group_by: t.project_id,
        select: %{open: count(fragment("CASE WHEN ? THEN 1 END", ^filter))}
      )

    refute plans?(broken)

    # And it passes what it should pass, so a `plans?/1` that always answered false would fail here.
    assert plans?(WorkPulse.aggregate_query(@tenant))
  end
end
