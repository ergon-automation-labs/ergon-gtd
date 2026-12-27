defmodule BotArmyGtd.Handlers.TaskHandlerTest do
  use ExUnit.Case
  @moduletag :handlers
  import Mox

  setup :verify_on_exit!

  describe "handle_create/1" do
    test "successfully creates a task" do
      expected_task = %{
        "id" => "test-task-id",
        "title" => "Learn Elixir",
        "project_id" => "project-1",
        "description" => "Master the fundamentals",
        "priority" => "normal",
        "status" => "active",
        "created_at" => "2024-01-01T00:00:00"
      }

      expect(BotArmyGtd.TaskStoreMock, :create, fn payload when is_map(payload) ->
        {:ok, expected_task}
      end)

      message = valid_create_message()
      assert {:ok, ^expected_task} = BotArmyGtd.Handlers.TaskHandler.handle_create(message)
    end

    test "passes goal_id through create payload" do
      expect(BotArmyGtd.TaskStoreMock, :create, fn payload when is_map(payload) ->
        assert payload["goal_id"] == "goal-123"
        {:ok, %{"id" => "task-1", "title" => payload["title"], "goal_id" => payload["goal_id"]}}
      end)

      message =
        valid_create_message()
        |> put_in(["payload", "goal_id"], "goal-123")

      assert {:ok, %{"goal_id" => "goal-123"}} =
               BotArmyGtd.Handlers.TaskHandler.handle_create(message)
    end

    test "returns error for missing required field" do
      message =
        valid_create_message()
        |> put_in(["payload", "title"], nil)

      assert {:error, {:missing_field, "title"}} =
               BotArmyGtd.Handlers.TaskHandler.handle_create(message)
    end

    test "creates task and allows optional decomposition trigger flag" do
      expected_task = %{
        "id" => "decompose-task-id",
        "title" => "Break this down",
        "project_id" => "project-1",
        "priority" => "normal",
        "status" => "active"
      }

      expect(BotArmyGtd.TaskStoreMock, :create, fn payload when is_map(payload) ->
        assert payload["decompose"] == true
        {:ok, expected_task}
      end)

      message =
        valid_create_message()
        |> put_in(["payload", "decompose"], true)

      assert {:ok, ^expected_task} = BotArmyGtd.Handlers.TaskHandler.handle_create(message)
    end

    test "rejects suspicious nonode test payloads" do
      message =
        valid_create_message()
        |> Map.put("event_id", "parse-event-id")
        |> Map.put("source_node", "nonode@nohost")
        |> put_in(["payload", "task_id"], "task-1")

      assert {:error, :rejected_suspected_test_data} =
               BotArmyGtd.Handlers.TaskHandler.handle_create(message)
    end
  end

  describe "handle_update/1" do
    test "successfully updates a task" do
      task_id = "test-task-id"

      payload = %{
        "task_id" => task_id,
        "title" => "Updated Title",
        "priority" => "high"
      }

      expected_task = %{
        "id" => task_id,
        "title" => "Updated Title",
        "project_id" => "project-1",
        "priority" => "high",
        "status" => "active"
      }

      expect(BotArmyGtd.TaskStoreMock, :get, fn _tenant_id, ^task_id ->
        {:ok, %{"id" => task_id, "status" => "inbox", "source_metadata" => %{}}}
      end)

      expect(BotArmyGtd.TaskStoreMock, :update, fn ^task_id, update_payload ->
        assert update_payload["title"] == payload["title"]
        assert update_payload["priority"] == payload["priority"]
        {:ok, expected_task}
      end)

      update_msg = %{
        "event_id" => UUID.uuid4(),
        "event" => "gtd.task.update",
        "payload" => payload
      }

      BotArmyGtd.Handlers.TaskHandler.handle_update(update_msg)
    end

    test "passes goal_id through update payload" do
      task_id = "test-task-id"

      payload = %{
        "task_id" => task_id,
        "goal_id" => "goal-abc"
      }

      expect(BotArmyGtd.TaskStoreMock, :get, fn _tenant_id, ^task_id ->
        {:ok, %{"id" => task_id, "status" => "inbox", "source_metadata" => %{}}}
      end)

      expect(BotArmyGtd.TaskStoreMock, :update, fn ^task_id, update_payload ->
        assert update_payload["goal_id"] == "goal-abc"
        {:ok, %{"id" => task_id, "goal_id" => "goal-abc"}}
      end)

      update_msg = %{
        "event_id" => UUID.uuid4(),
        "event" => "gtd.task.update",
        "payload" => payload
      }

      assert :ok = BotArmyGtd.Handlers.TaskHandler.handle_update(update_msg)
    end

    test "returns error when updating non-existent task" do
      task_id = "non-existent-id"

      payload = %{
        "task_id" => task_id,
        "title" => "Updated Title"
      }

      expect(BotArmyGtd.TaskStoreMock, :get, fn _tenant_id, ^task_id ->
        {:ok, %{"id" => task_id, "status" => "inbox", "source_metadata" => %{}}}
      end)

      expect(BotArmyGtd.TaskStoreMock, :update, fn ^task_id, update_payload ->
        assert update_payload["title"] == payload["title"]
        {:error, :not_found}
      end)

      update_msg = %{
        "event_id" => UUID.uuid4(),
        "event" => "gtd.task.update",
        "payload" => payload
      }

      assert {:error, :not_found} = BotArmyGtd.Handlers.TaskHandler.handle_update(update_msg)
    end

    test "refreshes active_until when updating active task" do
      task_id = "active-task-id"

      payload = %{
        "task_id" => task_id,
        "title" => "Still active"
      }

      expect(BotArmyGtd.TaskStoreMock, :get, fn _tenant_id, ^task_id ->
        {:ok, %{"id" => task_id, "status" => "active", "source_metadata" => %{}}}
      end)

      expect(BotArmyGtd.TaskStoreMock, :update, fn ^task_id, update_payload ->
        assert update_payload["source_metadata"]["active_until"]
        {:ok, %{"id" => task_id, "status" => "active"}}
      end)

      update_msg = %{
        "event_id" => UUID.uuid4(),
        "event" => "gtd.task.update",
        "payload" => payload
      }

      assert :ok = BotArmyGtd.Handlers.TaskHandler.handle_update(update_msg)
    end

    test "demotes expired active task to inbox, leaving the description alone" do
      task_id = "expired-task-id"

      expired =
        DateTime.utc_now()
        |> DateTime.add(-3600, :second)
        |> DateTime.to_iso8601()

      payload = %{
        "task_id" => task_id,
        "title" => "Old active task"
      }

      # `TaskStore.get` only returns a task whose `tenant_id` matches the one asked for
      # (task_store.ex:512), so a task map always carries it. The backlog note is written
      # from this field, and a map without it used to raise inside the note store.
      expect(BotArmyGtd.TaskStoreMock, :get, fn tenant_id, ^task_id ->
        {:ok,
         %{
           "id" => task_id,
           "tenant_id" => tenant_id,
           "status" => "active",
           "description" => "existing desc",
           "source_metadata" => %{"active_until" => expired}
         }}
      end)

      expect(BotArmyGtd.TaskStoreMock, :update, fn ^task_id, update_payload ->
        assert update_payload["status"] == "inbox"
        # The backlog line is a note now, not a paragraph appended to the description:
        # "the description is byte-identical before and after" is the acceptance check the
        # notes work exists to satisfy.
        refute Map.has_key?(update_payload, "description")
        assert update_payload["source_metadata"]["active_until"] == nil
        {:ok, %{"id" => task_id, "status" => "inbox"}}
      end)

      update_msg = %{
        "event_id" => UUID.uuid4(),
        "event" => "gtd.task.update",
        "payload" => payload
      }

      assert :ok = BotArmyGtd.Handlers.TaskHandler.handle_update(update_msg)
    end
  end

  describe "handle_complete/1" do
    test "successfully completes a task" do
      task_id = "test-task-id"

      expected_task = %{
        "id" => task_id,
        "title" => "Learn Elixir",
        "status" => "completed",
        "completed_at" => "2024-01-01T00:00:00"
      }

      expect(BotArmyGtd.TaskStoreMock, :complete, fn ^task_id ->
        {:ok, expected_task}
      end)

      message = %{
        "event_id" => UUID.uuid4(),
        "event" => "gtd.task.complete",
        "payload" => %{"task_id" => task_id}
      }

      assert :ok = BotArmyGtd.Handlers.TaskHandler.handle_complete(message)
    end

    test "returns error for non-existent task" do
      task_id = "non-existent-id"

      expect(BotArmyGtd.TaskStoreMock, :complete, fn ^task_id ->
        {:error, :not_found}
      end)

      message = %{
        "event_id" => UUID.uuid4(),
        "event" => "gtd.task.complete",
        "payload" => %{"task_id" => task_id}
      }

      assert {:error, :not_found} = BotArmyGtd.Handlers.TaskHandler.handle_complete(message)
    end
  end

  describe "handle_update/1 - Claude task operations" do
    test "successfully claims a task" do
      task_id = "test-task-id"

      payload = %{
        "task_id" => task_id,
        "status" => "claimed"
      }

      expected_task = %{
        "id" => task_id,
        "title" => "Test Task",
        "project_id" => "project-1",
        "priority" => "normal",
        "status" => "claimed"
      }

      expect(BotArmyGtd.TaskStoreMock, :get, fn _tenant_id, ^task_id ->
        {:ok, %{"id" => task_id, "status" => "inbox", "source_metadata" => %{}}}
      end)

      expect(BotArmyGtd.TaskStoreMock, :update, fn ^task_id, update_payload ->
        assert update_payload["status"] == payload["status"]
        {:ok, expected_task}
      end)

      update_msg = %{
        "event_id" => UUID.uuid4(),
        "event" => "gtd.task.update",
        "payload" => payload
      }

      BotArmyGtd.Handlers.TaskHandler.handle_update(update_msg)
    end

    test "successfully updates task with result" do
      task_id = "test-task-id"

      payload = %{
        "task_id" => task_id,
        "status" => "completed",
        "result" => %{
          "output" => "Task completed successfully",
          "success" => true,
          "metrics" => %{"duration_ms" => 123}
        }
      }

      expected_task = %{
        "id" => task_id,
        "title" => "Test Task",
        "status" => "completed",
        "result" => payload["result"]
      }

      expect(BotArmyGtd.TaskStoreMock, :get, fn _tenant_id, ^task_id ->
        {:ok, %{"id" => task_id, "status" => "inbox", "source_metadata" => %{}}}
      end)

      expect(BotArmyGtd.TaskStoreMock, :update, fn ^task_id, update_payload ->
        assert update_payload["status"] == payload["status"]
        assert update_payload["result"] == payload["result"]
        {:ok, expected_task}
      end)

      update_msg = %{
        "event_id" => UUID.uuid4(),
        "event" => "gtd.task.update",
        "payload" => payload
      }

      BotArmyGtd.Handlers.TaskHandler.handle_update(update_msg)
    end
  end

  # Helper functions

  defp valid_create_message do
    %{
      "event_id" => UUID.uuid4(),
      "event" => "gtd.task.create",
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "test_client",
      "source_node" => "test_node",
      "triggered_by" => "manual",
      "schema_version" => "1.0",
      "tenant_id" => "00000000-0000-0000-0000-000000000001",
      "user_id" => nil,
      "payload" => %{
        "title" => "Learn Elixir",
        "project_id" => "project-1",
        "description" => "Master the fundamentals",
        "priority" => "normal"
      }
    }
  end

  describe "handle_delete/1, the one door that never worked" do
    # Measured on air 2026-12-10: every `gtd.task.command.delete` died before the
    # store write, at two different lines, for two different reasons --
    # `Publisher.request/3` did not exist, then an approved deletion raised
    # `CaseClauseError: no case clause matching: :ok`. Both are pinned here.
    setup do
      previous = Application.get_env(:bot_army_gtd, :intelligence_request)

      on_exit(fn ->
        if previous do
          Application.put_env(:bot_army_gtd, :intelligence_request, previous)
        else
          Application.delete_env(:bot_army_gtd, :intelligence_request)
        end
      end)

      :ok
    end

    test "an approved deletion deletes the row and answers :ok" do
      Application.put_env(:bot_army_gtd, :intelligence_request, fn subject, payload, opts ->
        assert subject == "bridge.nexus.intelligence.verify"
        assert payload["action"] == "gtd.task.delete"
        assert payload["payload"]["task_id"] == "task-to-delete"
        # 45s exceeds the gate's measured 28.5s leaf (2026-12-27T14:08:57Z).
        assert opts[:timeout_ms] == 45_000

        {:ok,
         %{
           "ok" => true,
           "data" => %{"verified" => true, "decision" => "approve", "because" => "a duplicate"}
         }}
      end)

      expect(BotArmyGtd.TaskStoreMock, :get, fn _tenant, "task-to-delete" ->
        {:ok, %{"id" => "task-to-delete", "title" => "duplicate"}}
      end)

      # The behaviour's update is update/2: scoped_update/3 falls back to it when the
      # store does not export update/3.
      expect(BotArmyGtd.TaskStoreMock, :update, fn "task-to-delete", changes ->
        assert changes == %{"status" => "deleted"}
        {:ok, %{"id" => "task-to-delete", "status" => "deleted"}}
      end)

      assert :ok = BotArmyGtd.Handlers.TaskHandler.handle_delete(delete_message())
    end

    test "a refusal fails closed and names the refusal" do
      Application.put_env(:bot_army_gtd, :intelligence_request, fn _s, _p, _o ->
        {:ok,
         %{
           "ok" => true,
           "data" => %{
             "verified" => false,
             "decision" => "refuse",
             "code" => "rejected",
             "reasoning" => "an open incident references this task"
           }
         }}
      end)

      expect(BotArmyGtd.TaskStoreMock, :get, fn _t, _id ->
        {:ok, %{"id" => "task-to-delete", "title" => "live incident"}}
      end)

      assert {:error, :strategic_rejection} =
               BotArmyGtd.Handlers.TaskHandler.handle_delete(delete_message())
    end

    test "a gate that could not decide is its own answer, not a refusal" do
      Application.put_env(:bot_army_gtd, :intelligence_request, fn _s, _p, _o ->
        {:ok,
         %{
           "ok" => true,
           "data" => %{
             "verified" => false,
             "decision" => "unclear",
             "code" => "unverified",
             "reasoning" => "the request names no task_id"
           }
         }}
      end)

      expect(BotArmyGtd.TaskStoreMock, :get, fn _t, _id ->
        {:ok, %{"id" => "task-to-delete", "title" => "probe"}}
      end)

      assert {:error, :verification_unclear} =
               BotArmyGtd.Handlers.TaskHandler.handle_delete(delete_message())
    end

    test "a repeat delete is success, because the requested state already holds" do
      # Measured 08:35:02Z on 0.9.19: a janitor's second pass answered
      # `delete_failed :not_found` for every row it had already removed.
      Application.put_env(:bot_army_gtd, :intelligence_request, fn _s, _p, _o ->
        {:ok, %{"ok" => true, "data" => %{"verified" => true, "decision" => "approve"}}}
      end)

      expect(BotArmyGtd.TaskStoreMock, :get, fn _t, _id ->
        {:ok, %{"id" => "task-to-delete", "title" => "already gone", "status" => "deleted"}}
      end)

      expect(BotArmyGtd.TaskStoreMock, :update, fn _id, _changes -> {:error, :not_found} end)

      # The tombstone lives in the database, not the snapshot the delete emptied.
      expect(BotArmyGtd.TaskStoreMock, :marked_deleted?, fn _t, _id -> true end)

      assert :ok = BotArmyGtd.Handlers.TaskHandler.handle_delete(delete_message())
    end

    test "a store that refuses the write for another reason still fails" do
      Application.put_env(:bot_army_gtd, :intelligence_request, fn _s, _p, _o ->
        {:ok, %{"ok" => true, "data" => %{"verified" => true, "decision" => "approve"}}}
      end)

      expect(BotArmyGtd.TaskStoreMock, :get, fn _t, _id ->
        {:ok, %{"id" => "task-to-delete", "title" => "live", "status" => "active"}}
      end)

      expect(BotArmyGtd.TaskStoreMock, :update, fn _id, _changes -> {:error, :conflict} end)

      expect(BotArmyGtd.TaskStoreMock, :marked_deleted?, fn _t, _id -> false end)

      assert {:error, :conflict} =
               BotArmyGtd.Handlers.TaskHandler.handle_delete(delete_message())
    end

    test "an unreachable gate fails closed" do
      Application.put_env(:bot_army_gtd, :intelligence_request, fn _s, _p, _o ->
        {:error, :timeout}
      end)

      expect(BotArmyGtd.TaskStoreMock, :get, fn _t, _id ->
        {:ok, %{"id" => "task-to-delete", "title" => "probe"}}
      end)

      assert {:error, :verification_failed} =
               BotArmyGtd.Handlers.TaskHandler.handle_delete(delete_message())
    end

    test "a gate that answers with an error envelope is unavailable, not unintelligible" do
      # Measured 2026-12-27: the gate answered `%{"ok" => false, "error" => "..."}` on
      # every delete for three hours. That envelope matched no success clause, so it
      # fell through to `:unexpected_response`, which reads as a wire-format bug and
      # kept anyone from looking at the dependency. It still fails closed.
      Application.put_env(:bot_army_gtd, :intelligence_request, fn _s, _p, _o ->
        {:ok, %{"ok" => false, "error" => "verification refused: {:unavailable, :timeout}"}}
      end)

      expect(BotArmyGtd.TaskStoreMock, :get, fn _t, _id ->
        {:ok, %{"id" => "task-to-delete", "title" => "probe"}}
      end)

      assert {:error, :verification_failed} =
               BotArmyGtd.Handlers.TaskHandler.handle_delete(delete_message())
    end

    test "a machine-written row is deleted without asking the gate" do
      # The gate protects a person's intent to remove something that matters. A
      # monitor row has no such person, the dedupe keeps the body on the survivor,
      # and the write is still announced -- so the question has no answer worth
      # waiting 3s for. 277 housekeeping deletes were refused over exactly this on
      # 2026-12-27.
      Application.put_env(:bot_army_gtd, :intelligence_request, fn _s, _p, _o ->
        raise "the gate must not be consulted for a machine-written row"
      end)

      expect(BotArmyGtd.TaskStoreMock, :get, fn _t, _id ->
        {:ok,
         %{
           "id" => "task-to-delete",
           "title" => "There are 3 GTD inbox items older than 24 hours",
           "source" => "claude",
           "source_metadata" => %{"auto_generated" => true}
         }}
      end)

      expect(BotArmyGtd.TaskStoreMock, :update, fn "task-to-delete", changes ->
        assert changes == %{"status" => "deleted"}
        {:ok, %{"id" => "task-to-delete", "status" => "deleted"}}
      end)

      assert :ok = BotArmyGtd.Handlers.TaskHandler.handle_delete(delete_message())
    end

    test "a person's row still needs the gate" do
      Application.put_env(:bot_army_gtd, :intelligence_request, fn _s, _p, _o ->
        {:ok, %{"ok" => true, "data" => %{"verified" => false, "reasoning" => "not a duplicate"}}}
      end)

      expect(BotArmyGtd.TaskStoreMock, :get, fn _t, _id ->
        {:ok,
         %{
           "id" => "task-to-delete",
           "title" => "File the taxes",
           "source" => "user",
           "source_metadata" => %{}
         }}
      end)

      assert {:error, :strategic_rejection} =
               BotArmyGtd.Handlers.TaskHandler.handle_delete(delete_message())
    end

    defp delete_message do
      %{
        "event_id" => UUID.uuid4(),
        "event" => "gtd.task.command.delete",
        "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "source" => "test_client",
        "source_node" => "test_node",
        "triggered_by" => "manual",
        "schema_version" => "1.0",
        "tenant_id" => "00000000-0000-0000-0000-000000000001",
        "user_id" => nil,
        "payload" => %{"task_id" => "task-to-delete"}
      }
    end
  end
end
