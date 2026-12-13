defmodule BotArmyGtd.NATS.ConsumerRefusalTest do
  @moduledoc """
  The three doors on this bot that answered a missing field in their own words.

  `gtd.task.get` said `"task_id required" :missing_field`; `gtd.task.checkout` and
  `gtd.task.checkin` both said `"task_id and agent_id required" :validation_error`. A caller that
  wanted to say "you forgot the task" had to know which door it had asked, and the code it got
  back (`validation_error`) named nothing at all.

  Now each door's fields are a row in one table, and the refusal is the fleet's:
  `code: "missing_fields"`, a `missing` list, one sentence naming the whole contract, and an
  `origin` for whoever asked. The table grows door by door — a subject with no row is answered
  exactly as before — so a partial table cannot refuse a door it has not been taught about.
  """
  use ExUnit.Case, async: true
  @moduletag :nats

  alias BotArmyGtd.NATS.Consumer

  defp refusal(subject, params) do
    subject |> Consumer.refuse_missing(params) |> Jason.decode!()
  end

  describe "a request that lacks a field is refused by name" do
    test "gtd.task.get names the task it was not given" do
      body = refusal("gtd.task.get", %{})

      assert body["ok"] == false
      assert body["code"] == "missing_fields"
      assert body["missing"] == ["task_id"]
      assert body["error"] == "gtd.task.get needs task_id; missing: task_id"
    end

    test "gtd.task.checkout names both fields it needs, and only the missing ones" do
      assert refusal("gtd.task.checkout", %{})["missing"] == ["task_id", "agent_id"]

      half = refusal("gtd.task.checkout", %{"task_id" => "t-1"})
      assert half["missing"] == ["agent_id"]
      assert half["error"] == "gtd.task.checkout needs task_id, agent_id; missing: agent_id"
    end

    test "gtd.task.checkin is the same shape, and a blank is a missing field" do
      for value <- [nil, "", "   ", "\n\t"] do
        body = refusal("gtd.task.checkin", %{"task_id" => value, "agent_id" => "a-1"})

        assert body["code"] == "missing_fields", "task_id #{inspect(value)} was accepted"
        assert body["missing"] == ["task_id"]
      end
    end

    test "every converted door answers an empty payload with its own row" do
      for {subject, required} <- [
            {"gtd.task.get", ["task_id"]},
            {"gtd.task.checkout", ["task_id", "agent_id"]},
            {"gtd.task.checkin", ["task_id", "agent_id"]}
          ] do
        body = refusal(subject, %{})

        assert body["missing"] == required

        assert body["error"] ==
                 "#{subject} needs #{Enum.join(required, ", ")}; " <>
                   "missing: #{Enum.join(required, ", ")}"
      end
    end
  end

  describe "the refusal says who asked" do
    test "an undeclared sender is null, never a guess" do
      assert refusal("gtd.task.get", %{})["origin"] == %{"bot" => nil, "node" => nil}
    end

    test "a sender the consumer already recorded is named" do
      BotArmyLibraryRuntime.Correlation.remember([
        {"x-source-bot", "claude-bridge"},
        {"x-source-node", "air"}
      ])

      on_exit(fn -> BotArmyLibraryRuntime.Correlation.remember([]) end)

      assert refusal("gtd.task.get", %{})["origin"] == %{
               "bot" => "claude-bridge",
               "node" => "air"
             }
    end
  end
end
