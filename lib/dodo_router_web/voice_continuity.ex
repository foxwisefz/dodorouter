defmodule DodoRouterWeb.VoiceContinuity do
  @moduledoc "Opt-in, client-held checkpoints. A session ID alone never authorizes reading logs."
  alias DodoRouterWeb.Endpoint
  alias DodoRouter.Proxy.VoiceTranscript
  @salt "voice-transcript-checkpoint-v1"

  def session_binding(context) do
    if context[:explicit_session] do
      {context.router_id, context.session_id, context[:end_user_id]}
    end
  end

  def native_binding(context) do
    {context[:end_user_id], if(context[:explicit_session], do: context.session_id)}
  end

  def prepare(setup, target, context) do
    {config, setup} = Map.pop(setup, "dodoContinuity")
    binding = session_binding(context)

    case config do
      nil ->
        {:ok, setup, nil}

      %{"mode" => "checkpoint"} when map_size(config) == 1 and not is_nil(binding) ->
        {:ok, setup,
         %{binding: binding, turns: [], status: if(target, do: "native_resumed", else: "fresh")}}

      %{"mode" => "restore", "checkpoint" => token}
      when is_nil(target) and not is_nil(binding) and map_size(config) == 2 and is_binary(token) and
             byte_size(token) <= 32768 ->
        with {:ok, {^binding, [_ | _] = turns}} <-
               Phoenix.Token.decrypt(Endpoint, @salt, token, max_age: 3600) do
          {:ok, setup, %{binding: binding, turns: turns, status: "context_sent"}}
        else
          _ -> {:error, :invalid_checkpoint}
        end

      _ ->
        {:error, :invalid_checkpoint}
    end
  end

  def history(nil), do: []

  def history(%{turns: turns}) do
    for turn <- turns,
        {side, role} <- [{"input", "user"}, {"output", "model"}],
        text = turn[side],
        is_binary(text) do
      %{"role" => role, "parts" => [%{"text" => text}]}
    end
  end

  def ready(nil), do: nil
  def ready(c), do: %{"status" => c.status, "turns" => length(c.turns)}

  def capture(%{continuity: %{} = c} = state, transcript, interrupted) do
    {text, flags} = VoiceTranscript.finish(transcript)
    text = if interrupted, do: Map.delete(text, "output"), else: text

    if map_size(text) == 0 or flags != [] or byte_size(Jason.encode!(text)) > 8192 do
      Map.put(state, :continuity_update, %{"status" => "turn_omitted"})
    else
      turns = trim(Enum.take(c.turns ++ [text], -10))
      token = Phoenix.Token.encrypt(Endpoint, @salt, {c.binding, turns})

      state
      |> put_in([:continuity, :turns], turns)
      |> Map.put(:continuity_update, %{
        "status" => "checkpoint",
        "checkpoint" => token,
        "turns" => length(turns)
      })
    end
  end

  def capture(state, _, _), do: state

  defp trim([_ | rest] = turns) do
    if byte_size(Jason.encode!(turns)) > 12288, do: trim(rest), else: turns
  end
end
