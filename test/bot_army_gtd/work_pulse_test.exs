defmodule BotArmyGtd.WorkPulseTest do
  use ExUnit.Case, async: true

  alias BotArmyGtd.WorkPulse

  # Monday 2026-12-07 is the week under the reader's feet; the window is that Monday back.
  @now ~N[2026-12-07 15:00:00]
  @weeks 4

  defp week(n), do: "2026-W#{String.pad_leading(to_string(n), 2, "0")}"

  defp monday(offset) do
    Date.add(~D[2026-12-07], -7 * offset)
  end

  # What `date_trunc('week', ...)` answers: midnight on the Monday, as a timestamp.
  defp stamps(weeks) do
    Map.new(weeks, fn {%Date{} = monday, count} ->
      {NaiveDateTime.new!(monday, ~T[00:00:00]), count}
    end)
  end

  defp data do
    %{
      aggregates: %{
        "p-circling" => %{
          open: 6,
          created: 9,
          completed: 1,
          oldest_open: ~N[2026-05-01 10:00:00],
          last_touch: ~N[2026-12-06 09:00:00]
        },
        "p-moving" => %{
          open: 2,
          created: 6,
          completed: 5,
          oldest_open: ~N[2026-11-20 10:00:00],
          last_touch: ~N[2026-12-07 08:00:00]
        },
        "" => %{open: 3, created: 4, completed: 1, oldest_open: nil, last_touch: nil}
      },
      created: %{
        "p-circling" => %{monday(0) => 2, monday(1) => 3, monday(2) => 1, monday(3) => 1},
        "p-moving" => %{monday(0) => 1, monday(3) => 2},
        "" => %{monday(0) => 1}
      },
      completed: %{
        "p-circling" => %{monday(2) => 1},
        "p-moving" => %{monday(0) => 1, monday(1) => 2, monday(2) => 1},
        "" => %{monday(1) => 1}
      },
      projects: [
        %{id: "p-circling", name: "Refurbish the workshop", status: "active"},
        %{id: "p-moving", name: "Tax paperwork", status: "active"}
      ]
    }
  end

  test "the window is whole ISO weeks ending in the week of now" do
    pulse = WorkPulse.build(data(), @weeks, @now)

    assert pulse["window"]["from"] == Date.to_iso8601(monday(@weeks - 1))
    assert pulse["window"]["to"] == Date.to_iso8601(monday(0))
    assert pulse["window"]["weeks"] == @weeks
  end

  test "each project carries one row per week, oldest first, including empty weeks" do
    [row | _] = WorkPulse.build(data(), @weeks, @now)["projects"]

    assert length(row["weeks"]) == @weeks
    # Oldest first, and the last bucket is the week the reader is standing in.
    assert Enum.map(row["weeks"], & &1["week"]) == [week(47), week(48), week(49), week(50)]
    assert List.last(row["weeks"])["week"] == week(50)
  end

  test "created and completed are counted inside the window only" do
    rows = Map.new(WorkPulse.build(data(), @weeks, @now)["projects"], &{&1["name"], &1})

    assert rows["Refurbish the workshop"]["created"] == 7
    assert rows["Refurbish the workshop"]["completed"] == 1
    assert rows["Tax paperwork"]["created"] == 3
    assert rows["Tax paperwork"]["completed"] == 4
  end

  test "a project with no rows in the window is not invented" do
    rows = WorkPulse.build(data(), @weeks, @now)["projects"]

    assert Enum.map(rows, & &1["name"]) == ["Refurbish the workshop", "Tax paperwork"]
  end

  test "the last touch is a single date and the oldest open task is aged in days" do
    [row | _] = WorkPulse.build(data(), @weeks, @now)["projects"]

    assert row["last_touch"] == "2026-12-06"
    assert row["oldest_open"] == "2026-05-01"
    assert row["oldest_open_days"] == Date.diff(~D[2026-12-07], ~D[2026-05-01])
  end

  test "tasks with no project are counted, not dropped" do
    pulse = WorkPulse.build(data(), @weeks, @now)

    assert pulse["unassigned"]["open"] == 3
    # Arrivals inside the window, not lifetime arrivals: 1 in the newest week, the other 3 older.
    assert pulse["unassigned"]["created"] == 1
    assert pulse["unassigned"]["created_total"] == 4
    # One completion inside the window; the aggregate's lifetime total is 1 as well.
    assert pulse["unassigned"]["completed"] == 1
    refute Enum.any?(pulse["projects"], &(&1["name"] == "(unnamed project)"))
  end

  test "the totals agree with the parts" do
    pulse = WorkPulse.build(data(), @weeks, @now)

    assert pulse["totals"]["open"] == 11
    assert pulse["totals"]["completed_in_window"] == 6
    assert pulse["totals"]["projects"] == 2
  end

  test "the timestamps Postgres sends count the same as dates" do
    # `date_trunc('week', ...)` answers a timestamp, and the buckets are %Date{}s. The first live
    # answer counted nothing in any window because of that: every project showed 0 arrivals while
    # the total said 41 completions. Comparing the two payloads is the invariant that matters —
    # the number does not depend on which of the two the database happens to hand over.
    with_timestamps = %{
      created: Map.new(data().created, fn {id, weeks} -> {id, stamps(weeks)} end),
      completed: Map.new(data().completed, fn {id, weeks} -> {id, stamps(weeks)} end)
    }

    from_dates = WorkPulse.build(data(), @weeks, @now)
    from_timestamps = WorkPulse.build(Map.merge(data(), with_timestamps), @weeks, @now)

    assert from_timestamps == from_dates
    assert Enum.sum(Enum.map(from_timestamps["projects"], & &1["created"])) > 0
  end

  test "the totals are the rows and the unassigned block, counted once" do
    pulse = WorkPulse.build(data(), @weeks, @now)

    assert pulse["totals"]["open"] ==
             Enum.sum(Enum.map(pulse["projects"], & &1["open"])) + pulse["unassigned"]["open"]

    assert pulse["totals"]["completed_in_window"] ==
             Enum.sum(Enum.map(pulse["projects"], & &1["completed"])) +
               pulse["unassigned"]["completed"]
  end

  test "the totals count the arrivals in the window, unassigned included" do
    pulse = WorkPulse.build(data(), @weeks, @now)

    # The page prints this as one line above the table, so it has to be the fleet's number and
    # not the sum of the rows it happens to draw.
    assert pulse["totals"]["created_in_window"] ==
             Enum.sum(Enum.map(pulse["projects"], & &1["created"])) +
               pulse["unassigned"]["created"]

    # 10 in the project rows, 1 unassigned: a number above zero, so the sum above is not two
    # zeroes agreeing with each other.
    assert pulse["totals"]["created_in_window"] == 11
  end

  test "the note says what the door cannot see" do
    note = WorkPulse.build(data(), @weeks, @now)["note"]

    assert note =~ "inserted_at"
    assert note =~ "single date, not a series"
    assert note =~ "no per-task event log"
  end

  test "a tenant id that is not a uuid is refused rather than read" do
    assert {:error, :bad_tenant_id} = WorkPulse.weekly("not-a-uuid")
    assert {:error, :bad_tenant_id} = WorkPulse.weekly(nil)
  end
end
