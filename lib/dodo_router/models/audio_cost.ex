defmodule DodoRouter.Models.AudioCost do
  @moduledoc """
  Prices OpenAI audio usage from disjoint text, audio and cache counts.
  Returns nil when the provider or catalog omits a necessary breakdown.
  """

  def estimate(model, :realtime, usage) when is_map(usage) do
    cost(
      model,
      usage["input_tokens"],
      usage["input_token_details"],
      usage["output_tokens"],
      usage["output_token_details"]
    )
  end

  def estimate(model, :chat, usage) when is_map(usage) do
    cost(
      model,
      usage["prompt_tokens"],
      usage["prompt_tokens_details"],
      usage["completion_tokens"],
      usage["completion_tokens_details"]
    )
  end

  def estimate(_model, _format, _usage), do: nil

  defp cost(%{} = model, input, %{"audio_tokens" => audio_in} = details, output, %{
         "audio_tokens" => audio_out
       })
       when is_integer(input) and is_integer(output) and is_integer(audio_in) and
              is_integer(audio_out) do
    cached = details["cached_tokens"] || 0
    # Chat can report total cached input without a modality split. When audio
    # and cached tokens overlap, subtraction at the text rate is ambiguous.
    cached_audio =
      case {cached, audio_in, details["cached_tokens_details"]} do
        {0, _, _} -> 0
        {_, 0, _} -> 0
        {_, _, %{"audio_tokens" => count}} -> count
        _ -> nil
      end

    if is_integer(cached) and is_integer(cached_audio) and cached_audio >= 0 and
         cached_audio <= min(cached, audio_in) and
         details["image_tokens"] in [nil, 0] and audio_cache_priced?(model, cached_audio) do
      [
        {input - audio_in - (cached - cached_audio), model.input_price_per_million},
        {audio_in - cached_audio, model.audio_input_price_per_million},
        {cached, model.cache_read_price_per_million},
        {output - audio_out, model.output_price_per_million},
        {audio_out, model.audio_output_price_per_million}
      ]
      |> Enum.reduce_while(Decimal.new(0), fn
        {0, _}, sum ->
          {:cont, sum}

        {n, %Decimal{} = price}, sum when n > 0 ->
          {:cont, Decimal.add(sum, Decimal.mult(n, price))}

        _, _ ->
          {:halt, nil}
      end)
      |> case do
        nil -> nil
        total -> Decimal.div(total, 1_000_000)
      end
    end
  end

  defp cost(_, _, _, _, _), do: nil

  # The catalog has a single cached-input rate. OpenAI publishes that same
  # rate for cached speech and text on GPT-Realtime-2.1.
  defp audio_cache_priced?(_, 0), do: true

  defp audio_cache_priced?(model, _),
    do: model.provider_slug == "openai" and model.model_id == "gpt-realtime-2.1"
end
