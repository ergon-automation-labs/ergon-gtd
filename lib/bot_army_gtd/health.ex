defmodule BotArmyGtd.Health do
  @moduledoc """
  `bot.gtd.health` is answered by the node that serves.

  GTD runs on two nodes — one leader, one standby. The consumer already knows a standby
  must subscribe to nothing (`served_subjects/1`, the 0.7.236 fix), but the health responder
  is a separate child that subscribes to `bot.gtd.health` regardless, so every probe got
  **two replies**: the leader's, and a standby's `"status":"healthy"` from a database it
  never reads. Request/reply callers keep whichever arrives first, and Gnat logs
  `got a response for a request, but that is no longer registered` for the loser. A deploy
  gate or monitor reading the standby's answer believes a 5-releases-stale binary is the
  fleet's GTD (2026-12-08: mini on 0.9.1, air on 0.9.6).

  So this process owns the door. The responder starts shut (`enabled: false`) and this
  process opens it only while the node holds the lease, reopening/closing on every
  transition that `BotArmyGtd.LeaderMonitor.role_changed/1` reports.

  The reconcile at boot is not belt-and-braces: `LeaderElection` announces its startup role
  from `init/1`, before this process exists, so that first callback lands on nothing. The
  door is opened from the applied role, then kept truthful by callbacks.
  """

  use GenServer

  require Logger

  alias BotArmyGtd.LeaderMonitor
  alias BotArmyLibraryRuntime.Health.Responder

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Called by `LeaderMonitor.role_changed/1` on every role transition.

  Safe to call before this process exists: `LeaderElection` fires the startup role from its
  own `init/1`, which can precede this child.
  """
  def role_changed(role) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> send(pid, {:role_changed, role})
    end

    :ok
  end

  @doc "Whether this node is answering `bot.gtd.health`. `nil` when the responder is absent."
  def serving? do
    case Process.whereis(Responder) do
      nil -> nil
      _ -> Responder.serving?()
    end
  end

  @impl true
  def init(:ok), do: {:ok, nil, {:continue, :reconcile}}

  @impl true
  def handle_continue(:reconcile, state) do
    set_door(LeaderMonitor.leader?())
    {:noreply, state}
  end

  @impl true
  def handle_info({:role_changed, role}, state) do
    set_door(role == :primary)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # No responder in this environment (tests, pack mode): nothing to open, and saying so
  # once is better than a caller that waits for a door nobody installed.
  defp set_door(serving?) do
    case Process.whereis(Responder) do
      nil ->
        Logger.info("[Health] no responder running; door left alone (leader?: #{serving?})")

      _ ->
        if serving?, do: Responder.open(), else: Responder.close()
        Logger.warning("[Health] bot.gtd.health is #{if serving?, do: "open", else: "shut"}")
    end
  end
end
