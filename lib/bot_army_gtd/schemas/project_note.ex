defmodule BotArmyGtd.Schemas.ProjectNote do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: true}
  @foreign_key_type Ecto.UUID

  schema "project_notes" do
    field(:project_id, Ecto.UUID)
    field(:tenant_id, Ecto.UUID)
    field(:user_id, Ecto.UUID)
    field(:body, :string)
    field(:kind, :string, default: "note")
    field(:source, :string)
    field(:actor, :string)

    timestamps(type: :utc_datetime)
  end

  def changeset(note, attrs) do
    note
    |> cast(attrs, [:project_id, :tenant_id, :user_id, :body, :kind, :source, :actor])
    |> validate_required([:project_id, :tenant_id, :body])
  end
end
