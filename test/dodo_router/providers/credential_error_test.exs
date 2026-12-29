defmodule DodoRouter.Providers.CredentialErrorTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias DodoRouter.Providers.CredentialError

  test "an expired storage token is distinct from failed ChatGPT authorization and never echoes the body" do
    reason =
      {:secret_storage_failed, {:http_error, 403, %{"message" => "jwt expired private-fixture"}}}

    log =
      capture_log(fn ->
        message = CredentialError.report(reason)
        assert message =~ "storage token expired"
        refute message =~ "private-fixture"
      end)

    assert log =~ "stage=storage"
    assert log =~ "status=403"
    assert log =~ "reason=expired"
    refute log =~ "private-fixture"
  end

  test "a denied write and a unique label conflict get different guidance" do
    log =
      capture_log(fn ->
        assert CredentialError.report(
                 {:secret_storage_failed, {:http_error, 403, %{"message" => "access denied"}}}
               ) =~ "denied"

        changeset = %Ecto.Changeset{
          errors: [
            user_id:
              {"duplicate",
               [
                 constraint: :unique,
                 constraint_name: "provider_keys_user_id_provider_label_index"
               ]}
          ]
        }

        assert CredentialError.report(changeset) =~ "label"
      end)

    assert log =~ "reason=denied"
    assert log =~ "stage=database"
  end
end
