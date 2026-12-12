defmodule DodoRouter.Proxy.SpeechRequest do
  @moduledoc "Translate the router envelope to the ElevenLabs streaming body and query."

  @fields ~w(language_code voice_settings pronunciation_dictionary_locators seed previous_text
    next_text previous_request_ids next_request_ids use_pvc_as_ivc apply_text_normalization
    audio_effects apply_language_text_normalization)
  @query ~w(output_format enable_logging optimize_streaming_latency)
  @formats ~w(mp3_22050_32 mp3_24000_48 mp3_44100_32 mp3_44100_64 mp3_44100_96
    mp3_44100_128 mp3_44100_192 pcm_8000 pcm_16000 pcm_22050 pcm_24000 pcm_32000
    pcm_44100 pcm_48000 ulaw_8000 alaw_8000 opus_48000_32 opus_48000_64 opus_48000_96
    opus_48000_128 opus_48000_192)

  def parse(body, query) when is_map(body) and is_map(query) do
    with [] <- Map.keys(query) -- @query,
         false <- Enum.any?(Map.keys(query), &Map.has_key?(body, &1)),
         {:ok, params} <- aliases(body),
         [] <- Map.keys(params) -- (@fields ++ @query ++ ~w(input voice model response_format)),
         params =
           if(Map.has_key?(body, "text"),
             do: Map.put_new(params, "model", "eleven_multilingual_v2"),
             else: params
           ),
         true <- valid_input?(params),
         true <- valid_options?(params),
         params = Map.merge(params, decode_query(query)),
         format = Map.get(params, "output_format", "pcm_24000"),
         true <- format in @formats,
         true <- compatible?(Map.get(params, "response_format", :default), format),
         true <- is_boolean(Map.get(params, "enable_logging", true)),
         true <- params["optimize_streaming_latency"] in [nil, 0, 1, 2, 3, 4] do
      upstream_query =
        params
        |> Map.take(@query)
        |> Map.put("output_format", format)
        |> Map.reject(fn {_, v} -> is_nil(v) end)

      json =
        params
        |> Map.take(@fields)
        |> Map.merge(%{"text" => params["input"], "model_id" => params["model"]})

      {:ok, %{params: params, json: json, query: upstream_query, format: format}}
    else
      _ ->
        {:error,
         "Invalid speech request. Check input, voice, model and ElevenLabs options. Specify each option once."}
    end
  end

  def parse(_, _), do: {:error, "Provide a JSON object for speech synthesis."}

  defp aliases(body) do
    Enum.reduce_while(
      [{"voice_id", "voice"}, {"text", "input"}, {"model_id", "model"}],
      {:ok, body},
      fn {native, key}, {:ok, acc} ->
        cond do
          not Map.has_key?(acc, native) -> {:cont, {:ok, acc}}
          Map.has_key?(acc, key) -> {:halt, :error}
          true -> {:cont, {:ok, Map.put(Map.delete(acc, native), key, acc[native])}}
        end
      end
    )
  end

  defp decode_query(query) do
    Map.new(query, fn
      {"enable_logging", value} when value in ["true", "false"] ->
        {"enable_logging", value == "true"}

      {"optimize_streaming_latency", value} when value in ~w(0 1 2 3 4) ->
        {"optimize_streaming_latency", String.to_integer(value)}

      pair ->
        pair
    end)
  end

  defp compatible?(:default, _), do: true
  defp compatible?("pcm", "pcm_24000"), do: true
  defp compatible?(_, _), do: false

  defp valid_input?(%{"input" => text, "voice" => voice, "model" => model})
       when is_binary(text) and byte_size(text) in 1..160_000 and is_binary(voice) and
              is_binary(model) do
    Enum.all?([voice, model], &Regex.match?(~r/\A[A-Za-z0-9_-]{1,128}\z/, &1)) and
      String.trim(text) != "" and not String.contains?(text, <<0>>)
  end

  defp valid_input?(_), do: false

  # Leave model-dependent settings and new nested properties to ElevenLabs.
  defp valid_options?(p) do
    Enum.all?(~w(voice_settings audio_effects), &(is_nil(p[&1]) or is_map(p[&1]))) and
      Enum.all?(~w(language_code previous_text next_text), &(is_nil(p[&1]) or is_binary(p[&1]))) and
      Enum.all?(~w(previous_request_ids next_request_ids), fn key ->
        list?(p[key], &is_binary/1)
      end) and
      list?(p["pronunciation_dictionary_locators"], &is_map/1) and
      (is_nil(p["seed"]) or p["seed"] in 0..4_294_967_295) and
      p["use_pvc_as_ivc"] in [nil, true, false] and
      is_boolean(Map.get(p, "apply_language_text_normalization", false)) and
      Map.get(p, "apply_text_normalization", "auto") in ~w(auto on off)
  end

  defp list?(nil, _), do: true

  defp list?(values, check),
    do: is_list(values) and length(values) <= 3 and Enum.all?(values, check)

  def content_type("pcm_" <> rate), do: "audio/pcm;rate=" <> rate
  def content_type("mp3_" <> _), do: "audio/mpeg"
  def content_type("opus_" <> _), do: "audio/ogg; codecs=opus"
  def content_type("ulaw_8000"), do: "audio/basic"
  def content_type("alaw_8000"), do: "audio/PCMA;rate=8000"

  def duration("pcm_" <> rate, bytes), do: round(bytes * 500 / String.to_integer(rate))
  def duration(codec, bytes) when codec in ~w(ulaw_8000 alaw_8000), do: round(bytes / 8)
  def duration(_, _), do: nil
end
