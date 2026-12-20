defmodule DodoRouterWeb.EvalLive.Context do
  @moduledoc false
  use DodoRouterWeb, :verified_routes
  alias DodoRouter.Applications

  # A router can be shared across applications. Only carry a selection
  # through the review when the source router belongs to that application.
  def params(scope, router_id, %{"application_id" => app_id}) when is_binary(app_id) do
    scope
    |> Applications.memberships([router_id])
    |> Map.get(router_id, [])
    |> Enum.find(&(&1.id == app_id))
    |> Applications.params()
  end

  def params(_, _, _), do: %{}

  def history(%{"application_id" => id}), do: ~p"/applications/#{id}/experiments"
  def history(_), do: ~p"/experiments"

  def capture(recording, app) do
    ~p"/logs?#{[router_id: recording.router_id, recording_id: recording.id] ++ Map.to_list(app)}"
  end

  def from_request_list(path) do
    case is_binary(path) && URI.new(path) do
      {:ok, %URI{scheme: nil, authority: nil, path: "/logs", query: query}}
      when is_binary(query) ->
        URI.decode_query(query)

      _ ->
        %{}
    end
  end

  def source(log, app, return_to) do
    params = from_request_list(return_to)

    if params["review"] == "automated" and params["application_id"] == app["application_id"] do
      return_to
    else
      ~p"/logs/#{log.id}?#{app}"
    end
  end
end
