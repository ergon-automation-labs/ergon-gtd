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

  describe "the subjects door" do
    # `bot.gtd.subjects` answered `{"data":[],"ok":true}` on 2026-12-08: the responder holds
    # a list only if somebody hands it one, and nobody did on any bot that had a health door.

    test "a leader advertises what it serves, and a standby advertises nothing" do
      served = Health.advertised_subjects(true)
      standby = Health.advertised_subjects(false)

      # Vacuity guard: an empty leader list would make every assertion below pass.
      assert length(served) > 20
      assert standby == []
      assert Enum.all?(served, &match?(%{subject: s, type: :request_reply} when is_binary(s), &1))
      assert Enum.any?(served, &(&1.subject == "gtd.task.list"))
    end

    test "the door registers that list whenever it follows the role" do
      start_responder()
      start_supervised!({Health, []})

      assert Health.role_changed(:primary) == :ok
      Process.sleep(50)

      # `:sys.get_state` rather than a public getter: the list is the responder's own
      # bookkeeping, and a getter added to the runtime for one assertion is API nobody
      # else needs.
      assert :sys.get_state(Responder).subjects == Health.advertised_subjects(true)

      assert Health.role_changed(:standby) == :ok
      Process.sleep(50)
      assert :sys.get_state(Responder).subjects == []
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
