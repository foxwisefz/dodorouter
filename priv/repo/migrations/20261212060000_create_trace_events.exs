defmodule DodoRouter.Repo.Migrations.CreateTraceEvents do
  use Ecto.Migration

  def change do
    create table(:trace_events, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :router_id, references(:routers, type: :binary_id, on_delete: :delete_all), null: false
      add :session_id, :string, null: false
      add :event_id, :string, null: false
      add :name, :string, null: false
      add :occurred_at, :utc_datetime_usec, null: false
      add :span_id, :string
      add :parent_span_id, :string
      add :cause_id, :string
      add :request_id, :string
      add :attributes, :map, null: false, default: %{}
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:trace_events, [:router_id, :session_id, :event_id])
    create index(:trace_events, [:router_id, :session_id, :occurred_at])
  end
end
