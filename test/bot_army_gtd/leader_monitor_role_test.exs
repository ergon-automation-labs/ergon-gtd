defmodule BotArmyGtd.LeaderMonitorRoleTest do
  @moduledoc """
  `:unknown` must not become `:primary` by way of truthiness.

  `LeaderElection.leader?/1` answers `:unknown` when no election is registered
  (2026-12-11). Every GTD write gate reads `LeaderMonitor.leader?()` inside an `if`,
  where `:unknown` is truthy — so the gate would have started admitting writes on a
  node that had just lost its election. `leader?/0` therefore goes through `role/0`,
  and `:unknown` falls back to the role this node was last told it had.
  """
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyGtd.LeaderMonitor

  setup do
    :persistent_term.erase({LeaderMonitor, :last_role})
    on_exit(fn -> :persistent_term.erase({LeaderMonitor, :last_role}) end)
    :ok
  end

  test "no role known yet is :unknown, and the write gate is closed" do
    # Not `:standby` — nothing has said so — but writes still require :primary.
    assert LeaderMonitor.role() == :unknown
    assert LeaderMonitor.leader?() == false
  end

  test "a primary that loses its election keeps writing as the role it was told" do
    LeaderMonitor.role_changed(:primary)

    assert LeaderMonitor.role() == :primary
    assert LeaderMonitor.leader?() == true
  end

  test "a standby stays closed" do
    LeaderMonitor.role_changed(:standby)

    assert LeaderMonitor.role() == :standby
    assert LeaderMonitor.leader?() == false
  end

  test "the last announced role is what survives an unanswered lookup" do
    LeaderMonitor.role_changed(:primary)

    # Whatever the library may answer (:unknown when no election is registered in this
    # test VM), the announced role is what a write gate must consult.
    assert LeaderMonitor.role() in [:primary, :unknown]
    assert LeaderMonitor.leader?() == true
  end

  test "a replica is told its role once and keeps it with no election to ask" do
    # GTD_NODE_ROLE=standby nodes do not run LeaderElection (Application.elects?/1).
    # `serve_as/1` is what replaces the election's startup announcement, so the consumer
    # stays silent and the health door stays shut from the first tick.
    assert LeaderMonitor.serve_as(:standby) == :standby
    assert LeaderMonitor.role() == :standby
    assert LeaderMonitor.leader?() == false
  end
end
