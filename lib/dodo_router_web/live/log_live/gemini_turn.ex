defmodule DodoRouterWeb.LogLive.GeminiTurn do
  use DodoRouterWeb, :html

  def matches?(%{call_type: "realtime", final_provider: provider, status: status})
      when provider in ["google", "openai"],
      do: status in ["success", "fallback"]

  def matches?(_log), do: false

  def system_prompt_key(log) do
    if matches?(log) do
      parts = system_prompt_parts(log.request_body)
      if log.final_provider == "google" or not is_nil(parts), do: {parts, prompt_truncated?(log)}
    end
  end

  attr :id, :string, required: true
  attr :log, :map, required: true

  def system_prompt(assigns) do
    assigns =
      assign(assigns,
        parts: system_prompt_parts(assigns.log.request_body),
        truncated?: prompt_truncated?(assigns.log)
      )

    ~H"""
    <details id={@id} class="system-block voice-prompt group">
      <summary class="voice-prompt-summary">
        <span class="voice-prompt-icon" aria-hidden="true">
          <.icon name="hero-document-text" class="size-4" />
        </span>
        <span class="font-semibold">System prompt</span>
        <span :if={is_nil(@parts)} class="voice-prompt-note">Not recorded</span>
        <span :if={@parts == []} class="voice-prompt-note">None supplied in setup</span>
        <span :if={@truncated?} class="voice-prompt-note">Truncated</span>
        <.icon name="hero-chevron-right" class="voice-chevron ms-auto size-3.5 shrink-0" />
      </summary>
      <div class="voice-prompt-content space-y-2 border-t border-base-300 p-3">
        <p :if={is_nil(@parts)} class="text-sm text-base-content/65">
          System prompt was not recorded for this turn.
        </p>
        <p :if={@parts == []} class="text-sm text-base-content/65">
          No system prompt text was supplied in this setup. A resumed session may use earlier instructions.
        </p>
        <pre
          :for={text <- @parts || []}
          class="whitespace-pre-wrap [overflow-wrap:anywhere] rounded bg-base-200 p-2 text-xs"
        ><span>{text}</span></pre>
      </div>
    </details>
    """
  end

  attr :log, :map, required: true
  attr :body, :map, default: nil

  def audio_clips(assigns) do
    body = assigns.body || response(assigns.log)

    clips =
      for {side, label} <- [
            {"input", "Microphone"},
            {"output",
             cond do
               assigns.log.call_type == "speech" -> "Synthesized speech"
               assigns.log.final_provider == "openai" -> "OpenAI"
               true -> "Gemini"
             end}
          ],
          status = get_in(body, ["audio_capture", side]),
          status in ["saved", "partial", "unavailable"],
          do: {side, label, status}

    assigns =
      assign(assigns,
        clips: clips,
        failed?: "gemini_audio_unavailable" in (assigns.log.truncation_flags || [])
      )

    ~H"""
    <p :if={@failed?} class="text-xs text-base-content/70">Audio could not be saved.</p>
    <div :if={@clips != []} class="flex flex-wrap gap-3 py-2">
      <div
        :for={{side, label, status} <- @clips}
        class="min-w-0 flex-[1_1_16rem] rounded-xl bg-base-200 p-3"
      >
        <div class="flex items-center gap-2 text-xs font-semibold">
          <.icon name="hero-speaker-wave" class="size-4" /> {label}
          <span :if={status != "saved"} class="font-normal text-base-content/70">
            {if status == "partial", do: "Partial recording", else: "Recording unavailable"}
          </span>
        </div>
        <audio
          :if={status != "unavailable"}
          controls
          preload="none"
          class="mt-2 h-9 w-full"
          aria-label={"#{label} recording"}
          src={~p"/logs/#{@log.id}/audio/#{side}"}
        >
        </audio>
      </div>
    </div>
    """
  end

  defp response(log) do
    case Jason.decode(log.response_body || "") do
      {:ok, body} when is_map(body) -> body
      _ -> %{}
    end
  end

  defp prompt_truncated?(log) do
    "gemini_system_instruction_truncated" in (log.truncation_flags || [])
  end

  defp system_prompt_parts(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"setup" => %{"systemInstruction" => %{"parts" => parts}}}} when is_list(parts) ->
        for %{"text" => text} <- parts, is_binary(text) and text != "", do: text

      {:ok, %{"setup" => setup}}
      when is_map(setup) and not is_map_key(setup, "systemInstruction") ->
        []

      _ ->
        nil
    end
  end

  defp system_prompt_parts(_body), do: nil
end
