defmodule DodoRouter.AuthZ.ConfigTest do
  use ExUnit.Case, async: false

  alias DodoRouter.AuthZ

  test "hot upgrades refresh the OAuth configuration used by requests" do
    config = Application.fetch_env!(:dodo_router, AttestoPhoenix.Config)
    store_config = Application.fetch_env!(:attesto_phoenix, :config)

    on_exit(fn ->
      Application.put_env(:dodo_router, AttestoPhoenix.Config, config)
      Application.put_env(:attesto_phoenix, :config, store_config)
      AuthZ.reset_config()
    end)

    old_config =
      config
      |> Keyword.put(:token_endpoint_auth_methods_supported, ["none"])
      |> Keyword.put(:audience, "https://old.example/mcp")

    Application.put_env(:dodo_router, AttestoPhoenix.Config, old_config)
    AuthZ.reset_config()
    assert AuthZ.server_config().token_endpoint_auth_methods_supported == ["none"]
    assert AuthZ.resource_config().audience == "https://old.example/mcp"
    Application.put_env(:attesto_phoenix, :config, AuthZ.server_config())

    Application.put_env(:dodo_router, AttestoPhoenix.Config, config)
    assert :ok = DodoRouter.Application.config_change([{AttestoPhoenix.Config, config}], [], [])

    assert AuthZ.server_config().token_endpoint_auth_methods_supported ==
             config[:token_endpoint_auth_methods_supported]

    assert AuthZ.resource_config().audience == config[:audience]
    assert Application.fetch_env!(:attesto_phoenix, :config) == AuthZ.server_config()
  end
end
