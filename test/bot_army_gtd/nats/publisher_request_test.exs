defmodule BotArmyGtd.NATS.PublisherRequestTest do
  use ExUnit.Case, async: true

  @moduletag :nats

  alias BotArmyGtd.NATS.Publisher

  # Measured 2026-12-10 08:07:19Z on air (gtd 0.9.16): every
  # `gtd.task.command.delete` raised
  #
  #   ** (UndefinedFunctionError) function BotArmyGtd.NATS.Publisher.request/3
  #      is undefined or private
  #       (bot_army_gtd) lib/bot_army_gtd/handlers/task_handler.ex:460
  #          BotArmyGtd.Handlers.TaskHandler.verify_deletion_intent/4
  #
  # and killed the consumer, which reconnected and re-subscribed. The delete path
  # was dead in a way that looked like an intelligence timeout: nothing replied,
  # nothing was deleted, and the task stayed `active`.
  test "the deletion gate's request/3 exists on the module the handler calls" do
    assert Code.ensure_loaded?(Publisher)
    assert function_exported?(Publisher, :request, 3)
    assert function_exported?(Publisher, :request, 2)
  end

  test "request/3 delegates to the library publisher instead of growing its own wire" do
    # A facade that reimplemented the request would be a second wire format to keep
    # honest. The library owns it; this asserts the delegation target, not the call.
    assert Code.ensure_loaded?(BotArmyLibraryRuntime.NATS.Publisher)
    assert function_exported?(BotArmyLibraryRuntime.NATS.Publisher, :request, 3)
  end
end
