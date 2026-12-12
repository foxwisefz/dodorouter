defmodule DodoRouter.Traces.Event do
  @moduledoc "One client observation on a conversation clock, scoped to the submitting router."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "trace_events" do
    belongs_to :router, DodoRouter.Routers.Router
    field :session_id, :string
    field :event_id, :string
    field :name, :string
    field :occurred_at, :utc_datetime_usec
    field :span_id, :string
    field :parent_span_id, :string
    field :cause_id, :string
    field :request_id, :string
    field :attributes, :map, default: %{}, redact: true
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
