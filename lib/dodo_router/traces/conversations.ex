defmodule DodoRouter.Traces.Conversations do
  @moduledoc "Conversation identity is the exact session ID within one owner's visible routers."
  alias DodoRouter.{Accounts.Scope, Logs.RequestLog, Repo, Routers.Router, Traces.Event}
  import Ecto.Query

  def list(%Scope{user: user}, ids, term, limit, offset) do
    requests =
      from l in RequestLog,
        where: l.router_id in ^ids and not is_nil(l.session_id),
        group_by: [l.router_id, l.session_id],
        select: %{
          router_id: l.router_id,
          session_id: l.session_id,
          at: max(l.inserted_at),
          name: max(l.session_name),
          requests: count(l.id),
          events: 0
        }

    app =
      from e in Event,
        where: e.router_id in ^ids,
        group_by: [e.router_id, e.session_id],
        select: %{
          router_id: e.router_id,
          session_id: e.session_id,
          at: max(e.occurred_at),
          name: type(^nil, :string),
          requests: 0,
          events: count(e.id)
        }

    combined = union_all(requests, ^app)
    search = "%" <> String.replace(term, ["\\", "%", "_"], &("\\" <> &1)) <> "%"

    from(c in subquery(combined),
      join: r in Router,
      on: c.router_id == r.id,
      where: r.user_id == ^user.id,
      group_by: c.session_id,
      having:
        ilike(c.session_id, ^search) or
          fragment(
            "bool_or(? ILIKE ? OR ? ILIKE ? OR ? ILIKE ?)",
            c.name,
            ^search,
            r.slug,
            ^search,
            r.name,
            ^search
          ),
      order_by: [desc: max(c.at), asc: c.session_id],
      limit: ^limit,
      offset: ^offset,
      select: %{
        session_id: c.session_id,
        name: max(c.name),
        last_activity: max(c.at),
        routers: fragment("array_agg(DISTINCT ? ORDER BY ?)", r.slug, r.slug),
        requests: fragment("sum(?)::bigint", c.requests),
        application_events: fragment("sum(?)::bigint", c.events)
      }
    )
    |> Repo.all()
  end
end
