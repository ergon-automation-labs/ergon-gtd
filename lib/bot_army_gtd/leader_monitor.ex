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

  @doc """
  The role, with `:unknown` kept apart from `:standby`.

  `LeaderElection.leader?/1` folds a timeout into `false`, so a caller cannot tell
  "the election says this node is a standby" from "the election did not answer in
  time". Live 2026-12-10T22:41-22:56Z: gtd held the lease and served none of its 54
  subjects for fourteen minutes because every `leader?/1` call queued behind a 5s
  lease request and came back `false` on timeout. A node that cannot be told its
  role must keep answering with the role it last had, not demote itself.
  """
  def role do
    case get_status() do
      %{role: :unknown} -> :unknown
      %{role: role} -> role
      _ -> :unknown
    end
  end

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
