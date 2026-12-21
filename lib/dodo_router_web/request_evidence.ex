defmodule DodoRouterWeb.RequestEvidence do
  @moduledoc false

  import Ecto.Query
  alias DodoRouter.{Logs.RequestLog, Repo}

  # Only the player needs attempt counts. Keep provider errors and step
  # metadata out of both the timeline payload and the browser.
  def attempts(scope, router_ids, trace) do
    ids = for %{name: "request", id: id, log_id: id} <- trace.events, do: id

    from(l in RequestLog,
      join: r in assoc(l, :router),
      where: r.user_id == ^scope.user.id and l.router_id in ^router_ids,
      where: l.session_id == ^trace.session_id and l.id in ^ids,
      select: {l.id, fragment("jsonb_array_length(?)", l.attempted_steps)}
    )
    |> Repo.all()
    |> Map.new()
  end
end
