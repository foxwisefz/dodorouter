defmodule DodoRouterWeb.RouterLive.AudioExamples do
  @moduledoc false

  def snippet(format, "websocket", url) when format in ["openai_realtime", "gemini_live"] do
    setup =
      case format do
        "openai_realtime" ->
          ~s({"type":"session.update","session":{"type":"realtime","output_modalities":["audio"]}})

        "gemini_live" ->
          ~s({"setup":{"model":"models/default","generationConfig":{"responseModalities":["AUDIO"]}}})
      end

    """
    # Press Ctrl-C after the server acknowledges the audio session.
    npx wscat -c "#{url}" \\
      -H "Authorization: Bearer $DODO_ROUTER_API_KEY" \\
      -x '#{setup}' -w -1
    """
  end

  def snippet("openai_realtime", "python", url) do
    """
    import json
    import os
    from contextlib import closing
    from websocket import create_connection

    headers = {"Authorization": "Bearer " + os.environ["DODO_ROUTER_API_KEY"]}
    with closing(create_connection("#{url}", header=headers, timeout=30)) as ws:
        ws.send(json.dumps({"type": "session.update", "session": {
            "type": "realtime", "output_modalities": ["audio"]
        }}))
        while True:
            event = json.loads(ws.recv())
            if event["type"] == "error":
                raise RuntimeError(event["error"]["message"])
            if event["type"] == "session.updated":
                print("Audio session ready")
                break
    """
  end

  def snippet("openai_realtime", "node", url) do
    """
    import WebSocket from 'ws';

    const ws = new WebSocket('#{url}', {
      headers: { Authorization: 'Bearer ' + process.env.DODO_ROUTER_API_KEY }
    });
    ws.on('open', () => ws.send(JSON.stringify({
      type: 'session.update', session: { type: 'realtime', output_modalities: ['audio'] }
    })));
    ws.on('message', data => {
      const event = JSON.parse(data.toString());
      if (event.type === 'error') throw new Error(event.error.message);
      if (event.type === 'session.updated') {
        console.log('Audio session ready');
        ws.close();
      }
    });
    """
  end

  def snippet("gemini_live", "python", "ws://" <> _rest = url) do
    """
    import json
    import os
    from contextlib import closing
    from websocket import create_connection

    headers = {"Authorization": "Bearer " + os.environ["DODO_ROUTER_API_KEY"]}
    with closing(create_connection("#{url}", header=headers, timeout=30)) as ws:
        ws.send(json.dumps({"setup": {
            "model": "models/default", "generationConfig": {"responseModalities": ["AUDIO"]}
        }}))
        reply = json.loads(ws.recv())
        if "setupComplete" not in reply and "setup_complete" not in reply:
            raise RuntimeError(reply)
        print("Audio session ready", reply)
    """
  end

  def snippet("gemini_live", "python", url) do
    """
    import asyncio
    import os
    from google import genai

    async def main():
        client = genai.Client(
            vertexai=False, api_key=os.environ["DODO_ROUTER_API_KEY"],
            http_options={"base_url": "#{url}", "api_version": "v1beta"},
        )
        async with client.aio.live.connect(
            model="default", config={"response_modalities": ["AUDIO"]}
        ) as session:
            print("Audio session ready", session.setup_complete)

    asyncio.run(main())
    """
  end

  def snippet("gemini_live", "node", url) do
    """
    import { GoogleGenAI, Modality } from '@google/genai';

    const client = new GoogleGenAI({
      vertexai: false, apiKey: process.env.DODO_ROUTER_API_KEY,
      httpOptions: { baseUrl: '#{url}', apiVersion: 'v1beta' }
    });
    const session = await client.live.connect({
      model: 'default', config: { responseModalities: [Modality.AUDIO] },
      callbacks: { onmessage: message => console.log(message) }
    });
    session.close();
    """
  end

  def snippet("chat_audio", "curl", url) do
    """
    curl --fail --silent --show-error "#{url}" \\
      -H "Authorization: Bearer $DODO_ROUTER_API_KEY" \\
      -H "Content-Type: application/json" \\
      -d '{
        "model": "default", "modalities": ["text", "audio"],
        "audio": {"voice": "alloy", "format": "wav"},
        "messages": [{"role": "user", "content": "Say hello."}]
      }' | python3 -c '
    import base64, json, sys
    from pathlib import Path
    audio = json.load(sys.stdin)["choices"][0]["message"]["audio"]
    Path("reply.wav").write_bytes(base64.b64decode(audio["data"]))
    print("Saved reply.wav")'
    """
  end

  def snippet("chat_audio", "python", url) do
    """
    import base64
    import os
    from pathlib import Path
    from openai import OpenAI

    client = OpenAI(base_url="#{url}", api_key=os.environ["DODO_ROUTER_API_KEY"])
    response = client.chat.completions.create(
        model="default", modalities=["text", "audio"],
        audio={"voice": "alloy", "format": "wav"},
        messages=[{"role": "user", "content": "Say hello."}],
    )
    Path("reply.wav").write_bytes(base64.b64decode(response.choices[0].message.audio.data))
    print("Saved reply.wav")
    """
  end

  def snippet("chat_audio", "node", url) do
    """
    import { writeFile } from 'node:fs/promises';
    import OpenAI from 'openai';

    const client = new OpenAI({ baseURL: '#{url}', apiKey: process.env.DODO_ROUTER_API_KEY });
    const response = await client.chat.completions.create({
      model: 'default', modalities: ['text', 'audio'],
      audio: { voice: 'alloy', format: 'wav' },
      messages: [{ role: 'user', content: 'Say hello.' }]
    });
    await writeFile('reply.wav', Buffer.from(response.choices[0].message.audio.data, 'base64'));
    console.log('Saved reply.wav');
    """
  end
end
