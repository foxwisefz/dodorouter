defmodule DodoRouter.WorkspaceActivity do
  @moduledoc "Resolve legacy links and search application captures."
  import Ecto.Query
  alias DodoRouter.{Repo, Accounts.Scope, Routers.Router, Logs.RequestLog, Recordings.Recording}

  def lookup(%Scope{user: user}, :sessions, id) do
    from(l in RequestLog,
      join: r in Router,
      on: l.router_id == r.id,
      where: r.user_id == ^user.id and l.session_id == ^id,
      distinct: true,
      limit: 2,
      select: %{router_id: r.id, id: l.session_id}
    )
    |> Repo.all()
  end

  def lookup(%Scope{user: user}, :recordings, id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        from(c in Recording,
          join: r in Router,
          on: c.router_id == r.id,
          where: r.user_id == ^user.id and c.id == ^uuid,
          select: %{router_id: r.id, id: c.id}
        )
        |> Repo.all()

      :error ->
        []
    end
  end

  def captures(%Scope{user: user}, ids, q, page) do
    term = "%" <> String.replace(q, ["\\", "%", "_"], &("\\" <> &1)) <> "%"

    query(:recordings, user.id, term)
    |> where([c], c.router_id in ^ids)
    |> limit(31)
    |> offset(^((page - 1) * 30))
    |> Repo.all()
  end

  defp query(:recordings, user_id, term) do
    from c in Recording,
      join: r in Router,
      on: c.router_id == r.id,
      where:
        r.user_id == ^user_id and
          (ilike(c.name, ^term) or ilike(r.name, ^term) or ilike(fragment("?::text", c.id), ^term)),
      order_by: [desc: c.started_at, asc: c.id],
      select: %{
        id: c.id,
        router_id: r.id,
        router: r.name,
        name: c.name,
        at: c.started_at,
        status: c.status
      }
  end
end
