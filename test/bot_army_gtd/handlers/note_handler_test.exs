defmodule BotArmyGtd.Handlers.NoteHandlerTest do
  use ExUnit.Case
  @moduletag :handlers

  import Mox

  alias BotArmyGtd.Handlers.NoteHandler
  alias BotArmyGtd.Schemas.{ProjectNote, TaskNote}

  setup :verify_on_exit!

  @id "11111111-2222-3333-4444-555555555555"
  @tenant "00000000-0000-0000-0000-000000000001"

  # The note stores are thin by design — a changeset and a query — so the handler tests
  # stand in for them and assert what the handler passes down, not what Postgres does with
  # it. The stores have their own test for the failure shapes.

  defmodule FakeTaskNoteStore do
    alias BotArmyGtd.Schemas.TaskNote

    def append(task_id, tenant_id, attrs) do
      Process.put({:appended, task_id}, attrs)

      {:ok,
       %TaskNote{
         id: Ecto.UUID.generate(),
         task_id: task_id,
         tenant_id: tenant_id,
         body: attrs["body"],
         kind: attrs["kind"] || "note",
         source: attrs["source"],
         actor: attrs["actor"],
         inserted_at: ~N[2026-12-08 12:00:00]
       }}
    end

    def list(task_id, tenant_id, opts) do
      Process.put({:listed, task_id}, opts)

      {:ok,
       [
         %TaskNote{
           id: Ecto.UUID.generate(),
           task_id: task_id,
           tenant_id: tenant_id,
           body: "newest",
           kind: "note",
           inserted_at: ~N[2026-12-08 12:00:00]
         },
         %TaskNote{
           id: Ecto.UUID.generate(),
           task_id: task_id,
           tenant_id: tenant_id,
           body: "older",
           kind: "note",
           inserted_at: ~N[2026-12-01 12:00:00]
         }
       ]}
    end
  end

  defmodule FakeProjectNoteStore do
    alias BotArmyGtd.Schemas.ProjectNote

    def append(project_id, tenant_id, attrs) do
      Process.put({:appended, project_id}, attrs)

      {:ok,
       %ProjectNote{
         id: Ecto.UUID.generate(),
         project_id: project_id,
         tenant_id: tenant_id,
         body: attrs["body"],
         kind: attrs["kind"] || "note",
         inserted_at: ~N[2026-12-08 12:00:00]
       }}
    end

    def list(project_id, tenant_id, opts) do
      Process.put({:listed, project_id}, opts)

      {:ok,
       [
         %ProjectNote{
           id: Ecto.UUID.generate(),
           project_id: project_id,
           tenant_id: tenant_id,
           body: "one"
         }
       ]}
    end
  end

  defp task_opts, do: [note_store: FakeTaskNoteStore, task_store: BotArmyGtd.TaskStoreMock]

  defp project_opts,
    do: [note_store: FakeProjectNoteStore, project_store: BotArmyGtd.ProjectStoreMock]

  defp task_exists do
    expect(BotArmyGtd.TaskStoreMock, :get, fn @tenant, @id ->
      {:ok, %{"id" => @id, "tenant_id" => @tenant}}
    end)
  end

  describe "add/3" do
    test "appends the note and answers with it" do
      task_exists()

      assert {:ok, %{"note" => note}} =
               NoteHandler.add(
                 :task,
                 %{"task_id" => @id, "tenant_id" => @tenant, "body" => "called the plumber"},
                 task_opts()
               )

      assert note["body"] == "called the plumber"
      assert note["task_id"] == @id
      assert note["tenant_id"] == @tenant
      # A note is dated by the row's own timestamp, in the shape the callers parse.
      assert note["inserted_at"] == "2026-12-08T12:00:00Z"

      # Vacuity guard: the assertion above cannot pass on a store that was never called.
      assert Process.get({:appended, @id})["body"] == "called the plumber"
    end

    test "the description is not part of what is written" do
      task_exists()

      assert {:ok, _} =
               NoteHandler.add(
                 :task,
                 %{"task_id" => @id, "tenant_id" => @tenant, "body" => "x"},
                 task_opts()
               )

      # The whole point of a note: the write that appends one cannot rewrite the task.
      refute Map.has_key?(Process.get({:appended, @id}), "description")
    end

    test "kind, source, actor and user_id are passed through when given" do
      task_exists()

      assert {:ok, _} =
               NoteHandler.add(
                 :task,
                 %{
                   "task_id" => @id,
                   "tenant_id" => @tenant,
                   "body" => "moved it",
                   "kind" => "status",
                   "source" => "panel",
                   "actor" => "abby",
                   "user_id" => @tenant
                 },
                 task_opts()
               )

      assert %{"kind" => "status", "source" => "panel", "actor" => "abby"} =
               Process.get({:appended, @id})
    end

    test "a note with no body is refused before anything is written" do
      # No expectation on the store: an unexpected call raises, so this also asserts that a
      # bodiless request costs no lookup.
      assert {:error, message, :invalid_request} =
               NoteHandler.add(:task, %{"task_id" => @id, "tenant_id" => @tenant}, task_opts())

      assert message =~ "body"
    end

    test "an id that is not a uuid is refused with the field named" do
      assert {:error, message, :invalid_request} =
               NoteHandler.add(
                 :task,
                 %{"task_id" => "task-1", "tenant_id" => @tenant, "body" => "x"},
                 task_opts()
               )

      assert message =~ "task_id must be a uuid"
    end

    test "a note on a task this tenant does not own is refused" do
      expect(BotArmyGtd.TaskStoreMock, :get, fn @tenant, @id -> {:error, :not_found} end)

      assert {:error, message, :not_found} =
               NoteHandler.add(
                 :task,
                 %{"task_id" => @id, "tenant_id" => @tenant, "body" => "x"},
                 task_opts()
               )

      assert message =~ "no task"
    end

    test "a standby says so instead of writing a note its own reads cannot see" do
      expect(BotArmyGtd.TaskStoreMock, :get, fn _, _ -> {:error, :not_leader} end)

      assert {:error, message, :not_leader} =
               NoteHandler.add(
                 :task,
                 %{"task_id" => @id, "tenant_id" => @tenant, "body" => "x"},
                 task_opts()
               )

      assert message =~ "standby"
    end

    test "a store failure is a reply, not a raise" do
      task_exists()

      defmodule FailingNoteStore do
        def append(_id, _tenant_id, _attrs), do: {:error, :database_unavailable}
      end

      assert {:error, message, :note_write_failed} =
               NoteHandler.add(
                 :task,
                 %{"task_id" => @id, "tenant_id" => @tenant, "body" => "x"},
                 note_store: FailingNoteStore,
                 task_store: BotArmyGtd.TaskStoreMock
               )

      assert message =~ "database_unavailable"
    end

    test "projects are the same door keyed by project_id" do
      expect(BotArmyGtd.ProjectStoreMock, :get, fn @tenant, @id -> {:ok, %{"id" => @id}} end)

      assert {:ok, %{"note" => note}} =
               NoteHandler.add(
                 :project,
                 %{"project_id" => @id, "tenant_id" => @tenant, "body" => "scope changed"},
                 project_opts()
               )

      assert note["project_id"] == @id
      assert Process.get({:appended, @id})["body"] == "scope changed"
    end
  end

  describe "list/3" do
    test "answers newest first with a count" do
      assert {:ok, %{"notes" => [newest, older], "count" => 2}} =
               NoteHandler.list(:task, %{"task_id" => @id, "tenant_id" => @tenant}, task_opts())

      assert newest["body"] == "newest"
      assert older["body"] == "older"
      assert newest["task_id"] == @id
    end

    test "a task with no notes is an empty list, not an error" do
      defmodule EmptyNoteStore do
        def list(_id, _tenant_id, _opts), do: {:ok, []}
      end

      assert {:ok, %{"notes" => [], "count" => 0}} =
               NoteHandler.list(
                 :task,
                 %{"task_id" => @id, "tenant_id" => @tenant},
                 note_store: EmptyNoteStore
               )
    end

    test "the limit is capped so one caller cannot ask for the whole table" do
      assert {:ok, _} =
               NoteHandler.list(
                 :task,
                 %{"task_id" => @id, "tenant_id" => @tenant, "limit" => 10_000},
                 task_opts()
               )

      assert Process.get({:listed, @id})[:limit] == 200
    end

    test "a database that cannot answer is a reply" do
      defmodule UnreadableNoteStore do
        def list(_id, _tenant_id, _opts), do: {:error, :database_unavailable}
      end

      assert {:error, message, :note_read_failed} =
               NoteHandler.list(
                 :task,
                 %{"task_id" => @id, "tenant_id" => @tenant},
                 note_store: UnreadableNoteStore
               )

      assert message =~ "database_unavailable"
    end
  end

  describe "the doors are advertised" do
    test "every note door is in the list the leader serves" do
      subjects = BotArmyGtd.NATS.Consumer.served_subjects(true)

      # A door that is answered but never advertised is one the registry cannot route to.
      assert length(subjects) > 20

      for subject <- [
            "gtd.task.note.add",
            "gtd.task.note.list",
            "gtd.project.note.add",
            "gtd.project.note.list"
          ] do
        assert subject in subjects
      end
    end
  end
end
