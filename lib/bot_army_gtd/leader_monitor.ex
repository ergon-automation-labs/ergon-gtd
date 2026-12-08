defmodule BotArmyGtd.LeaderMonitor do
  @moduledoc """
  Thin wrapper around `BotArmyLibraryRuntime.LeaderElection` for GTD's
  air/mini leader-standby designation.

  Previously ran its own heartbeat listener, which never actually worked:
  it subscribed to `system.health.gtd` (nothing publishes there — the real
  fleet heartbeat is the generic `system.health`) and had no `handle_info`
  clause to convert a received NATS message into its own `:heartbeat_received`
  event. See `BotArmyLibraryRuntime.LeaderElection`'s moduledoc for the fix
  and the manual force-leader/force-standby override this brings.

  `task_store.ex` / `project_store.ex` write-gating is unaffected — same
  `leader?/0` public API as before.
  """

  require Logger

  @service "gtd"

  def leader?, do: BotArmyLibraryRuntime.LeaderElection.leader?(@service)

  def get_status, do: BotArmyLibraryRuntime.LeaderElection.get_status(@service)

  @doc """
  Called by LeaderElection's on_role_change callback.

  Tells the NATS consumer, which subscribes only while this node holds the
  leader lease — a standby must not answer GTD requests it cannot serve (its
  database is not the leader's). See `docs/LEADER_ELECTION.md`.

  Tells the health door the same thing. The consumer's subject list and
  `bot.gtd.health` are two separate subscriptions, so gating only the first left a standby
  answering `healthy` from the database it never reads and every probe collecting two
  replies (2026-12-08).
  """
  def role_changed(role) do
    Logger.warning("[LeaderMonitor] GTD role changed to #{role}")
    BotArmyGtd.NATS.Consumer.role_changed(role)
    BotArmyGtd.Health.role_changed(role)
  end
end
