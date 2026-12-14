defmodule BotArmyGtd.NATS.GoalRequestReplyTest do
  @moduledoc """
  A door that computes an answer and throws it away is indistinguishable from a door that is down.

  The four `gtd.goal.*` handlers RETURN their answer (`{:ok, response}`) and leave the publishing to
  whoever called them — the shape an event handler has, where nobody is waiting. The consumer's
  fallback dispatch handed those messages to `route_message/1` and dropped the return value, so
  `gtd.goal.list` and `gtd.goal.status` were subscribed, received the request, ran the query, wrote
  `Plans listed: … count=0` to the log, and answered the caller with nothing.

  Measured 2026-12-14: `gtd.goal.list` with a well-formed eight-field envelope got no reply in 20 s
  while the log showed the answer being built at the same instant — the door was silent without
  being down, slow or starved.

  These tests ask the same door without a broker. A refusal is the handler's own business (it
  publishes `publish_error/5` itself), so an error is reported here as an error and never
  double-published.
  """
  use ExUnit.Case, async: true
  @moduletag :nats

  alias BotArmyGtd.NATS.Consumer

  # The store is a GenServer this test does not need: what is under test is whether the consumer
  # turns the handler's return value into a reply, not what the plan table holds.
  defmodule PlanStoreStub do
    def list(_tenant_id, _filters), do: {:ok, []}
    def get(_tenant_id, _plan_id), do: {:error, :not_found}
  end

  setup do
    previous = Application.get_env(:bot_army_gtd, :plan_store)
    Application.put_env(:bot_army_gtd, :plan_store, PlanStoreStub)

    on_exit(fn ->
      if previous do
        Application.put_env(:bot_army_gtd, :plan_store, previous)
      else
        Application.delete_env(:bot_army_gtd, :plan_store)
      end
    end)
  end

  defp envelope(payload) do
    Jason.encode!(%{
      "schema_version" => "1.0",
      "event" => "probe",
      "event_id" => "probe-#{System.unique_integer([:positive])}",
      "triggered_by" => "user",
      "source" => "test",
      "source_node" => "test@localhost",
      "tenant_id" => "00000000-0000-0000-0000-000000000001",
      "timestamp" => "2026-12-14T00:00:00Z",
      "payload" => payload
    })
  end

  describe "a goal door answers the caller who asked" do
    test "gtd.goal.list builds a reply instead of dropping its handler's return" do
      answer = Consumer.goal_request_answer("gtd.goal.list", envelope(%{"filter" => "active"}))

      body = Jason.decode!(answer)
      assert body["ok"] == true
      assert body["data"]["filter"] == "active"
      assert body["data"]["plans"] == []
    end

    test "gtd.goal.status refuses a missing plan_id in the fleet's shape, to the caller" do
      body =
        "gtd.goal.status"
        |> Consumer.goal_request_answer(envelope(%{}))
        |> Jason.decode!()

      assert body["ok"] == false
      assert body["code"] == "missing_fields"
      assert body["missing"] == ["plan_id"]
    end

    test "gtd.goal.status answers an unknown plan_id instead of publishing an event nobody asked for" do
      body =
        "gtd.goal.status"
        |> Consumer.goal_request_answer(envelope(%{"plan_id" => "00000000-0000-0000-0000-0000000000ff"}))
        |> Jason.decode!()

      assert body["ok"] == false
      assert body["error"] =~ "gtd.goal.status could not answer"
    end

    test "a body that is not an envelope names the fields the door could not find" do
      body = "gtd.goal.list" |> Consumer.goal_request_answer("{}") |> Jason.decode!()

      assert body["ok"] == false
      assert body["code"] == "invalid_request"
      assert body["error"] =~ "missing: event_id, event, schema_version"
    end
  end
end
