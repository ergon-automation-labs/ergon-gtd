defmodule BotArmyGtd.WorkPulse do
  @moduledoc """
  Arrivals and completions per project per week — the facts a "circling the drain" question needs.

  ## What this door can and cannot answer, measured rather than assumed

  GTD keeps three dated facts about a task: `inserted_at`, `completed_at`, and `updated_at`.
  The first two are *history*; the third is only the **latest** write, so a task edited in
  November and again in December has one date and no record of the November touch.

  There is no per-task event table: `task_checkouts` holds a few dozen rows against 2,027 tasks
  and is used for agent coordination, not as a log; `task_notes` exists as of 0.9.11 and holds
  the notes written since, which is not a record of the work before it; `log_entries` exists and
  is empty. So this door reports
  **arrivals per week and completions per week** — both real — and a project's **last touch as
  a single date**, never as a weekly series. A caller that draws a weekly touch curve would be
  drawing an interpolation.

  That limitation is the honest half of this door's answer, and it is why `note/1` says it out
  loud: the instrument that would answer "how many weeks has this project been open and moving"
  is a per-task event log, which is not written.

  ## Shape

      %{
        "window" => %{"from" => "2026-09-14", "to" => "2026-12-07", "weeks" => 12},
        "projects" => [
          %{
            "id" => "…", "name" => "…", "status" => "active",
            "open" => 12, "oldest_open" => "2026-05-01", "oldest_open_days" => 220,
            "last_touch" => "2026-12-05", "created" => 40, "completed" => 9,
            "weeks" => [%{"week" => "2026-W49", "created" => 3, "completed" => 1}, …]
          }
        ],
        "unassigned" => %{"open" => 5, "created" => 11, "completed" => 2},
        "totals" => %{
          "projects" => 57, "open" => 443,
          "created_in_window" => 611, "completed_in_window" => 61
        },
        "note" => "…"
      }
  """

  import Ecto.Query

  alias BotArmyGtd.Repo
  alias BotArmyGtd.Schemas.{Project, Task}

  @default_weeks 12
  @max_weeks 52
  @closed ~w(done completed deleted archived)

  @doc """
  The pulse for one tenant over `weeks` ISO weeks ending in the week that contains `now`.
  """
  def weekly(tenant_id, opts \\ []) do
    weeks = opts[:weeks] || @default_weeks
    weeks = weeks |> to_int(@default_weeks) |> min(@max_weeks) |> max(1)
    now = opts[:now] || NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    with {:ok, tenant} <- cast_tenant(tenant_id) do
      {from, _to} = window(now, weeks)

      try do
        data = %{
          aggregates: project_aggregates(tenant),
          created: weekly_counts(tenant, :inserted_at, from),
          completed: weekly_counts(tenant, :completed_at, from),
          projects: list_projects(tenant)
        }

        {:ok, build(data, weeks, now)}
      rescue
        # A read that raises through a request/reply door answers nothing at all, and the caller
        # cannot tell that from a timeout. Say what happened instead.
        e -> {:error, {:read_failed, Exception.message(e)}}
      end
    end
  end

  @doc """
  The answer, from rows already read. Public and pure so the arithmetic can be tested without a
  database: a view whose policy is only reachable through a query is a view nobody can check.

  `data` is `%{aggregates: %{project_id => %{open:, created:, completed:, oldest_open:, last_touch:}},
  created: %{project_id => %{week_start => n}}, completed: %{...}, projects: [%{id:, name:, status:}]}`.
  """
  def build(data, weeks, now) do
    {_from, monday} = window(now, weeks)
    buckets = 0..(weeks - 1)//1 |> Enum.map(&week_of(&1, monday)) |> Enum.reverse()
    aggregates = data[:aggregates] || %{}
    # `date_trunc('week', ...)` comes back from Postgres as a timestamp, and the buckets are
    # %Date{}s. Comparing the two silently counts nothing: the first live answer had every
    # project's arrivals at 0 while the totals said 41 completions. The keys are dates here,
    # whatever the caller hands over.
    weeks_created = normalize_week_keys(data[:created])
    weeks_completed = normalize_week_keys(data[:completed])
    projects = data[:projects] || []
    names = Map.new(projects, &{to_string(&1.id), &1.name})
    statuses = Map.new(projects, &{to_string(&1.id), &1.status})

    rows =
      (Map.keys(aggregates) ++ Map.keys(weeks_created) ++ Map.keys(weeks_completed))
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.uniq()
      |> Enum.map(&project_row(&1, aggregates, weeks_created, weeks_completed, buckets, now))
      |> Enum.map(fn row ->
        row
        |> Map.put("name", Map.get(names, row["id"], "(unnamed project)"))
        |> Map.put("status", Map.get(statuses, row["id"], "unknown"))
      end)
      |> Enum.sort_by(&{-(&1["created"] || 0), &1["name"]})

    unassigned_block = unassigned(aggregates, weeks_created, weeks_completed, buckets)

    %{
      "window" => %{
        # NOT Enum.min(buckets): a %Date{} compares by :day before :month, so the minimum of a
        # span of Mondays is whichever one lands earliest in the month. Buckets are oldest-first.
        "from" => Date.to_iso8601(List.first(buckets)),
        "to" => Date.to_iso8601(monday),
        "weeks" => weeks
      },
      "projects" => rows,
      "unassigned" => unassigned_block,
      # One sum, from the two things the page can draw: the project rows and the unassigned block.
      # Two ways of counting the same completions disagreed the first time this ran.
      "totals" => %{
        "projects" => length(projects),
        "open" => sum(rows, "open") + unassigned_block["open"],
        "created_in_window" => sum(rows, "created") + unassigned_block["created"],
        "completed_in_window" => sum(rows, "completed") + unassigned_block["completed"]
      },
      "note" => note(weeks)
    }
  end

  defp cast_tenant(tenant_id) do
    case Ecto.UUID.cast(tenant_id || "") do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :bad_tenant_id}
    end
  end

  # ISO weeks start on Monday. The window is `weeks` Mondays back from the Monday of `now`'s week,
  # so the first bucket is a whole week and the last one is the week we are standing in.
  defp window(now, weeks) do
    date = NaiveDateTime.to_date(now)
    this_monday = Date.add(date, -(Date.day_of_week(date) - 1))
    from = Date.add(this_monday, -7 * (weeks - 1))
    {from, this_monday}
  end

  defp week_of(0, monday), do: monday
  defp week_of(n, monday), do: Date.add(monday, -7 * n)

  defp week_label(%Date{} = date) do
    {year, week} = :calendar.iso_week_number({date.year, date.month, date.day})
    "#{year}-W#{String.pad_leading(to_string(week), 2, "0")}"
  end

  @doc false
  # Exposed so `work_pulse_query_test.exs` can turn it into SQL without a database. Both queries
  # here are built at runtime from a field name and a status list, and one of them shipped broken
  # because the pure tests never asked Ecto to compile it.
  def weekly_query(tenant, field, from_week) do
    from_dt = NaiveDateTime.new!(from_week, ~T[00:00:00])

    from(t in Task,
      left_join: p in Project,
      on: p.tenant_id == t.tenant_id and fragment("?::text", p.id) == t.project_id,
      where:
        t.tenant_id == ^tenant and not is_nil(field(t, ^field)) and field(t, ^field) >= ^from_dt,
      group_by: [p.id, fragment("date_trunc('week', ?)", field(t, ^field))],
      select: {p.id, fragment("date_trunc('week', ?)", field(t, ^field)), count(t.id)}
    )
  end

  defp weekly_counts(tenant, field, from_week) do
    tenant
    |> weekly_query(field, from_week)
    |> Repo.all()
    |> Enum.reduce(%{}, fn {project_id, week, count}, acc ->
      key = to_string(project_id || "")
      Map.update(acc, key, %{to_date(week) => count}, &Map.put(&1, to_date(week), count))
    end)
  end

  @doc false
  def aggregate_query(tenant) do
    # `filter/2` on the aggregate, not `fragment("CASE WHEN ? ...", ^a_dynamic)`: a `dynamic`
    # spliced into a fragment argument is not a valid query, and this one only showed up when the
    # door was asked over the wire — the pure `build/3` tests never reached the database.
    # `tasks.project_id` is a text column and holds sentinels that are not projects — `_inbox`
    # (1,154 rows), `system-improvement` — plus ids whose project row is gone. Grouping by the
    # join is the only definition of "this task belongs to a project" that matches the project
    # list the page draws from; grouping by the column put a 399-arrival "(unnamed project)" at
    # the top of the page.
    from(t in Task,
      left_join: p in Project,
      on: p.tenant_id == t.tenant_id and fragment("?::text", p.id) == t.project_id,
      where: t.tenant_id == ^tenant,
      group_by: p.id,
      select: %{
        project_id: p.id,
        open: filter(count(t.id), t.status not in ^@closed),
        created: count(t.id),
        completed: count(t.completed_at),
        oldest_open: filter(min(t.inserted_at), t.status not in ^@closed),
        last_touch: max(t.updated_at)
      }
    )
  end

  defp project_aggregates(tenant) do
    tenant
    |> aggregate_query()
    |> Repo.all()
    |> Map.new(fn row -> {to_string(row.project_id || ""), row} end)
  end

  defp list_projects(tenant) do
    from(p in Project,
      where: p.tenant_id == ^tenant,
      select: %{id: p.id, name: p.name, status: p.status}
    )
    |> Repo.all()
  end

  defp project_row(id, aggregates, weeks_created, weeks_completed, buckets, now) do
    agg =
      Map.get(aggregates, id, %{
        open: 0,
        created: 0,
        completed: 0,
        oldest_open: nil,
        last_touch: nil
      })

    created = Map.get(weeks_created, id, %{})
    completed = Map.get(weeks_completed, id, %{})
    today = NaiveDateTime.to_date(now)

    %{
      "id" => id,
      "open" => agg.open || 0,
      "created" => count_in_buckets(created, buckets),
      "completed" => count_in_buckets(completed, buckets),
      "created_total" => agg.created || 0,
      "completed_total" => agg.completed || 0,
      "oldest_open" => iso(agg.oldest_open),
      "oldest_open_days" => age_days(agg.oldest_open, today),
      "last_touch" => iso(agg.last_touch),
      "weeks" =>
        Enum.map(buckets, fn week ->
          %{
            "week" => week_label(week),
            "created" => Map.get(created, week, 0),
            "completed" => Map.get(completed, week, 0)
          }
        end)
    }
  end

  defp unassigned(aggregates, weeks_created, weeks_completed, buckets) do
    agg = Map.get(aggregates, "", %{open: 0, created: 0, completed: 0})
    created = Map.get(weeks_created, "", %{})
    completed = Map.get(weeks_completed, "", %{})

    %{
      "open" => agg.open || 0,
      "created" => count_in_buckets(created, buckets),
      "completed" => count_in_buckets(completed, buckets),
      "created_total" => agg.created || 0,
      "completed_total" => agg.completed || 0,
      # Named for the reader: rows no project row owns — the project was never set, or the id is
      # the inbox, or the project is gone. A view that quietly dropped them would make the total
      # disagree with the number of open tasks. 
      "weekly" =>
        Enum.map(buckets, fn week ->
          %{
            "week" => week_label(week),
            "created" => Map.get(created, week, 0),
            "completed" => Map.get(completed, week, 0)
          }
        end)
    }
  end

  defp count_in_buckets(counts, buckets),
    do: Enum.reduce(buckets, 0, &(Map.get(counts, &1, 0) + &2))

  # %{project_id => %{week => count}}: the week keys are the ones that need to be dates.
  defp normalize_week_keys(by_project) when is_map(by_project),
    do: Map.new(by_project, fn {project_id, weeks} -> {project_id, normalize_weeks(weeks)} end)

  defp normalize_week_keys(_), do: %{}

  defp normalize_weeks(weeks) when is_map(weeks),
    do: Map.new(weeks, fn {week, count} -> {to_date(week), count} end)

  defp normalize_weeks(_), do: %{}

  defp to_date(%Date{} = date), do: date
  defp to_date(%NaiveDateTime{} = dt), do: NaiveDateTime.to_date(dt)
  defp to_date(%DateTime{} = dt), do: DateTime.to_date(dt)
  defp to_date(_), do: nil

  defp sum(rows, key), do: Enum.reduce(rows, 0, &((&1[key] || 0) + &2))

  defp iso(nil), do: nil
  defp iso(%NaiveDateTime{} = dt), do: dt |> NaiveDateTime.to_date() |> Date.to_iso8601()
  defp iso(%DateTime{} = dt), do: dt |> DateTime.to_date() |> Date.to_iso8601()
  defp iso(%Date{} = d), do: Date.to_iso8601(d)

  defp age_days(nil, _today), do: nil

  defp age_days(dt, today) do
    case Date.from_iso8601(iso(dt)) do
      {:ok, date} -> Date.diff(today, date)
      _ -> nil
    end
  end

  defp note(weeks) do
    "Arrivals come from inserted_at and completions from completed_at, so both are history. " <>
      "A project's last touch is a single date, not a series: updated_at keeps only the latest " <>
      "write and there is no per-task event log (#{weeks} weeks are shown; checkouts and notes " <>
      "are too sparse to date a touch)."
  end

  defp to_int(value, _default) when is_integer(value), do: value

  defp to_int(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {n, _} -> n
      :error -> default
    end
  end

  defp to_int(_, default), do: default
end
