defmodule BotArmyGtd.Health do
  @moduledoc """
  The Health Door for the GTD bot.

  Manages the enabling/disabling of the `BotArmyLibraryRuntime.Health.Responder`
  based on the leader election role. When the bot is primary, it opens the door
  and registers its subjects. When standby, it closes the door to avoid duplicate
  answers to health probes.

  Also provides deep health checks for the responder.
  """
  use GenServer
  require Logger

  # ── Deep Health Check ──────────────────────────────────────────────────────

  @doc """
  Performs deep health checks.
  Returns :ok, {:degraded, reason}, or :unhealthy.
  """
  def check do
    with :ok <- check_migrations(),
         :ok <- check_essential_stores() do
      :ok
    else
      {:degraded, reason} -> {:degraded, reason}
      :unhealthy -> :unhealthy
      error -> error
    end
  end

  defp check_migrations do
    try do
      all_migrations = Ecto.Migrator.migrations(BotArmyGtd.Repo)
      applied_migrations =
        Ecto.Adapters.SQL.query!(BotArmyGtd.Repo, "SELECT version FROM schema_migrations", [])
        |> case do
          %{rows: rows} -> Enum.map(rows, fn {v, _} -> v end)
          _ -> []
        end

      pending = all_migrations -- applied_migrations

      case pending do
        [] -> :ok
        _ ->
          Logger.warning("[Health] GTD has pending migrations: #{length(pending)}")
          {:degraded, "pending migrations: #{length(pending)}"}
      end
    rescue
      e ->
        Logger.error("[Health] Migration check raised: #{inspect(e)}")
        :unhealthy
    end
  end

  defp check_essential_stores do
    # Placeholder for other deep checks
    :ok
  end

  # ── Health Door Logic ──────────────────────────────────────────────────────

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Notify the health door of a role change.
  Triggers opening/closing of the responder and subject registration.
  """
  def role_changed(role) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      _pid -> GenServer.cast(__MODULE__, {:role_changed, role})
    end

    :ok
  end

  @doc "The list of subjects this bot serves, given its role."
  def advertised_subjects(is_leader) do
    BotArmyGtd.NATS.Consumer.served_subjects(is_leader)
    |> Enum.filter(&(&1.type == :request_reply))
  end

  @doc "Whether the health responder is currently open and serving."
  def serving? do
    try do
      BotArmyLibraryRuntime.Health.Responder.serving?()
    rescue
      _ -> nil
    catch
      :exit, _ -> nil
    end
  end

  @impl true
  def init(_opts) do
    {:ok, %{}}
  end

  @impl true
  def handle_cast({:role_changed, role}, state) do
    case role do
      :primary ->
        # Register subjects before opening the door to ensure the registry is populated
        BotArmyLibraryRuntime.Health.Responder.register_subjects(advertised_subjects(true))
        BotArmyLibraryRuntime.Health.Responder.open()
        Logger.info("[Health] Role changed to primary: health door opened")

      :standby ->
        # When closing the door, we also clear the registered subjects
        BotArmyLibraryRuntime.Health.Responder.register_subjects([])
        BotArmyLibraryRuntime.Health.Responder.close()
        Logger.info("[Health] Role changed to standby: health door closed")

      _ ->
        :ok
    end

    {:noreply, state}
  end
end
