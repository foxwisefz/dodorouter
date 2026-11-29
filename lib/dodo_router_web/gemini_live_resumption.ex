defmodule DodoRouterWeb.GeminiLiveResumption do
  @moduledoc false

  alias DodoRouterWeb.Endpoint

  # Google handles grant access to an earlier conversation on the provider
  # account. Bind them to this router, credential and model before exposing
  # them to the client. Google still enforces the session's native expiry.
  def unwrap(setup, router_id) do
    case Map.keys(Map.take(setup, ["sessionResumption", "session_resumption"])) do
      [] -> {:ok, setup, nil}
      [key] -> unwrap_handle(setup, key, router_id, setup[key])
      _aliases -> :error
    end
  end

  defp unwrap_handle(setup, key, router_id, %{"handle" => token})
       when is_binary(token) and token != "" do
    with {:ok, {%{provider_key_id: _, model: _} = target, handle}} <-
           Phoenix.Token.decrypt(Endpoint, salt(router_id), token) do
      {:ok, put_in(setup, [key, "handle"], handle), target}
    else
      _ -> :error
    end
  end

  defp unwrap_handle(setup, _key, _router, config) when is_map(config) do
    if config["handle"] in [nil, ""], do: {:ok, setup, nil}, else: :error
  end

  defp unwrap_handle(setup, _key, _router, nil), do: {:ok, setup, nil}
  defp unwrap_handle(_, _, _, _), do: :error

  def wrap(update, router_id, target) do
    Map.new(update, fn
      {key, handle}
      when key in ["newHandle", "new_handle"] and is_binary(handle) and handle != "" ->
        {key, Phoenix.Token.encrypt(Endpoint, salt(router_id), {target, handle})}

      field ->
        field
    end)
  end

  defp salt(router_id), do: "gemini-live-resumption-v1:" <> router_id
end
