defmodule DodoRouter.Playground.Audio do
  @moduledoc "Chat audio attachments, playable replies and the Playground's in-memory audio budget."

  alias DodoRouter.Proxy.{Adapter.Registry, Realtime}

  @clip_bytes 5_000_000
  @thread_bytes 12_000_000

  def clip_bytes, do: @clip_bytes

  def capabilities(%{provider: provider, provider_key: key}, model, facts)
      when is_binary(model) do
    chat? =
      is_nil(Realtime.protocol(key.provider_slug, model)) and
        not dedicated_audio_endpoint?(provider, model) and
        Registry.request_format(Registry.adapter_for(provider)) == :openai

    known_audio? =
      provider == "openai" and
        Regex.match?(
          ~r/\Agpt-(?:audio(?:-[\w.-]+)?|4o(?:-mini)?-audio-preview(?:-[\d-]+)?)\z/,
          model
        )

    %{
      input: chat? and direction(facts, :input, known_audio?),
      output: chat? and direction(facts, :output, known_audio?)
    }
  end

  def capabilities(_target, _model, _facts), do: %{input: false, output: false}

  # Separate OpenAI transcription and text-to-speech endpoints also advertise
  # an audio modality in the catalog.
  defp dedicated_audio_endpoint?("openai", model) do
    String.starts_with?(model, ["tts-", "whisper-"]) or
      Regex.match?(~r/-(?:transcribe|tts)(?:-|$)/, model)
  end

  defp dedicated_audio_endpoint?(_provider, _model), do: false

  defp direction(nil, _direction, fallback), do: fallback

  defp direction(facts, direction, fallback) do
    case get_in(facts.metadata || %{}, ["modalities", to_string(direction)]) do
      items when is_list(items) ->
        "audio" in items

      _ ->
        if(direction == :input, do: facts.supports_audio_input, else: facts.supports_audio_output) ||
          fallback
    end
  end

  def remaining_bytes(history) do
    Enum.reduce(history, @thread_bytes, fn
      %{audio: %{bytes: count}}, left -> left - count
      _turn, left -> left
    end)
  end

  def from_file(path, name) do
    bytes = File.read!(path)
    format = name |> Path.extname() |> String.downcase() |> String.trim_leading(".")
    %{data: Base.encode64(bytes), bytes: byte_size(bytes), format: format, name: name}
  end

  # Keep at most one clip's worth of bytes even when a provider sends a large
  # response. Its transcript and expiring reference can still continue the turn.
  def from_response(%{} = audio, format, remaining) do
    data = audio["data"]
    budget = min(remaining, @clip_bytes)

    info = %{
      id: audio["id"],
      expires_at: audio["expires_at"],
      format: format,
      data: nil,
      bytes: 0
    }

    cond do
      not is_binary(data) or data == "" ->
        {info, nil}

      byte_size(data) > 4 * div(budget + 2, 3) ->
        {info, "The audio reply exceeds the Playground playback limit."}

      true ->
        case Base.decode64(data) do
          {:ok, bytes} when byte_size(bytes) <= budget and format in ["wav", "mp3"] ->
            {%{info | data: data, bytes: byte_size(bytes)}, nil}

          _ ->
            {info, "The provider returned audio that the Playground could not play."}
        end
    end
  end

  def from_response(_audio, _format, _remaining), do: {nil, nil}

  def source(%{data: data, format: "wav"}), do: "data:audio/wav;base64," <> data
  def source(%{data: data, format: "mp3"}), do: "data:audio/mpeg;base64," <> data
end
