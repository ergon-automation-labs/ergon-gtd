import Config

# Runtime configuration — evaluated when the app starts, not at compile time
# This allows environment variables set by launchd/Salt to be read properly

# Auto-start bot_army_library_runtime services (Registry, NATS connection, etc.)
# This is needed when starting the application manually (not via supervisor)
config :bot_army_library_runtime, :auto_start_services, true

# Enable debug-level logging for Ecto SQL queries when DEBUG_SQL=true
if System.get_env("DEBUG_SQL") == "true" do
  config :logger, :console,
    format: "[$level] $message\n",
    level: :debug
end

# Default tenant ID for GTD (must match database tenant IDs)
config :bot_army_gtd, :default_tenant_id, "00000000-0000-0000-0000-000000000001"

# NATS configuration for runtime transport.
# Guarded so an inherited NATS_PORT (e.g. 4222 production) cannot leak into tests.
if config_env() != :test do
  nats_host = System.get_env("NATS_HOST", "localhost")
  nats_port = String.to_integer(System.get_env("NATS_PORT", "4223"))

  # The ping interval is a death window, not a heartbeat nicety: gnat sends a
  # PING and stops the whole connection if the next check one interval later
  # still has no PONG. At 5000ms any five-second stall in the socket process
  # tears down the link and every in-flight request with it. Measured
  # 2026-12-17 in /var/log/bot_army/gtd_bot.log: 94 "no PONG back within
  # 5000ms" lines (31 distinct events) against 99 payload violations, the two
  # classes never within 60s of each other. These are the library defaults; the
  # 5s/3/100 values were a local override with no rationale behind it.
  config :bot_army_library_runtime, :nats,
    servers: [{nats_host, nats_port}],
    ping_interval: 30_000,
    max_reconnect_attempts: 10,
    reconnect_delay_ms: 1000
end

# Guard against accidental test fixture/event pollution by default.
# Set GTD_REJECT_TEST_DATA=false to disable if needed.
reject_test_data =
  System.get_env("GTD_REJECT_TEST_DATA", "true")
  |> String.downcase()
  |> then(&(&1 in ["1", "true", "yes", "on"]))

config :bot_army_gtd, :reject_test_data, reject_test_data

# Database configuration at runtime
# Priority: BOT_ARMY_GTD_DB_* (set by Salt/Jenkins) > DATABASE_* (from .env for local dev) > defaults
config :bot_army_gtd, BotArmyGtd.Repo,
  database:
    System.get_env("BOT_ARMY_GTD_DB_NAME") || System.get_env("DATABASE_NAME") || "ergon_gtd",
  hostname:
    System.get_env("BOT_ARMY_GTD_DB_HOST") || System.get_env("DATABASE_HOST") || "localhost",
  port:
    String.to_integer(
      System.get_env("BOT_ARMY_GTD_DB_PORT") || System.get_env("DATABASE_PORT") || "30006"
    ),
  username:
    System.get_env("BOT_ARMY_GTD_DB_USER") || System.get_env("DATABASE_USER") || "postgres",
  password:
    System.get_env("BOT_ARMY_GTD_DB_PASSWORD") || System.get_env("DATABASE_PASSWORD") ||
      "postgres",
  # Enable SQL query logging for debugging (set DEBUG_SQL=true in environment)
  log: if(System.get_env("DEBUG_SQL") == "true", do: :debug, else: false),
  pool_size: System.get_env("BOT_POOL_SIZE", "20") |> String.to_integer(),
  ssl: false

# Learning library configuration (uses same database as this bot)
config :bot_army_library_learning, ecto_repos: [BotArmyLearning.Repo]

config :bot_army_library_learning, BotArmyLearning.Repo,
  database:
    System.get_env("BOT_ARMY_GTD_DB_NAME") || System.get_env("DATABASE_NAME") || "ergon_gtd",
  hostname:
    System.get_env("BOT_ARMY_GTD_DB_HOST") || System.get_env("DATABASE_HOST") || "localhost",
  port:
    String.to_integer(
      System.get_env("BOT_ARMY_GTD_DB_PORT") || System.get_env("DATABASE_PORT") || "30006"
    ),
  username:
    System.get_env("BOT_ARMY_GTD_DB_USER") || System.get_env("DATABASE_USER") || "postgres",
  password:
    System.get_env("BOT_ARMY_GTD_DB_PASSWORD") || System.get_env("DATABASE_PASSWORD") ||
      "postgres",
  pool_size: System.get_env("BOT_POOL_SIZE", "5") |> String.to_integer(),
  ssl: false
