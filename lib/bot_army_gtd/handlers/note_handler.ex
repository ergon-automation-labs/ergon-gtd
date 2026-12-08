defmodule BotArmyGtd.Handlers.NoteHandler do
  @moduledoc """
  Notes on a task or a project: appended, dated, and never a rewrite of the description.

  ## Why a note is a row and not a paragraph

  `gtd.task.update` replaces the description, so adding a status line used to mean
  re-sending the whole text — and one careless write was one paragraph short. A note is a
  row keyed by `task_id` (or `project_id`), written beside the update that caused it, so the
  description is byte-identical before and after.

  Internal writers (`TaskHandler`'s backlog demotion, `TaskLifecycle`) use the stores
  directly. This module is the door: the same rows, for callers outside the bot.

  ## The subjects

    * `gtd.task.note.add` — `{"task_id", "body", "kind"?, "actor"?, "source"?, "user_id"?}`
    * `gtd.task.note.list` — `{"task_id", "limit"?}`
    * `gtd.project.note.add` — the same, keyed by `project_id`
    * `gtd.project.note.list`

  `tenant_id` is optional on all four; the consumer fills in the configured default. An
  add answers `{"note": {...}}`, a list answers `{"notes": [...], "count": n}` newest first.

  ## Failures are replies, not crashes

  A note is bookkeeping. A body that is missing, a tenant that owns no such task, a node on
  standby, a database that cannot answer — each is an error reply with a code. None of them
  raises inside the consumer, where an exception would take down the subscription.

  ## A third subject

  Tasks and projects have separate tables because each has its own index and its own
  tenant, which is also why there are two stores. A third subject is a table, a schema, a
  store, and one clause in each of `note_store/2` and `subject_store/3` — not a
  polymorphic column.
  """

  alias BotArmyGtd.{ProjectNoteStore, ProjectStore, TaskNoteStore, TaskStore}

  @subjects [:task, :project]
  @default_limit 50
  @max_limit 200

  def subjects, do: @subjects

  @doc """
  Append a note to one task or project.

  Answers `{:ok, %{"note" => note}}` or `{:error, message, code}`.
  """
  def add(subject, params, opts \\ []) when subject in @subjects do
    with {:ok, subject_id, tenant_id} <- identity(subject, params),
         :ok <- validate_body(params["body"]),
         :ok <- subject_exists(subject, tenant_id, subject_id, opts),
         {:ok, note} <-
           note_store(subject, opts).append(subject_id, tenant_id, attrs(params)) do
      {:ok, %{"note" => serialize(subject, note)}}
    else
      {:error, message, code} -> {:error, message, code}
      {:error, %Ecto.Changeset{} = changeset} -> {:error, explain(changeset), :invalid_request}
      {:error, reason} -> {:error, "note was not saved: #{inspect(reason)}", :note_write_failed}
    end
  end

  @doc """
  Read the notes on one task or project, newest first.

  Answers `{:ok, %{"notes" => notes, "count" => n}}` or `{:error, message, code}`. A subject
  with no notes is an empty list, not an error — the task need not exist to be asked about.
  """
  def list(subject, params, opts \\ []) when subject in @subjects do
    with {:ok, subject_id, tenant_id} <- identity(subject, params),
         {:ok, notes} <-
           note_store(subject, opts).list(subject_id, tenant_id, limit: limit(params)) do
      {:ok, %{"notes" => Enum.map(notes, &serialize(subject, &1)), "count" => length(notes)}}
    else
      {:error, message, code} ->
        {:error, message, code}

      {:error, reason} ->
        {:error, "notes could not be read: #{inspect(reason)}", :note_read_failed}
    end
  end

  # The id names the row the note hangs on, and both ids are uuids because the columns are.
  defp identity(subject, params) do
    with {:ok, subject_id} <- uuid(params[subject_key(subject)], subject_key(subject)),
         {:ok, tenant_id} <- uuid(params["tenant_id"], "tenant_id") do
      {:ok, subject_id, tenant_id}
    end
  end

  defp uuid(value, field) when is_binary(value) and value != "" do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, "#{field} must be a uuid, got #{inspect(value)}", :invalid_request}
    end
  end

  defp uuid(_value, field), do: {:error, "#{field} is required", :invalid_request}

  # A note on a task that no one can see is an orphan nobody will find again, so the id has
  # to name a row this tenant owns. `TaskStore` is leader-gated: a standby answering this
  # door says so instead of writing a note its own reads cannot see.
  defp subject_exists(subject, tenant_id, subject_id, opts) do
    case subject_store(subject, opts).get(tenant_id, subject_id) do
      {:ok, _subject} ->
        :ok

      {:error, :not_found} ->
        {:error, "no #{subject} #{subject_id} for that tenant", :not_found}

      {:error, :not_leader} ->
        {:error, "this node is on standby; notes are written by the leader", :not_leader}

      {:error, reason} ->
        {:error, "#{subject} lookup failed: #{inspect(reason)}", :lookup_failed}
    end
  end

  # Checked here as well as in the changeset: a bodiless request must not cost a store
  # lookup, and the error has to name the field rather than arriving as a changeset dump.
  defp validate_body(body) when is_binary(body) do
    if String.trim(body) == "" do
      {:error, "body is required", :invalid_request}
    else
      :ok
    end
  end

  defp validate_body(_body), do: {:error, "body is required", :invalid_request}

  defp attrs(params) do
    %{
      "body" => params["body"],
      "kind" => params["kind"] || "note",
      "source" => params["source"] || "gtd_bot",
      "actor" => params["actor"],
      "user_id" => params["user_id"]
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp limit(params) do
    case params["limit"] do
      nil -> @default_limit
      n when is_integer(n) and n > 0 -> min(n, @max_limit)
      _ -> @default_limit
    end
  end

  defp serialize(subject, note) do
    %{
      "id" => note.id,
      "kind" => note.kind,
      "body" => note.body,
      "source" => note.source,
      "actor" => note.actor,
      "user_id" => note.user_id,
      "tenant_id" => note.tenant_id,
      "inserted_at" => iso(note.inserted_at)
    }
    |> Map.put(subject_key(subject), Map.get(note, subject_atom(subject)))
  end

  defp iso(%DateTime{} = at), do: DateTime.to_iso8601(at)

  defp iso(%NaiveDateTime{} = at),
    do: at |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_iso8601()

  defp iso(other), do: other

  defp explain(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, _opts} -> message end)
    |> Enum.map_join("; ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)
  end

  defp subject_key(:task), do: "task_id"
  defp subject_key(:project), do: "project_id"

  defp subject_atom(:task), do: :task_id
  defp subject_atom(:project), do: :project_id

  defp note_store(:task, opts), do: Keyword.get(opts, :note_store, TaskNoteStore)
  defp note_store(:project, opts), do: Keyword.get(opts, :note_store, ProjectNoteStore)

  defp subject_store(:task, opts),
    do:
      Keyword.get(opts, :task_store) || Application.get_env(:bot_army_gtd, :task_store, TaskStore)

  defp subject_store(:project, opts),
    do:
      Keyword.get(opts, :project_store) ||
        Application.get_env(:bot_army_gtd, :project_store, ProjectStore)
end
