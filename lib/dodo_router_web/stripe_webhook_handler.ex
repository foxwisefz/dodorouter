defmodule DodoRouterWeb.StripeWebhookHandler do
  @moduledoc """
  Verifies Stripe deliveries before Plug.Parsers consumes the raw body.

  Stripe's generated subscription struct drops the top-level period end
  sent by older webhook versions. Read the verified map to retain both formats.
  """

  @behaviour Plug

  import Plug.Conn
  require Logger
  alias DodoRouter.Billing

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{method: "POST", path_info: ["webhooks", "stripe"]} = conn, _) do
    with secret when is_binary(secret) and secret != "" <- Billing.webhook_secret(),
         [signature] <- get_req_header(conn, "stripe-signature"),
         {:ok, payload, conn} <- read_body(conn) do
      case Stripe.Webhook.construct_event(payload, signature, secret, response_as: :map) do
        {:ok, %{"object" => "event", "type" => type, "data" => %{"object" => object}}}
        when is_binary(type) and is_map(object) ->
          :telemetry.span([:stripe, :webhook], %{event: type, handler_status: nil}, fn ->
            if Billing.enabled?(), do: apply_event(type, object)
            {:ok, %{event: type, handler_status: :ok}}
          end)

          halt(send_resp(conn, 200, "Webhook received."))

        _ ->
          reject(conn)
      end
    else
      {:more, _, conn} -> reject(conn)
      _ -> reject(conn)
    end
  end

  def call(%{path_info: ["webhooks", "stripe"]} = conn, _), do: reject(conn)
  def call(conn, _), do: conn

  defp reject(conn), do: halt(send_resp(conn, 400, "Bad request."))

  defp apply_event("checkout.session.completed", session) do
    Billing.handle_checkout_completed(%{
      client_reference_id: session["client_reference_id"],
      customer: session["customer"],
      subscription: session["subscription"]
    })
    |> acknowledge()
  end

  defp apply_event(
         "customer.subscription." <> _,
         %{"id" => id, "customer" => customer, "status" => status} = subscription
       )
       when not is_nil(customer) do
    Billing.sync_subscription(%{
      id: id,
      customer: customer,
      status: status,
      metadata: subscription["metadata"],
      current_period_end: subscription["current_period_end"],
      items: subscription["items"]
    })
    |> acknowledge()
  end

  defp apply_event(_, _), do: :ok

  defp acknowledge({:ok, _}), do: :ok

  # A retry won't link an unknown account.
  defp acknowledge({:error, reason}) do
    Logger.warning("stripe event not applied: #{inspect(reason)}")
  end
end
