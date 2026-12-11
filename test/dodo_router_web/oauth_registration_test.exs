defmodule DodoRouterWeb.OAuthRegistrationTest do
  use DodoRouterWeb.ConnCase

  alias DodoRouter.AuthZ
  alias DodoRouter.AuthZ.ClientStore

  @redirect_uri "https://claude.ai/api/mcp/auth_callback"
  @registration %{
    "client_name" => "Claude",
    "redirect_uris" => [@redirect_uri],
    "grant_types" => ["authorization_code", "refresh_token"],
    "response_types" => ["code"]
  }

  setup do
    AuthZ.reset_config()
    on_exit(fn -> AuthZ.reset_config() end)
    :ok
  end

  test "discovery advertises only the client authentication methods we support", %{conn: conn} do
    metadata = conn |> get("/.well-known/oauth-authorization-server") |> json_response(200)

    assert Enum.sort(metadata["token_endpoint_auth_methods_supported"]) ==
             ~w(client_secret_basic client_secret_post none)
  end

  for method <- ~w(client_secret_basic client_secret_post) do
    test "a dynamically registered #{method} client can authenticate at the token endpoint" do
      method = unquote(method)
      registration = register(%{"token_endpoint_auth_method" => method})

      assert registration["token_endpoint_auth_method"] == method
      assert is_binary(registration["client_secret"])
      assert registration["client_secret_expires_at"] == 0

      # Exercise the protocol seam: a bad code must reach grant validation,
      # rather than fail client authentication with the secret just issued.
      conn = token_request(registration, method)
      assert %{"error" => "invalid_grant"} = json_response(conn, 400)

      conn = token_request(%{registration | "client_secret" => "wrong-secret"}, method)
      status = if method == "client_secret_basic", do: 401, else: 400
      assert %{"error" => "invalid_client"} = json_response(conn, status)
    end
  end

  test "omitting the auth method registers a working client_secret_basic client" do
    registration = register(%{})

    assert registration["token_endpoint_auth_method"] == "client_secret_basic"

    assert %{"error" => "invalid_grant"} =
             registration |> token_request("client_secret_basic") |> json_response(400)
  end

  test "public clients still register without a client secret" do
    registration = register(%{"token_endpoint_auth_method" => "none"})
    refute Map.has_key?(registration, "client_secret")

    assert {:ok, client} = ClientStore.load_client(registration["client_id"])
    assert client.public
    assert is_nil(client.client_secret_hash)
    refute ClientStore.verify_client_secret(client, "anything")

    assert %{"error" => "invalid_grant"} =
             registration |> token_request("none") |> json_response(400)
  end

  test "Claude's hosted client completes consent and exchanges its PKCE code" do
    {user, _registration, response} = authorize(["logs:read"])
    assert %{"access_token" => token, "token_type" => "Bearer"} = response
    assert {:ok, claims} = Attesto.Token.verify(AuthZ.resource_config(), token, [])
    assert claims["sub"] == DodoRouter.AuthZ.PrincipalStore.subject_for(user)
  end

  test "the token endpoint rejects repeated form parameters before client lookup" do
    assert_error_sent 400, fn ->
      https_conn()
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> post("/oauth/token", "grant_type=authorization_code&grant_type=refresh_token")
    end
  end

  test "explicit web clients cannot register a loopback HTTP redirect" do
    params =
      Map.merge(@registration, %{
        "application_type" => "web",
        "redirect_uris" => ["http://127.0.0.1:34211/callback"],
        "token_endpoint_auth_method" => "none"
      })

    conn =
      https_conn()
      |> put_req_header("content-type", "application/json")
      |> post("/oauth/register", Jason.encode!(params))

    assert %{"error" => "invalid_redirect_uri"} = json_response(conn, 400)
  end

  test "legacy refresh tokens without an issuer require new consent" do
    {_, registration, %{"refresh_token" => refresh}} = authorize(["logs:read", "offline_access"])
    token = DodoRouter.Repo.one!(AttestoPhoenix.Schema.RefreshToken)
    assert Map.has_key?(token.claims, "urn:attesto:refresh-token:issuer")

    token
    |> Ecto.Changeset.change(claims: Map.delete(token.claims, "urn:attesto:refresh-token:issuer"))
    |> DodoRouter.Repo.update!()

    params =
      registration
      |> Map.take(~w(client_id client_secret))
      |> Map.merge(%{"grant_type" => "refresh_token", "refresh_token" => refresh})

    assert %{"error" => "invalid_grant"} =
             oauth_form("/oauth/token", params) |> json_response(400)
  end

  test "registered confidential clients must use their own authentication method" do
    registration = register(%{"token_endpoint_auth_method" => "client_secret_post"})

    assert %{"error" => "invalid_client"} =
             registration |> token_request("client_secret_basic") |> json_response(401)
  end

  test "offline consent supports refresh, rotation and revocation" do
    {user, registration, %{"refresh_token" => refresh}} =
      authorize(["logs:read", "offline_access"])

    credentials = Map.take(registration, ~w(client_id client_secret))

    rotate = fn token ->
      oauth_form(
        "/oauth/token",
        Map.merge(credentials, %{"grant_type" => "refresh_token", "refresh_token" => token})
      )
    end

    assert %{"refresh_token" => successor, "access_token" => access} =
             json_response(rotate.(refresh), 200)

    refute successor == refresh
    assert {:ok, claims} = Attesto.Token.verify(AuthZ.resource_config(), access, [])
    assert claims["sub"] == DodoRouter.AuthZ.PrincipalStore.subject_for(user)
    assert claims["scope"] |> String.split() |> Enum.sort() == ["logs:read", "offline_access"]
    assert oauth_form("/oauth/revoke", Map.put(credentials, "token", successor)).status == 200
    assert %{"error" => "invalid_grant"} = json_response(rotate.(successor), 400)
  end

  defp oauth_form(path, params) do
    https_conn()
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> post(path, URI.encode_query(params))
  end

  defp authorize(scopes) do
    registration = register(%{"token_endpoint_auth_method" => "client_secret_post"})
    user = DodoRouter.AccountsFixtures.user_fixture()
    verifier = Attesto.Secret.generate()

    params = %{
      "client_id" => registration["client_id"],
      "redirect_uri" => @redirect_uri,
      "response_type" => "code",
      "scope" => Enum.join(scopes, " "),
      "state" => "claude-connection",
      "code_challenge" => Attesto.Secret.hash(verifier),
      "code_challenge_method" => "S256",
      "resource" => AuthZ.server_config().audience
    }

    conn = https_conn() |> log_in_user(user) |> get(~p"/oauth/authorize", params)
    assert redirected_to(conn) =~ "/oauth/consent?"

    consent = Map.merge(params, %{"decision" => "approve", "granted_scopes" => scopes})
    conn = conn |> recycle() |> post(~p"/oauth/consent", consent)
    authorize_path = redirected_to(conn)

    conn =
      conn
      |> recycle()
      |> put_req_header("x-forwarded-proto", "https")
      |> get(authorize_path)

    callback = URI.parse(redirected_to(conn))
    assert callback.host == "claude.ai"
    assert %{"code" => code, "state" => "claude-connection"} = URI.decode_query(callback.query)

    conn =
      token_request(registration, "client_secret_post", %{
        "code" => code,
        "code_verifier" => verifier,
        "resource" => AuthZ.server_config().audience
      })

    {user, registration, json_response(conn, 200)}
  end

  test "issued credential hashes are stored in redacted fields, not client metadata" do
    registration = register(%{"token_endpoint_auth_method" => "client_secret_basic"})
    assert {:ok, client} = ClientStore.load_client(registration["client_id"])

    assert client.client_secret_hash == Attesto.Secret.hash(registration["client_secret"])

    assert client.registration_access_token_hash ==
             Attesto.Secret.hash(registration["registration_access_token"])

    for key <-
          ~w(client_secret client_secret_hash registration_access_token registration_access_token_hash) do
      refute Map.has_key?(client.metadata, key)
    end

    assert client.metadata["token_endpoint_auth_method"] == "client_secret_basic"
  end

  test "only the issued registration credential can delete its registered client" do
    registration = register(%{"token_endpoint_auth_method" => "none"})
    path = URI.parse(registration["registration_client_uri"]).path

    conn =
      https_conn()
      |> put_req_header("authorization", "Bearer wrong-token")
      |> delete(path)

    assert %{"error" => "invalid_token"} = json_response(conn, 401)
    assert {:ok, _} = ClientStore.load_client(registration["client_id"])

    conn =
      https_conn()
      |> put_req_header("authorization", "Bearer " <> registration["registration_access_token"])
      |> delete(path)

    assert response(conn, 204) == ""
    assert {:error, :not_found} = ClientStore.load_client(registration["client_id"])
  end

  defp register(overrides) do
    https_conn()
    |> put_req_header("content-type", "application/json")
    |> post(~p"/oauth/register", Jason.encode!(Map.merge(@registration, overrides)))
    |> json_response(201)
  end

  defp token_request(registration, method, overrides \\ %{}) do
    params =
      Map.merge(
        %{
          "grant_type" => "authorization_code",
          "code" => "nonexistent-code",
          "redirect_uri" => @redirect_uri
        },
        overrides
      )

    {conn, params} =
      case method do
        "client_secret_basic" ->
          credentials = registration["client_id"] <> ":" <> registration["client_secret"]

          conn =
            put_req_header(https_conn(), "authorization", "Basic " <> Base.encode64(credentials))

          {conn, params}

        "client_secret_post" ->
          {https_conn(), Map.merge(params, Map.take(registration, ~w(client_id client_secret)))}

        "none" ->
          {https_conn(), Map.put(params, "client_id", registration["client_id"])}
      end

    conn
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> post(~p"/oauth/token", URI.encode_query(params))
  end

  defp https_conn, do: put_req_header(build_conn(), "x-forwarded-proto", "https")
end
