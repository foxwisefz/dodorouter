defmodule DodoRouter.Proxy.VoiceDiagnosticsTest do
  use ExUnit.Case, async: true

  alias DodoRouter.Proxy.VoiceDiagnostics, as: Diagnostics

  test "distinguishes connection, upgrade and upstream denial without guessing an HTTP status" do
    assert Diagnostics.connection(:unavailable) == %{
             "stage" => "connect",
             "reason" => "connection_failed"
           }

    assert Diagnostics.connection(:upgrade_failed) == %{
             "stage" => "upgrade",
             "reason" => "upgrade_failed"
           }

    assert Diagnostics.connection({:http, 429}) == %{
             "stage" => "upgrade",
             "reason" => "http_rejected",
             "http_status" => 429
           }
  end

  test "metadata only exposes known codes and bounded statuses, including nested errors" do
    event = %{
      "type" => "response.event",
      "event" => %{
        "type" => "response.failed",
        "response" => %{"error" => %{"code" => "model_not_found", "message" => "private"}}
      }
    }

    assert Diagnostics.event("active_session", event) ==
             %{
               "stage" => "active_session",
               "reason" => "delegation_failed",
               "provider_code" => "model_not_found"
             }

    failure = %{
      "stage" => "provider_ack",
      "reason" => "provider_error",
      "provider_code" => "private",
      "message" => "private",
      "http_status" => 999,
      "close_code" => "private"
    }

    summary =
      Diagnostics.summary(%{
        call_type: "realtime",
        attempted_steps: [%{"voice_failure" => failure}, %{"status" => "success"}]
      })

    assert summary == %{
             outcome: nil,
             usage: nil,
             failures: [
               %{"attempt" => 1, "stage" => "provider_ack", "reason" => "provider_error"}
             ]
           }
  end
end
