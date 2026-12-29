defmodule DodoRouter.Models.AudioCost do
  @moduledoc """
  Prices audio usage from disjoint text, audio and cache counts.
  Returns nil when the provider or catalog omits a necessary breakdown.
  """

  # GPT-Live 1.2 audio is $0.05 per minute. Delegated Responses work has
  # a separate bill, so leave the combined estimate unknown.
  def estimate(_, :gpt_live, %{"seconds" => seconds, "backend" => nil})
      when is_number(seconds) and seconds > 0 do
    Decimal.div(Decimal.new(to_string(seconds)), Decimal.new(1200))
  end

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

  def estimate(%{} = model, :gemini_live, usage) when is_map(usage) do
    input = usage["promptTokenCount"]
    output = usage["responseTokenCount"]
    cached = usage["cachedContentTokenCount"] || 0
    thoughts = usage["thoughtsTokenCount"] || 0

    # Live 3.8 and 4 can report more prompt tokens than the itemized modalities.
    # Its modality counts and thoughts are the billing meters. The aggregate
    # total can include or exclude thoughts and is retained on the log.
    itemized_live? =
      model.model_id in ~w(gemini-3.8-live gemini-3.8-live-extended-thinking gemini-4-live)

    with true <- is_integer(input) and is_integer(output),
         true <- is_integer(thoughts) and thoughts >= 0,
         true <-
           itemized_live? or usage["totalTokenCount"] == input + output or
             (thoughts == 0 and is_nil(usage["totalTokenCount"])),
         true <- usage["toolUsePromptTokenCount"] in [nil, 0],
         {:ok, text_in, audio_in} <- modality_counts(usage["promptTokensDetails"], input),
         itemized = text_in + audio_in,
         true <- itemized == input or (itemized_live? and itemized > 0 and itemized < input),
         {:ok, text_out, audio_out} <- modality_counts(usage["responseTokensDetails"], output),
         true <- text_out + audio_out == output,
         {:ok, ^cached, 0} <- modality_counts(usage["cacheTokensDetails"], cached) do
      total_cost([
        {text_in - cached, model.input_price_per_million},
        {cached, model.cache_read_price_per_million},
        {audio_in, model.audio_input_price_per_million},
        {audio_out, model.audio_output_price_per_million},
        {text_out + thoughts, model.output_price_per_million}
      ])
    else
      _ -> nil
    end
  end

  def estimate(_model, _format, _usage), do: nil

  defp modality_counts(nil, 0), do: {:ok, 0, 0}

  defp modality_counts(details, _total) when is_list(details) do
    Enum.reduce_while(details, {:ok, 0, 0}, fn
      %{"modality" => "TEXT", "tokenCount" => n}, {:ok, text, audio}
      when is_integer(n) and n >= 0 ->
        {:cont, {:ok, text + n, audio}}

      %{"modality" => "AUDIO", "tokenCount" => n}, {:ok, text, audio}
      when is_integer(n) and n >= 0 ->
        {:cont, {:ok, text, audio + n}}

      _, _ ->
        {:halt, :unknown}
    end)
  end

  defp modality_counts(_, _), do: :unknown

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
      |> total_cost()
    end
  end

  defp cost(_, _, _, _, _), do: nil

  defp total_cost(charges) do
    charges
    |> Enum.reduce_while(Decimal.new(0), fn
      {0, _}, sum ->
        {:cont, sum}

      {n, %Decimal{} = price}, sum when is_integer(n) and n > 0 ->
        {:cont, Decimal.add(sum, Decimal.mult(n, price))}

      _, _ ->
        {:halt, nil}
    end)
    |> case do
      nil -> nil
      total -> Decimal.div(total, 1_000_000)
    end
  end

  # The catalog has a single cached-input rate. OpenAI publishes that same
  # rate for cached speech and text on GPT-Realtime-2.1.
  defp audio_cache_priced?(_, 0), do: true

  defp audio_cache_priced?(model, _),
    do: model.provider_slug == "openai" and model.model_id == "gpt-realtime-2.1"
end
