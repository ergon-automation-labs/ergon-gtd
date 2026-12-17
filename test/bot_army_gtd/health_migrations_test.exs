defmodule BotArmyGtd.HealthMigrationsTest do
  @moduledoc """
  The migration half of the deep health check, without a database.

  `Ecto.Migrator.migrations/1` answers `[{:up | :down, version, name}]`. Until 2026-12-17 the
  check also ran `SELECT version FROM schema_migrations` and mapped `fn {v, _} -> v end` over
  its one-column rows, so it raised `%FunctionClauseError{}` on every probe and `Health.check/0`
  answered `:unhealthy`: the GTD health door called a healthy bot sick for a whole day, and the
  error line repeated every few seconds until the real crash loop behind it was hard to find.
  """
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyGtd.Health

  describe "pending_migrations/1" do
    test "counts the migrations that have not run" do
      statuses = [
        {:up, 20_260_101_000_000, "create tasks"},
        {:up, 20_260_102_000_000, "add status"},
        {:down, 20_260_103_000_000, "add project id"}
      ]

      assert Health.pending_migrations(statuses) == 1
    end

    test "is zero when everything on disk has run" do
      assert Health.pending_migrations([{:up, 1, "one"}, {:up, 2, "two"}]) == 0
    end

    test "is zero for an empty migration set" do
      # A release that ships no `priv/repo/migrations` must not look degraded.
      assert Health.pending_migrations([]) == 0
    end

    test "ignores whatever is not a migration 3-tuple" do
      # `[[1], [2]]` — one-element rows, the shape `SELECT version FROM schema_migrations`
      # returns. Nothing that is not `{:up | :down, version, name}` is counted.
      assert Health.pending_migrations([[1], [2]]) == 0
    end
  end
end
