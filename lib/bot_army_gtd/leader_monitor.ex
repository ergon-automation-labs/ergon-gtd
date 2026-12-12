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

  @doc """
  Whether this node may write.

  Explicit about the third answer: `LeaderElection.leader?/1` now returns
  `:unknown` when no election is registered, and `if leader?()` would make that
  truthy. `role/0` decides; writes follow `:primary` only.
  """
  def leader?, do: role() == :primary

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
    case BotArmyLibraryRuntime.LeaderElection.role(@service) do
      # `:unknown` means "nothing to ask" (the election is not registered right now),
      # not "standby". Keep the role this node was last told it had, so a restarting
      # election cannot silently turn a serving primary into a silent one — the
      # 2026-12-10 fourteen-minute outage in miniature.
      :unknown -> last_announced_role()
      role -> role
    end
  end

  defp last_announced_role do
    :persistent_term.get({__MODULE__, :last_role}, :unknown)
  end

  @doc """
  Fix this node's role for the rest of the boot, with no election behind it.

  A `GTD_NODE_ROLE=standby` node is a replica, not a failover candidate: its JetStream
  holds its **own** `KV_LEADER_ELECTION` stream, so it can only ever read a lease it
  wrote itself. Measured 2026-12-12: air's stream was at sequence 2,473,385 while mini's
  was at 2,462,2xx for the same key — two leases, two primaries. mini's standby role made
  its acquisition attempt *jittered*, not withheld, so it acquired within milliseconds
  and served `gtd.*` from a second database (2,185 tasks / 69 projects) while air served
  from this one (2,201 / 74). `bridge.task.create` landed on mini and four follow-up
  `bridge.task.update` calls were answered `:not_found` by air.

  A node that must never answer GTD reads is a node that must never run the election:
  the lease can tell it only what it wrote.
  """
  def serve_as(role) when role in [:primary, :standby] do
    :persistent_term.put({__MODULE__, :last_role}, role)

    require Logger

    Logger.warning(
      "[LeaderMonitor] GTD role fixed to #{role} for this boot (no election: this node's " <>
        "lease store is its own)"
    )

    role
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
    :persistent_term.put({__MODULE__, :last_role}, role)
    Logger.warning("[LeaderMonitor] GTD role changed to #{role}")
    BotArmyGtd.NATS.Consumer.role_changed(role)
    BotArmyGtd.Health.role_changed(role)
  end
end
