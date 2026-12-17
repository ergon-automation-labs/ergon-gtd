defmodule BotArmyGtd.NATS.ConsumerStateHandoffTest do
  @moduledoc """
  The consumer must keep its own state across messages it answers for other people.

  `handle_info({:msg, msg}, state)` used to assign whatever the dispatch returned as the next
  GenServer state. Branches end in `reply_traced/3` (which answers with `Gnat.pub/4`'s `:ok`) or,
  through the fallback clause, in a Gossip handler (`Publisher.publish/2` -> `{:ok, subject}`).
  Both are receipts for a reply, not a state, and either one replaced the state with itself. The
  crash landed on the *next* request, at `state.conn` — `%KeyError{key: :conn, term: {:ok,
  "gossip.social.reply"}}` and `%UndefinedFunctionError{module: :ok, function: :conn}` on
  2026-12-17, all day, on read doors that had done nothing wrong.

  These tests hold the invariant at the door: after a message the consumer answers, the state it
  returns is the state it was given.
  """
  use ExUnit.Case, async: true

  @moduletag :nats

  alias BotArmyGtd.NATS.Consumer

  defp state, do: %{subscriptions: [], reconnect_attempt: 0, conn: nil, opts: []}

  defp deliver(topic, body, state, reply_to \\ nil) do
    Consumer.handle_info(
      {:msg, %{topic: topic, body: body, headers: [], reply_to: reply_to}},
      state
    )
  end

  describe "a message that answers someone else never becomes the state" do
    test "a gossip invite whose handler publishes a reply" do
      # `Gossip.handle_social_invite/1` ends with `Publisher.publish("gossip.social.reply", _)`,
      # whose success value is `{:ok, "gossip.social.reply"}`.
      body =
        Jason.encode!(%{
          "payload" => %{"from_bot" => "gossip", "to_bot" => "gtd_bot"},
          "tenant_id" => "00000000-0000-0000-0000-000000000001"
        })

      assert {:noreply, returned} = deliver("gossip.social.invite", body, state())
      assert returned == state()
      assert returned.conn == nil
    end

    test "an unknown subject with a body nobody can decode" do
      # The fallback branch logs and hands back `Logger.warning/1`'s `:ok`.
      assert {:noreply, returned} = deliver("gtd.nothing.here", "{not json", state())
      assert returned == state()
    end

    test "the next read still works after one of those messages" do
      # The failure this pins: the second call raised instead of answering, because the state
      # had become a receipt between the two.
      body = Jason.encode!(%{"payload" => %{"from_bot" => "gossip", "to_bot" => "gtd_bot"}})
      {:noreply, after_gossip} = deliver("gossip.social.invite", body, state())

      assert {:noreply, next} = deliver("gtd.project.list", "{}", after_gossip)

      assert next.conn == nil
      assert is_list(next.subscriptions)
    end
  end
end
