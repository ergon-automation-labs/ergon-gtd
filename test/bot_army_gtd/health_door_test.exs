defmodule BotArmyGtd.HealthDoorTest do
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyGtd.Health
  alias BotArmyLibraryRuntime.Health.Responder

  # On 2026-12-08 `bot.gtd.health` answered twice: air's leader (0.9.6, the real database)
  # and mini's standby (0.9.1, an empty one), both claiming "healthy". Only one node holds
  # the GTD lease, so only one node may answer. These tests pin the door to the role, and
  # pin that the startup wiring keeps the door shut rather than open-then-close.

  defp start_responder do
    start_supervised!(
      {Responder, bot_name: :gtd, version: "0.0.0-test", enabled: false},
      id: Responder
    )
  end

  describe "the door follows the role" do
    test "a promotion opens it and a demotion shuts it" do
      start_responder()
      start_supervised!({Health, []})

      assert Health.role_changed(:primary) == :ok
      Process.sleep(50)
      assert Health.serving?() == true

      assert Health.role_changed(:standby) == :ok
      Process.sleep(50)
      assert Health.serving?() == false
    end

    test "role_changed/1 is safe before this process exists" do
      # LeaderElection announces its startup role from its own init/1, which runs before
      # this child: the call has to be a no-op, not an exit.
      assert Health.role_changed(:standby) == :ok
      assert Health.role_changed(:primary) == :ok
    end

    test "serving?/0 is nil when no responder is installed" do
      assert Health.serving?() == nil
    end
  end

  describe "the startup wiring" do
    # Source guard: the two facts that keep a standby from answering are in files this
    # module does not execute in tests (the prod supervision tree is off under :test).
    setup do
      root = Path.expand("../../", __DIR__)

      %{
        app: File.read!(Path.join(root, "lib/bot_army_gtd/application.ex")),
        monitor: File.read!(Path.join(root, "lib/bot_army_gtd/leader_monitor.ex"))
      }
    end

    test "the responder starts shut and the door is a supervised child", %{app: app} do
      assert app =~ "enabled: false"
      assert app =~ "maybe_add_health_door"
      assert app =~ "{BotArmyGtd.Health, []}"
    end

    test "a role change reaches the door as well as the consumer", %{monitor: monitor} do
      assert monitor =~ "BotArmyGtd.Health.role_changed(role)"
      # The consumer gate on its own is what shipped in 0.7.236 and left this hole.
      assert monitor =~ "BotArmyGtd.NATS.Consumer.role_changed(role)"
    end
  end
end
