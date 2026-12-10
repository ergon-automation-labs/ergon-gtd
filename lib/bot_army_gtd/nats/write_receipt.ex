defmodule BotArmyGtd.NATS.WriteReceipt do
  @moduledoc """
  The reply for `gtd.task.update` and `gtd.task.complete`: the fields the store now
  holds, not the handler saying it worked.

  ## Why this exists

  Both doors answered `Reply.ok(%{})` after calling the handler. The handler returns
  `:ok`, so the reply could not have said anything else — but the caller's next question
  is always "did it stick?", and `{}` does not answer it. Measured 2026-12-10 on gtd
  0.9.22: `.complete` on a task and then `.get` disagreeing was indistinguishable from a
  successful completion, from the caller's side.

  So the receipt is the row read back after the write, over the fields the request asked
  to change:

      %{"applied" => true,
        "artifact" => %{"id" => "...", "fields" => %{"status" => "completed"},
                        "updated_at" => "..."}}

  `matches` travels beside it: whether every field the caller asked for reads back with
  the value it asked for. It is information, not a gate — the handler is allowed to
  transform part of a payload (an expired `active_until`, a normalised status), and a
  transformed field is still applied work. What is **not** allowed is claiming applied
  when the store cannot be read: then the door answers `needs: "read_back"`.
  """

  @doc """
  Build `{:ok, artifact, extra}` from the row the store returns, or
  `{:error, needs, reason}` when the store cannot be read.

  `fields` is the list of field names to read back; `expected` is what the request asked
  those fields to become (empty when the door has no opinion, as in a completion).
  """
  def artifact(decoded_message, fields, expected \\ %{}, store \\ nil) do
    store = store || Application.get_env(:bot_army_gtd, :task_store, BotArmyGtd.TaskStore)
    task_id = get_in(decoded_message, ["payload", "task_id"])
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(decoded_message)

    case store.get(tenant_id, task_id) do
      {:ok, task} when is_map(task) ->
        {:ok, build_artifact(task, task_id, fields), matches(task, expected)}

      {:error, reason} ->
        {:error, "read_back",
         "the write was accepted but the store did not return the row (#{inspect(reason)})"}
    end
  end

  @doc """
  The fields a `gtd.task.update` payload asks the store to hold.

  `task_id` identifies the row rather than describing it, and `confirmed` is the caller's
  answer to a confirmation request — neither is a column. `decompose` and its friends ask
  for a follow-up action, so they are not read back either.
  """
  def update_fields(payload) when is_map(payload) do
    payload
    |> Map.drop([
      "task_id",
      "confirmed",
      "decompose",
      "decompose_model",
      "decompose_chain_id",
      "source",
      "event_id"
    ])
    |> Enum.reject(fn {_field, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp build_artifact(task, task_id, fields) do
    read =
      fields
      |> Enum.map(fn field -> {field, Map.get(task, field)} end)
      |> Enum.reject(fn {_field, value} -> is_nil(value) end)
      |> Map.new()

    %{
      "id" => Map.get(task, "id") || task_id,
      "fields" => read,
      "updated_at" => Map.get(task, "updated_at")
    }
  end

  # Only the fields the caller named *and* asserted are compared: a field it asked to
  # change to nil was dropped from `expected` by `update_fields/1`, and comparing it
  # would report a mismatch for an instruction nobody gave.
  defp matches(_task, expected) when expected == %{}, do: nil

  defp matches(task, expected) do
    mismatched =
      expected
      |> Enum.reject(fn {field, value} -> Map.get(task, field) == value end)
      |> Enum.map(fn {field, value} ->
        %{"field" => field, "asked" => value, "store" => Map.get(task, field)}
      end)

    %{"matches" => mismatched == [], "mismatched" => mismatched}
  end
end
