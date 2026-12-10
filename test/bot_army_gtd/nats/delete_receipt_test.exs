defmodule BotArmyGtd.NATS.DeleteReceiptTest do
  use ExUnit.Case, async: true
  import Mox

  @moduletag :nats

  setup :verify_on_exit!

  alias BotArmyGtd.NATS.DeleteReceipt

  # The mock stands in for the store so a test can show the read-back failing without
  # a database, which is the case that decides whether an `ok` means anything.
  defp store(answer) do
    expect(BotArmyGtd.TaskStoreMock, :get, fn _tenant, _id -> answer end)
    BotArmyGtd.TaskStoreMock
  end

  defp delete_message do
    %{
      "event_id" => "evt-1",
      "event" => "gtd.task.command.delete",
      "tenant_id" => "00000000-0000-0000-0000-000000000001",
      "payload" => %{"task_id" => "task-to-delete"}
    }
  end

  test "the receipt is the row read back from the store, not the handler's word" do
    body =
      DeleteReceipt.reply(
        delete_message(),
        store(
          {:ok,
           %{
             "id" => "task-to-delete",
             "status" => "deleted",
             "updated_at" => "2026-12-10T16:25:28Z"
           }}
        )
      )

    assert body["applied"] == true

    assert body["artifact"] == %{
             "id" => "task-to-delete",
             "field" => "status",
             "value" => "deleted",
             "updated_at" => "2026-12-10T16:25:28Z"
           }
  end

  test "a read-back that fails says so instead of claiming an unverified success" do
    body = DeleteReceipt.reply(delete_message(), store({:error, :not_found}))

    assert body["applied"] == true
    assert body["artifact"] == nil
    assert body["read_back_error"] =~ "not_found"
  end

  test "a store that shows a row the handler did not delete is visible in the artifact" do
    # The point of reading back: if status is still `active`, the caller sees the truth.
    body =
      DeleteReceipt.reply(
        delete_message(),
        store({:ok, %{"id" => "task-to-delete", "status" => "active"}})
      )

    assert body["artifact"]["value"] == "active"
  end
end
