defmodule BotArmyGtd.Handlers.ClaudeHandlerTest do
  use ExUnit.Case
  @moduletag :handlers
  import Mox

  setup :verify_on_exit!

  describe "handle_task_create/1" do
    test "creates a new Claude task when no matching auto task exists" do
      tenant_id = BotArmyLibraryCore.Tenant.default_tenant_id()
      event_id = UUID.uuid4()

      expect(BotArmyGtd.TaskStoreMock, :list, fn ^tenant_id, _filters ->
        {:ok, []}
      end)

      expect(BotArmyGtd.TaskStoreMock, :create, fn payload ->
        assert payload["source"] == "claude"
        assert payload["title"] == "brain"
        assert payload["source_metadata"]["auto_generated"] == true
        {:ok, Map.put(payload, "id", UUID.uuid4())}
      end)

      message = %{
        "event" => "claude.task.create",
        "event_id" => event_id,
        "tenant_id" => tenant_id,
        "user_id" => "00000000-0000-0000-0000-000000000002",
        "payload" => %{
          "title" => "brain",
          "description" => "The following goals are at risk..."
        }
      }

      assert :ok = BotArmyGtd.Handlers.ClaudeHandler.handle_task_create(message)
    end

    test "reuses existing auto-generated Claude task instead of creating duplicate" do
      tenant_id = BotArmyLibraryCore.Tenant.default_tenant_id()
      event_id = UUID.uuid4()
      existing_id = UUID.uuid4()

      existing_task = %{
        "id" => existing_id,
        "source" => "claude",
        "title" => "brain",
        "description" => "The following goals are at risk...",
        "source_metadata" => %{
          "triggered_by_event_id" => UUID.uuid4(),
          "auto_generated" => true
        }
      }

      expect(BotArmyGtd.TaskStoreMock, :list, fn ^tenant_id, _filters ->
        {:ok, [existing_task]}
      end)

      expect(BotArmyGtd.TaskStoreMock, :update, fn ^existing_id, update_payload ->
        assert update_payload["source_metadata"]["auto_generated"] == true
        assert update_payload["source_metadata"]["triggered_by_event_id"] == event_id
        {:ok, Map.merge(existing_task, update_payload)}
      end)

      message = %{
        "event" => "claude.task.create",
        "event_id" => event_id,
        "tenant_id" => tenant_id,
        "user_id" => "00000000-0000-0000-0000-000000000002",
        "payload" => %{
          "title" => "brain",
          "description" => "The following goals are at risk..."
        }
      }

      assert :ok = BotArmyGtd.Handlers.ClaudeHandler.handle_task_create(message)
    end

    test "reuses when only the description changed, and refreshes it with a repeat count" do
      tenant_id = BotArmyLibraryCore.Tenant.default_tenant_id()
      event_id = UUID.uuid4()
      existing_id = UUID.uuid4()

      existing_task = %{
        "id" => existing_id,
        "source" => "claude",
        "title" => "There are 3 GTD inbox items older than 24 hours that need processing",
        "description" =>
          "There are 3 GTD inbox items older than 24 hours that need processing:\n\n  - Old 1 (in inbox since 2026-11-16T19:51:11Z)",
        "source_metadata" => %{"auto_generated" => true, "triggered_by_event_id" => UUID.uuid4()}
      }

      expect(BotArmyGtd.TaskStoreMock, :list, fn ^tenant_id, _filters ->
        {:ok, [existing_task]}
      end)

      expect(BotArmyGtd.TaskStoreMock, :update, fn ^existing_id, update_payload ->
        assert update_payload["description"] =~ ~r/^<!-- gtd:recurrence n=2 last=\d{4}-/
        assert update_payload["description"] =~ "Old 1 (in inbox since 2026-12-27"
        refute update_payload["description"] =~ "2026-11-16"
        {:ok, Map.merge(existing_task, update_payload)}
      end)

      message = %{
        "event" => "claude.task.create",
        "event_id" => event_id,
        "tenant_id" => tenant_id,
        "user_id" => "00000000-0000-0000-0000-000000000002",
        "payload" => %{
          "title" => "There are 3 GTD inbox items older than 24 hours that need processing",
          "description" =>
            "There are 3 GTD inbox items older than 24 hours that need processing:\n\n  - Old 1 (in inbox since 2026-12-27T00:00:00Z)"
        }
      }

      assert :ok = BotArmyGtd.Handlers.ClaudeHandler.handle_task_create(message)
    end

    test "counts a further sighting on the same row" do
      tenant_id = BotArmyLibraryCore.Tenant.default_tenant_id()
      event_id = UUID.uuid4()
      existing_id = UUID.uuid4()

      existing_task = %{
        "id" => existing_id,
        "source" => "claude",
        "title" => "brain",
        "description" =>
          "<!-- gtd:recurrence n=2 last=2026-12-20T00:00:00Z -->\n\nThe following goals are at risk...",
        "source_metadata" => %{"auto_generated" => true}
      }

      expect(BotArmyGtd.TaskStoreMock, :list, fn ^tenant_id, _filters ->
        {:ok, [existing_task]}
      end)

      expect(BotArmyGtd.TaskStoreMock, :update, fn ^existing_id, update_payload ->
        assert update_payload["description"] =~ ~r/^<!-- gtd:recurrence n=3 /
        assert update_payload["description"] =~ "The following goals are at risk..."
        {:ok, Map.merge(existing_task, update_payload)}
      end)

      message = %{
        "event" => "claude.task.create",
        "event_id" => event_id,
        "tenant_id" => tenant_id,
        "user_id" => "00000000-0000-0000-0000-000000000002",
        "payload" => %{"title" => "brain", "description" => "The following goals are at risk..."}
      }

      assert :ok = BotArmyGtd.Handlers.ClaudeHandler.handle_task_create(message)
    end

    test "a changed count in the title still lands on the same row" do
      tenant_id = BotArmyLibraryCore.Tenant.default_tenant_id()
      event_id = UUID.uuid4()
      existing_id = UUID.uuid4()

      existing_task = %{
        "id" => existing_id,
        "source" => "claude",
        "title" => "There are 3 GTD inbox items older than 24 hours that need processing",
        "description" => "There are 3 GTD inbox items...",
        "source_metadata" => %{"auto_generated" => true}
      }

      expect(BotArmyGtd.TaskStoreMock, :list, fn ^tenant_id, _filters ->
        {:ok, [existing_task]}
      end)

      expect(BotArmyGtd.TaskStoreMock, :update, fn ^existing_id, update_payload ->
        assert update_payload["description"] =~ ~r/^<!-- gtd:recurrence n=2 /
        assert update_payload["description"] =~ "There are 7 GTD inbox items"
        {:ok, Map.merge(existing_task, update_payload)}
      end)

      message = %{
        "event" => "claude.task.create",
        "event_id" => event_id,
        "tenant_id" => tenant_id,
        "user_id" => "00000000-0000-0000-0000-000000000002",
        "payload" => %{
          "title" => "There are 7 GTD inbox items older than 24 hours that need processing",
          "description" => "There are 7 GTD inbox items..."
        }
      }

      assert :ok = BotArmyGtd.Handlers.ClaudeHandler.handle_task_create(message)
    end

    test "a task a person wrote is not merged into a monitor row" do
      tenant_id = BotArmyLibraryCore.Tenant.default_tenant_id()
      event_id = UUID.uuid4()

      human = %{
        "id" => UUID.uuid4(),
        "source" => "claude",
        "title" => "There are 3 GTD inbox items older than 24 hours that need processing",
        "description" => "",
        "source_metadata" => %{}
      }

      expect(BotArmyGtd.TaskStoreMock, :list, fn ^tenant_id, _filters -> {:ok, [human]} end)

      expect(BotArmyGtd.TaskStoreMock, :create, fn payload ->
        assert payload["title"] ==
                 "There are 9 GTD inbox items older than 24 hours that need processing"

        {:ok, Map.put(payload, "id", UUID.uuid4())}
      end)

      message = %{
        "event" => "claude.task.create",
        "event_id" => event_id,
        "tenant_id" => tenant_id,
        "user_id" => "00000000-0000-0000-0000-000000000002",
        "payload" => %{
          "title" => "There are 9 GTD inbox items older than 24 hours that need processing",
          "description" => "There are 9 GTD inbox items..."
        }
      }

      assert :ok = BotArmyGtd.Handlers.ClaudeHandler.handle_task_create(message)
    end
  end
end
