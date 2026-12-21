defmodule DodoRouterWeb.Plugs.ApiAuth do
  @moduledoc """
  Authenticates API requests via Bearer token.

  Extracts the API key from the Authorization header and looks up the router.
  Sets `conn.assigns.current_router` on success.
  """

  import Plug.Conn
  alias DodoRouter.Billing
  alias DodoRouter.Routers

  def init(opts), do: opts

  def call(conn, _opts) do
    with {:ok, api_key} <- extract_bearer_token(conn),
         %{} = router <- get_router(conn, api_key) do
      if Billing.subscribed?(router.user) do
        conn
        |> put_private(:dodo_credential_fingerprint, :crypto.hash(:sha256, api_key))
        |> delete_req_header("authorization")
        |> delete_req_header("x-api-key")
        |> consume_route()
        |> assign(:current_router, router)
      else
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(
          402,
          Jason.encode!(%{
            error: %{
              message:
                "An active subscription is required to use this router. " <>
                  "Visit your DodoRouter billing page to subscribe.",
              type: "billing_error",
              code: "payment_required"
            }
          })
        )
        |> halt()
      end
    else
      _ ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(
          401,
          Jason.encode!(%{error: %{message: "Invalid API key", type: "authentication_error"}})
        )
        |> halt()
    end
  end

  # The exact length keeps all existing sk-dodo- route keys working.
  defp get_router(
         %{path_params: %{"application_id" => id}} = conn,
         <<"sk-dodo-app-", _::binary-size(43)>> = key
       ) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         [slug] <- get_req_header(conn, "x-dodo-route") do
      DodoRouter.Applications.Keys.authenticate(uuid, slug, key)
    else
      _ -> nil
    end
  end

  # The header selects a member, never a substitute for the key's router.
  defp get_router(%{path_params: %{"application_id" => id}} = conn, api_key) do
    with {:ok, application_id} <- Ecto.UUID.cast(id),
         [slug] <- get_req_header(conn, "x-dodo-route"),
         %{slug: ^slug} = router <- Routers.get_router_by_api_key(api_key),
         scope = DodoRouter.Accounts.Scope.for_user(router.user),
         apps = DodoRouter.Applications.memberships(scope, [router.id]),
         true <- Enum.any?(Map.get(apps, router.id, []), &(&1.id == application_id)) do
      router
    else
      _ -> nil
    end
  end

  # Dedicated SDK URLs select a route by path. Only the key identifies the application.
  defp get_router(
         %{path_params: %{"router_slug" => slug}} = conn,
         <<"sk-dodo-app-", _::binary-size(43)>> = key
       ) do
    if get_req_header(conn, "x-dodo-route") in [[], [slug]] do
      DodoRouter.Applications.Keys.authenticate(:from_key, slug, key)
    end
  end

  # For new /r/:router_slug/v1 endpoints, verify slug matches API key
  defp get_router(%{path_params: %{"router_slug" => slug}} = _conn, api_key) do
    case Routers.get_router_by_api_key(api_key) do
      %{slug: ^slug} = router -> router
      _ -> nil
    end
  end

  # For legacy /v1 endpoints, just look up by API key
  defp get_router(_conn, api_key) do
    Routers.get_router_by_api_key(api_key)
  end

  # Keep the control header and Phoenix's synthetic path parameter out of
  # client headers and merged params used by provider adapters.
  defp consume_route(%{path_params: %{"application_id" => _}} = conn) do
    %{conn | params: Map.delete(conn.params, "application_id")}
    |> delete_req_header("x-dodo-route")
  end

  defp consume_route(conn), do: delete_req_header(conn, "x-dodo-route")

  # Bind request controls to the same credential selected by this plug.
  def credential_fingerprint(conn), do: Map.fetch!(conn.private, :dodo_credential_fingerprint)

  defp extract_bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] ->
        {:ok, String.trim(token)}

      _ ->
        case get_req_header(conn, "x-api-key") do
          [key] when is_binary(key) and byte_size(key) > 0 -> {:ok, String.trim(key)}
          _ -> :error
        end
    end
  end
end
