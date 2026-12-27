defmodule BotArmyGtd.Handlers.ClaudeHandler do
  @moduledoc """
  Handles Claude-specific task automation.

  This handler processes events from Claude Code to enable automated task
  generation and completion based on successful operations.

  ## Features

  - Auto task generation from Claude task requests
  - Auto task completion on successful operations
  - Context-aware task association with parent tasks

  ## Events

  - `claude.task.create` - Create a task from Claude's request
  - `claude.operation.success` - Auto-complete a task on successful operation
  """

  require Logger
  alias BotArmyLibraryCore.Tenant
  alias BotArmyGtd.{EventBuilder, NATS.Publisher, TaskStore}

  defp task_store do
    Application.get_env(:bot_army_gtd, :task_store, BotArmyGtd.TaskStore)
  end

  @doc """
  Handle Claude task creation request.

  Creates a task from Claude's request with auto-generated metadata.
  Publishes gtd.task.created on success.

  Returns `:ok` if successful.
  """
  def handle_task_create(message) do
    event_id = message["event_id"]
    payload = message["payload"]
    %{tenant_id: tenant_id, user_id: user_id} = Tenant.extract_context(message)

    case validate_create_payload(payload) do
      :ok ->
        process_create(payload, event_id, tenant_id, user_id)

      {:error, reason} ->
        Logger.warning("Invalid Claude task create payload: #{inspect(reason)}")
        publish_error(event_id, reason, "Invalid task request", tenant_id, user_id)
    end
  end

  @doc """
  Handle Claude operation success event.

  Auto-completes the associated task when Claude reports a successful operation.
  The task_id is extracted from the payload and the task is marked as completed.

  Returns `:ok` if successful.
  """
  def handle_operation_success(message) do
    event_id = message["event_id"]
    payload = message["payload"]
    %{tenant_id: tenant_id, user_id: user_id} = Tenant.extract_context(message)

    case validate_operation_success_payload(payload) do
      :ok ->
        process_operation_success(payload, event_id, tenant_id, user_id)

      {:error, reason} ->
        Logger.warning("Invalid Claude operation success payload: #{inspect(reason)}")
        publish_error(event_id, reason, "Invalid operation success event", tenant_id, user_id)
    end
  end

  # Private validation

  defp validate_create_payload(payload) when is_map(payload) do
    require_field(payload, "title")
  end

  defp validate_create_payload(_), do: {:error, :invalid_payload}

  defp validate_operation_success_payload(payload) when is_map(payload) do
    require_field(payload, "task_id")
    |> then(fn
      :ok -> require_field(payload, "operation")
      err -> err
    end)
  end

  defp validate_operation_success_payload(_), do: {:error, :invalid_payload}

  defp require_field(payload, field) do
    case payload do
      %{^field => value} when value not in [nil, ""] -> :ok
      _ -> {:error, {:missing_field, field}}
    end
  end

  # Private processing

  defp process_create(payload, event_id, tenant_id, user_id) do
    title = payload["title"]
    description = payload["description"]
    project_id = payload["project_id"]
    parent_task_id = payload["parent_task_id"]
    labels = payload["labels"] || []

    case find_existing_auto_task(tenant_id, title) do
      {:ok, existing_task} ->
        source_metadata =
          existing_task
          |> Map.get("source_metadata", %{})
          |> Map.put("triggered_by_event_id", event_id)
          |> Map.put("auto_generated", true)

        {refreshed_description, count} =
          apply_recurrence(
            existing_task["description"],
            description,
            DateTime.utc_now() |> DateTime.to_iso8601()
          )

        update_payload = %{
          "source_metadata" => source_metadata,
          "labels" => labels,
          "description" => refreshed_description
        }

        case task_store().update(existing_task["id"], update_payload) do
          {:ok, updated_task} ->
            Logger.info(
              "Claude task reused: task_id=#{updated_task["id"]}, event_id=#{event_id}, n=#{count}, auto_generated=true"
            )

            publish_event("gtd.task.updated", updated_task, event_id, tenant_id, user_id)
            :ok

          {:error, reason} ->
            Logger.error("Failed to update existing Claude task: #{inspect(reason)}")
            publish_error(event_id, reason, "Failed to update existing task", tenant_id, user_id)
            {:error, reason}
        end

      :not_found ->
        # Create task with Claude context
        case task_store().create(%{
               "tenant_id" => tenant_id,
               "user_id" => user_id,
               "title" => title,
               "description" => description,
               "project_id" => project_id,
               "status" => "active",
               "priority" => "normal",
               "labels" => labels,
               "source" => "claude",
               "source_metadata" => %{
                 "triggered_by_event_id" => event_id,
                 "auto_generated" => true
               },
               "parent_task_id" => parent_task_id
             }) do
          {:ok, task} ->
            Logger.info(
              "Claude task created: task_id=#{task["id"]}, event_id=#{event_id}, auto_generated=true"
            )

            publish_event("gtd.task.created", task, event_id, tenant_id, user_id)
            :ok

          {:error, reason} ->
            Logger.error("Failed to create Claude task: #{inspect(reason)}")
            publish_error(event_id, reason, "Failed to create task", tenant_id, user_id)
            {:error, reason}
        end
    end
  end

  defp find_existing_auto_task(tenant_id, title) do
    filters = %{"status" => ["active", "inbox", "pending", "claimed"]}

    case task_store().list(tenant_id, filters) do
      {:ok, tasks} ->
        case Enum.find(tasks, &matches_claude_task?(&1, title)) do
          nil -> :not_found
          match -> {:ok, match}
        end

      {:error, _reason} ->
        :not_found
    end
  end

  # The title is the monitor's own label for a condition, and the description is
  # the payload it found this run. Matching on the whole description meant a
  # monitor whose finding changes every run — a new timestamp, a different item —
  # created a sibling row on every run: 37 open rows sharing one title were
  # measured on 2026-12-27, each differing only by the timestamps inside it.
  #
  # Digits are payload too, not identity. The same monitor emits "There are 3 GTD
  # inbox items older than 24 hours" and "There are 4 …", so a title match alone
  # still forked a new row whenever the count moved — 104 rows carrying "3"
  # existed beside one row each for 4, 5, 6, 7, 9 and 10. The key collapses digits
  # so one condition stays one row.
  #
  # Both rules are scoped to auto-generated Claude rows, so a task a person wrote
  # is never merged into a monitor's row, whatever it is called.
  defp matches_claude_task?(task, title) do
    task["source"] == "claude" and
      (task["source_metadata"] || %{})["auto_generated"] == true and
      task_key(task["title"]) == task_key(title)
  end

  defp task_key(title) do
    title |> to_string() |> String.replace(~r/\d+/, "N") |> String.trim()
  end

  # Shared format with the SRE incident coordinator, under a separate marker so a
  # GTD reader never mistakes a monitor sighting for a log incident. `n` counts
  # sightings including the run that created the row.
  #
  # Unlike an incident, where the body describes the class and stays put, a
  # monitor's body *is* the finding: it names the items that match right now. So
  # the block moves to the top and the body is replaced, not preserved — a row
  # that kept its first payload would show 2026-11-16 forever while the condition
  # it reports changed underneath it.
  @recurrence_marker "<!-- gtd:recurrence"

  defp apply_recurrence(existing_description, fresh_description, at) do
    {previous, _stale_body} = strip_recurrence(existing_description || "")
    count = previous + 1
    {"#{@recurrence_marker} n=#{count} last=#{at} -->\n\n" <> (fresh_description || ""), count}
  end

  defp strip_recurrence(description) do
    trimmed = String.trim_leading(description)

    with true <- String.starts_with?(trimmed, @recurrence_marker),
         [_head, rest] <- String.split(trimmed, "-->", parts: 2),
         [_, digits] <- Regex.run(~r/n=(\d+)/, trimmed) do
      {String.to_integer(digits), String.trim_leading(rest)}
    else
      _ -> {1, trimmed}
    end
  end

  defp process_operation_success(payload, event_id, tenant_id, user_id) do
    task_id = payload["task_id"]
    operation = payload["operation"]
    result = payload["result"] || %{}

    case task_store().update(task_id, %{
           "status" => "completed",
           "result" => %{
             "operation" => operation,
             "success" => true,
             "output" => result
           }
         }) do
      {:ok, task} ->
        Logger.info(
          "Claude operation completed: task_id=#{task_id}, operation=#{operation}, event_id=#{event_id}"
        )

        # Publish completion event (task identity flattened to the root for RPG
        # progression: root task_id is what completes the linked quest)
        event_data =
          EventBuilder.build_task_event(
            "gtd.task.completed",
            task,
            %{"triggered_by_event_id" => event_id, "auto_completed" => true},
            tenant_id: tenant_id,
            user_id: user_id,
            triggered_by: "claude"
          )

        case Publisher.publish(event_data) do
          {:ok, _subject} ->
            Logger.debug("Published task.completed event for Claude auto-completion")

          {:error, reason} ->
            Logger.error("Failed to publish completion event: #{inspect(reason)}")
        end

        :ok

      {:error, reason} ->
        Logger.error("Failed to complete Claude task #{task_id}: #{inspect(reason)}")
        publish_error(event_id, reason, "Failed to complete task", tenant_id, user_id)
        {:error, reason}
    end
  end

  # Private publishing

  defp publish_event(event_type, task, event_id, tenant_id, user_id) do
    event_data =
      EventBuilder.build_task_event(
        event_type,
        task,
        %{"triggered_by_event_id" => event_id, "auto_generated" => true},
        tenant_id: tenant_id,
        user_id: user_id,
        triggered_by: "claude"
      )

    case Publisher.publish(event_data) do
      {:ok, _subject} -> Logger.debug("Published task event from Claude handler")
      {:error, reason} -> Logger.error("Failed to publish task event: #{inspect(reason)}")
    end
  end

  defp publish_error(event_id, reason, message, tenant_id, user_id) do
    event_data =
      EventBuilder.build_error(event_id, reason, message,
        tenant_id: tenant_id,
        user_id: user_id,
        triggered_by: "claude"
      )

    case Publisher.publish(event_data) do
      {:ok, _subject} -> Logger.debug("Published error event from Claude handler")
      {:error, err} -> Logger.error("Failed to publish error: #{inspect(err)}")
    end
  end
end
