defmodule BotArmyGtd.PulsePublisherTest do
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyGtd.PulsePublisher

  test "build_hydration_events returns synapse contract events" do
    pulse = %{
      "tenant_id" => "00000000-0000-0000-0000-000000000001",
      "project_count" => 1,
      "task_count" => 12,
      "projects" => [%{"id" => "p1", "name" => "one"}],
      "observations" => %{"total_active_tasks" => 12}
    }

    events = PulsePublisher.build_hydration_events(pulse, 7)

    assert length(events) == 4

    assert Enum.map(events, & &1["event"]) == [
             "system.health",
             "system.capability.snapshot",
             "system.risk.signal",
             "task.signal.verification"
           ]

    health = Enum.at(events, 0)
    assert health["tenant_id"] == "00000000-0000-0000-0000-000000000001"
    assert get_in(health, ["payload", "status"]) == "healthy"
    assert get_in(health, ["payload", "sequence"]) == 7

    risk = Enum.at(events, 2)
    assert get_in(risk, ["payload", "risk_type"]) == "risk.backlog_pressure"
    assert get_in(risk, ["payload", "status"]) == "resolved"

    verification = Enum.at(events, 3)
    assert get_in(verification, ["payload", "status"]) == "pass"
    assert get_in(verification, ["payload", "sequence"]) == 10
  end

  test "the pulse is a summary, not the task corpus" do
    # 2026-12-17: this payload carried every task and project record. At ~1,400
    # tasks the frame was ~2 MB against the broker's 1 MiB max_payload, so the
    # 30-minute publish had the broker close the connection and the link died
    # every half hour. Consumers that need records ask gtd.task.list.
    tasks =
      for i <- 1..500 do
        %{
          "id" => "t#{i}",
          "project_id" => "p#{rem(i, 20)}",
          "description" => String.duplicate("task-body", 60)
        }
      end

    projects =
      for i <- 1..20 do
        %{"id" => "p#{i}", "name" => "project #{i}", "description" => String.duplicate("d", 2000)}
      end

    pulse = PulsePublisher.build_pulse(tasks, projects, "default")
    json = Jason.encode!(pulse)

    assert byte_size(json) < 50_000
    refute json =~ "task-body"
    refute json =~ String.duplicate("d", 100)

    assert pulse["task_count"] == 500
    assert pulse["project_count"] == 20
    assert get_in(pulse, ["observations", "total_active_tasks"]) == 500
    assert length(pulse["projects"]) == 20
  end

  test "a publish that raises comes back as an error value, not a crash" do
    # 2026-12-15: `Gnat.pub/3` on a closed connection raises MatchError inside
    # Gnat 1.16 (lib/gnat.ex:494 — it matches `{:ok, ref}`), which killed the
    # publishing task and dropped the event silently, every 30 minutes, on
    # `system.risk.signal` and `bot.gtd.pulse`.
    assert {:error, {:publish_raised, message}} =
             PulsePublisher.run_publish("bot.gtd.pulse", fn ->
               {:ok, _ref} = {:error, :closed}
             end)

    assert message =~ "no match"
  end

  test "a publish that exits comes back as an error value, not a crash" do
    assert {:error, {:publish_exited, "bot.gtd.pulse", :closed}} =
             PulsePublisher.run_publish("bot.gtd.pulse", fn -> exit(:closed) end)
  end

  test "a publish that works passes its result through" do
    assert {:ok, "bot.gtd.pulse"} =
             PulsePublisher.run_publish("bot.gtd.pulse", fn -> {:ok, "bot.gtd.pulse"} end)
  end
end
