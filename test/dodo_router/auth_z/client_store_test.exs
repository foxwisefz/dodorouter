defmodule DodoRouter.AuthZ.ClientStoreTest do
  use ExUnit.Case, async: true

  alias DodoRouter.AuthZ.{Client, ClientStore}

  test "only public clients can omit their registered authentication method" do
    assert ClientStore.client_auth_method(%Client{public: true}) == "none"
    assert is_nil(ClientStore.client_auth_method(%Client{public: false}))

    assert is_nil(
             ClientStore.client_auth_method(%Client{
               public: false,
               metadata: %{"token_endpoint_auth_method" => "none"}
             })
           )
  end

  test "verifies the hash issued by dynamic client registration" do
    secret = "client-secret"
    client = %Client{public: false, client_secret_hash: Attesto.Secret.hash(secret)}

    assert ClientStore.verify_client_secret(client, secret)
    refute ClientStore.verify_client_secret(client, "wrong-secret")
  end

  test "existing manually registered clients keep accepting their original secrets" do
    secret = "legacy-client-secret"
    hash = :crypto.hash(:sha256, secret) |> Base.encode64()
    client = %Client{public: false, client_secret_hash: hash}

    assert ClientStore.verify_client_secret(client, secret)
    refute ClientStore.verify_client_secret(client, "wrong-secret")
  end
end
