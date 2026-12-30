defmodule DodoRouter.Proxy.GPTLive do
  @moduledoc "Gemini audio and function events on a full-duplex OpenAI Live session."
  alias DodoRouter.Proxy.LiveBridge

  alias DodoRouter.Proxy.VoiceGap

  defstruct [
    :input,
    :allowed,
    :timer,
    :backend,
    pending: %{},
    seen: MapSet.new(),
    seconds: 0,
    reported: 0,
    tokens: %{},
    end_result: nil,
    closed: false
  ]

  defp tools(%{"tool_choice" => "none"}), do: []
  defp tools(session), do: session["tools"]

  def new(session, backend) do
    %__MODULE__{
      input: LiveBridge.new(session),
      backend: if(tools(session) == [], do: nil, else: backend),
      allowed: MapSet.new(tools(session), & &1["name"])
    }
  end

  def setup(session, backend) do
    config = %{
      "model" => "gpt-live-1.2",
      "store" => false,
      "instructions" => session["instructions"],
      "audio" => %{
        "format" => %{"type" => "audio/pcm", "rate" => 24000},
        "output" => %{"voice" => "marin"}
      }
    }

    case tools(session) do
      [] ->
        {:ok, Map.put(config, "delegation", %{"type" => "client"})}

      tools ->
        if is_binary(backend) and backend != "" do
          responses = %{
            "model" => backend,
            "tools" => tools,
            "tool_choice" => session["tool_choice"] || "auto",
            "instructions" => session["instructions"]
          }

          {:ok, Map.put(config, "delegation", %{"type" => "responses", "responses" => responses})}
        else
          {:error, :backend_required}
        end
    end
  end

  defp ok(s, writes \\ [], frames \\ []), do: {:ok, s, writes, frames}

  def client(s, msg) when map_size(msg) == 1 do
    case msg["toolResponse"] || msg["tool_response"] do
      nil ->
        input(s, msg)

      response when is_map(response) ->
        results(s, response["functionResponses"] || response["function_responses"])

      _ ->
        :error
    end
  end

  def client(_, _), do: :error

  # Reuse PCM phase and the Gemini text parser, never Realtime's response lifecycle.
  defp input(s, msg) do
    with {:ok, audio, writes, []} <- LiveBridge.client(s.input, msg) do
      commands =
        Enum.flat_map(writes, fn
          %{"type" => "input_audio_buffer.append", "audio" => data} ->
            [%{"type" => "session.input_audio.append", "audio" => data}]

          %{"type" => "conversation.item.create", "item" => item} ->
            text = Enum.map_join(item["content"], "\n", & &1["text"])

            [
              %{
                "type" => "session.thinking.append",
                "delegation_id" => nil,
                "content" => item["role"] <> ": " <> text
              }
            ]

          _ ->
            []
        end)

      ok(%{s | input: %{audio | active: nil, queued: false}}, commands)
    else
      _ -> :error
    end
  end

  defp results(s, items) when is_list(items) and items != [] do
    result =
      Enum.reduce_while(items, {s.pending, []}, fn
        %{"id" => id, "response" => value} = item, {pending, acc} when is_map(value) ->
          case Map.pop(pending, id) do
            {nil, _} ->
              {:halt, :error}

            {name, left} ->
              if is_nil(item["name"]) or item["name"] == name do
                output = %{
                  "type" => "function_call_output",
                  "call_id" => id,
                  "output" => Jason.encode!(value)
                }

                {:cont, {left, [%{"type" => "response.item.create", "item" => output} | acc]}}
              else
                {:halt, :error}
              end
          end

        _, _ ->
          {:halt, :error}
      end)

    case result do
      :error ->
        :error

      {pending, writes} ->
        resume = if map_size(pending) == 0, do: [%{"type" => "response.create"}], else: []
        ok(%{s | pending: pending}, Enum.reverse(writes, resume))
    end
  end

  defp results(_, _), do: :error

  def server(s, %{"type" => "session.output_audio.delta", "delta" => data})
      when is_binary(data) do
    VoiceGap.audio(s, data, :gpt_live_gap)
  end

  def server(s, %{"type" => "session.output_transcript.delta", "delta" => text})
      when is_binary(text),
      do:
        ok(VoiceGap.arm(s, :gpt_live_gap), [], [
          %{"serverContent" => %{"outputTranscription" => %{"text" => text}}}
        ])

  def server(s, %{"type" => "session.input_transcript.delta", "delta" => text})
      when is_binary(text),
      do: ok(s, [], [%{"serverContent" => %{"inputTranscription" => %{"text" => text}}}])

  def server(s, %{
        "type" => "response.event",
        "event" => %{
          "type" => "response.output_item.done",
          "item" => %{"type" => "function_call"} = item
        }
      }) do
    with %{"call_id" => id, "name" => name, "arguments" => json}
         when is_binary(id) and id != "" and is_binary(json) <- item,
         true <- MapSet.member?(s.allowed, name),
         false <- MapSet.member?(s.seen, id),
         true <- MapSet.size(s.seen) < 4096,
         {:ok, args} when is_map(args) <- Jason.decode(json) do
      call = %{"name" => name, "id" => id, "args" => args}

      ok(%{s | pending: Map.put(s.pending, id, name), seen: MapSet.put(s.seen, id)}, [], [
        %{"toolCall" => %{"functionCalls" => [call]}}
      ])
    else
      _ -> :error
    end
  end

  def server(s, %{
        "type" => "response.event",
        "event" => %{"type" => "response.completed", "response" => %{"usage" => usage}}
      })
      when is_map(usage) do
    tokens =
      for k <- ~w(input_tokens output_tokens total_tokens),
          is_integer(usage[k]),
          into: s.tokens,
          do: {k, Map.get(s.tokens, k, 0) + usage[k]}

    ok(%{s | tokens: tokens})
  end

  def server(s, %{"type" => type} = msg)
      when type in ["session.usage.updated", "session.closed"] do
    seconds = if is_map(msg["usage"]), do: msg["usage"]["seconds"]
    total = if is_number(seconds), do: max(s.seconds, seconds), else: s.seconds
    state = %{s | seconds: total}

    if type == "session.closed" do
      usage =
        if is_number(seconds) and seconds >= s.seconds, do: "final", else: usage_status(state)

      ok(
        Map.put(%{state | closed: true}, :end_result, %{
          "outcome" => "completed",
          "usage" => usage
        })
      )
    else
      ok(state)
    end
  end

  def server(_, %{"type" => "error"}), do: :error

  def server(_, %{"type" => "response.event", "event" => %{"type" => type}})
      when type in ["response.failed", "error"], do: :error

  def server(s, _), do: ok(s)

  def usage_status(%{seconds: n}) when n > 0, do: "provisional"
  def usage_status(_), do: "unavailable"

  # GPT-Live doesn't signal utterance boundaries. Only split on output gaps,
  # never cancel speech or a delegated action based on microphone activity.
  def boundary(s, reason) do
    usage = %{
      "seconds" => s.seconds - s.reported,
      "boundary" => reason,
      "finalized" => match?(%{"usage" => "final"}, Map.get(s, :end_result)),
      "backend" => s.backend,
      "backend_tokens" => s.tokens
    }

    frame = %{
      "serverContent" => %{"turnComplete" => true},
      "_openai_usage" => usage,
      "usageMetadata" => %{}
    }

    {%{s | timer: nil, reported: s.seconds, tokens: %{}}, frame}
  end
end
