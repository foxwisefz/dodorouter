defmodule DodoRouter.Logs.VoiceClip do
  @moduledoc "Private Gemini Live audio. Load only after dashboard or MCP authorization."
  use Ecto.Schema
  import Ecto.Query
  alias DodoRouter.{Accounts.Scope, Logs.RequestLog, Repo, Routers.Router}

  @primary_key false
  schema "gemini_voice_clips" do
    field :log_id, :binary_id, primary_key: true
    field :side, :string, primary_key: true
    field :started_at_ms, :integer
    field :duration_ms, :integer
    field :wav, :binary, redact: true
  end

  def get(%Scope{user: user}, id, side) when side in ["input", "output"] do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        from(c in __MODULE__,
          join: l in RequestLog,
          on: l.id == c.log_id,
          join: r in Router,
          on: r.id == l.router_id,
          where: c.log_id == ^uuid and c.side == ^side and r.user_id == ^user.id,
          select: c.wav
        )
        |> Repo.one()

      :error ->
        nil
    end
  end

  def get(_, _, _), do: nil
end
