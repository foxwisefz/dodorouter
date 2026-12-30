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

  test "absent, unlisted and explicit codes stay distinct with the same error type" do
    base = %{"type" => "invalid_request_error", "param" => "session.audio.output.voice"}

    for {fields, state} <- [
          {%{}, "absent"},
          {%{"code" => nil}, "absent"},
          {%{"code" => "private"}, "unlisted"},
          {%{"code" => "invalid_request_error"}, "reported"}
        ] do
      error = Map.merge(base, fields)
      result = Diagnostics.event("provider_ack", %{"type" => "error", "error" => error})
      assert result["provider_type"] == "invalid_request_error"
      assert result["provider_param"] == "session.audio.output.voice"
      assert result["provider_code_state"] == state
      assert Map.has_key?(result, "provider_code") == (state == "reported")
      refute inspect(result) =~ "private"
    end
  end

  test "accepts only exact protocol paths, never a value, schema key or message" do
    for path <- ~w(session.model session.instructions session.store session.delegation.type
                  session.audio.format.type session.audio.format.rate audio.output.voice
                  session.delegation.responses.model) do
      assert %{"provider_param" => ^path} =
               Diagnostics.event("provider_ack", %{"error" => %{"param" => path}})
    end

    for path <- [
          "session.audio.output.voice.private",
          "session.tools[0].parameters.private",
          "session.model\n",
          "session.model=private",
          "session.private",
          ["model"],
          123,
          String.duplicate("a", 10_000)
        ] do
      error = %{
        "code" => "private",
        "status" => 999,
        "type" => "private",
        "param" => path,
        "message" => "Rejected session.model"
      }

      failure = Diagnostics.event("provider_ack", %{"error" => error})

      assert failure == %{
               "stage" => "provider_ack",
               "reason" => "provider_error",
               "provider_code_state" => "unlisted"
             }
    end
  end

  test "older ambiguous codes keep their value but identify their unknown origin" do
    failure = %{
      "stage" => "provider_ack",
      "reason" => "provider_error",
      "provider_code" => "invalid_request_error"
    }

    assert %{
             failures: [
               %{"provider_code_state" => "legacy", "provider_code" => "invalid_request_error"}
             ]
           } =
             Diagnostics.summary(%{
               call_type: "realtime",
               attempted_steps: [%{"voice_failure" => failure}]
             })
  end

  test "metadata only exposes known codes and bounded statuses, including nested errors" do
    event = %{
      "type" => "response.event",
      "event" => %{
        "type" => "response.failed",
        "response" => %{
          "error" => %{
            "code" => "model_not_found",
            "message" => "private",
            "param" => "model",
            "type" => "invalid_request_error",
            "status" => 404
          }
        }
      }
    }

    assert Diagnostics.event("active_session", event) ==
             %{
               "stage" => "active_session",
               "reason" => "delegation_failed",
               "provider_code" => "model_not_found",
               "provider_code_state" => "reported",
               "provider_type" => "invalid_request_error",
               "provider_status" => 404,
               "provider_param" => "model"
             }

    failure = %{
      "stage" => "provider_ack",
      "reason" => "provider_error",
      "provider_code" => "private",
      "provider_code_state" => "private",
      "provider_param" => "session.private",
      "provider_type" => "private",
      "provider_status" => "private",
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
