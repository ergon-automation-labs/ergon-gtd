defmodule BotArmyGtd.NATS.WriteReceiptTest do
  @moduledoc """
  `gtd.task.update` and `gtd.task.complete` owe the caller the row, not `{}`.

  Measured 2026-12-10 on air (0.9.22): both answered `Reply.ok(%{})`, so a caller could
  not tell a write that stuck from one that did not — the same defect that made
  `gtd.task.command.delete` look dead until it answered with a read-back.
  """

  use ExUnit.Case, async: true
  import Mox

  @moduletag :nats

  setup :verify_on_exit!

  alias BotArmyGtd.NATS.WriteReceipt

  defp store(answer) do
    expect(BotArmyGtd.TaskStoreMock, :get, fn _tenant, _id -> answer end)
    BotArmyGtd.TaskStoreMock
  end

  defp update_message(payload) do
    %{
      "event_id" => "evt-1",
      "event" => "gtd.task.command.update",
      "tenant_id" => "00000000-0000-0000-0000-000000000001",
      "payload" => Map.put(payload, "task_id", "task-1")
    }
  end

  describe "artifact/4" do
    test "reads the fields the request named back from the store" do
      message = update_message(%{"title" => "new title", "status" => "active"})
      fields = WriteReceipt.update_fields(message["payload"])

      {:ok, artifact, match} =
        WriteReceipt.artifact(
          message,
          Map.keys(fields),
          fields,
          store(
            {:ok,
             %{
               "id" => "task-1",
               "title" => "new title",
               "status" => "active",
               "updated_at" => "2026-12-10T21:00:00Z"
             }}
          )
        )

      assert artifact["id"] == "task-1"
      assert artifact["fields"] == %{"title" => "new title", "status" => "active"}
      assert artifact["updated_at"] == "2026-12-10T21:00:00Z"
      assert match == %{"matches" => true, "mismatched" => []}
    end

    test "a field the handler transformed is reported, not hidden" do
      message = update_message(%{"status" => "active"})
      fields = WriteReceipt.update_fields(message["payload"])

      # An expired active_until is the handler's own business; the store still holds the
      # status the caller asked for, and the receipt says so rather than pretending the
      # payload was applied verbatim.
      {:ok, _artifact, match} =
        WriteReceipt.artifact(
          message,
          Map.keys(fields),
          fields,
          store({:ok, %{"id" => "task-1", "status" => "inbox", "updated_at" => "now"}})
        )

      assert match["matches"] == false
      assert [%{"field" => "status", "store" => "inbox"}] = match["mismatched"]
    end

    test "a completion asserts nothing, so there is no match report to misread" do
      message = %{
        "event_id" => "evt-2",
        "tenant_id" => "00000000-0000-0000-0000-000000000001",
        "payload" => %{"task_id" => "task-2"}
      }

      {:ok, artifact, match} =
        WriteReceipt.artifact(
          message,
          ["status"],
          %{},
          store({:ok, %{"id" => "task-2", "status" => "completed", "updated_at" => "now"}})
        )

      assert artifact["fields"] == %{"status" => "completed"}
      assert is_nil(match)
    end

    test "a store that cannot be read is not an applied write" do
      message = update_message(%{"title" => "new title"})
      fields = WriteReceipt.update_fields(message["payload"])

      assert {:error, "read_back", reason} =
               WriteReceipt.artifact(
                 message,
                 Map.keys(fields),
                 fields,
                 store({:error, :not_found})
               )

      assert reason =~ "did not return the row"
    end

    test "a nil updated_at does not turn into a field the store never held" do
      message = update_message(%{"title" => "new title"})
      fields = WriteReceipt.update_fields(message["payload"])

      {:ok, artifact, _} =
        WriteReceipt.artifact(
          message,
          Map.keys(fields) ++ ["description"],
          fields,
          store({:ok, %{"id" => "task-1", "title" => "new title", "description" => nil}})
        )

      refute Map.has_key?(artifact["fields"], "description")
    end
  end

  describe "update_fields/1" do
    test "drops what identifies the row or answers a confirmation, keeps what it changes" do
      fields =
        WriteReceipt.update_fields(%{
          "task_id" => "task-1",
          "confirmed" => true,
          "title" => "new title",
          "status" => "deleted",
          "description" => nil
        })

      assert fields == %{"title" => "new title", "status" => "deleted"}
    end
  end
end
