defmodule BotArmyGtd.Repo.Migrations.CreateTaskAndProjectNotes do
  use Ecto.Migration

  def change do
    create_if_not_exists table(:task_notes, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:task_id, :binary_id, null: false)
      add(:tenant_id, :binary_id, null: false)
      add(:user_id, :binary_id)
      add(:body, :text, null: false)
      add(:kind, :string, null: false, default: "note")
      add(:source, :string)
      add(:actor, :string)

      timestamps(type: :utc_datetime)
    end

    create_if_not_exists(index(:task_notes, [:task_id]))
    create_if_not_exists(index(:task_notes, [:tenant_id, :task_id]))
    create_if_not_exists(index(:task_notes, [:inserted_at]))

    create_if_not_exists table(:project_notes, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:project_id, :binary_id, null: false)
      add(:tenant_id, :binary_id, null: false)
      add(:user_id, :binary_id)
      add(:body, :text, null: false)
      add(:kind, :string, null: false, default: "note")
      add(:source, :string)
      add(:actor, :string)

      timestamps(type: :utc_datetime)
    end

    create_if_not_exists(index(:project_notes, [:project_id]))
    create_if_not_exists(index(:project_notes, [:tenant_id, :project_id]))
    create_if_not_exists(index(:project_notes, [:inserted_at]))
  end
end
