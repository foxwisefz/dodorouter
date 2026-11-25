# DodoRouter 🦤

Point your OpenAI or Anthropic client at one router URL. DodoRouter sends each request through the provider and model choices in your routing chain, falls back when a provider fails, and records which model answered, how long it took, and what it cost.

## Send your first request

Create a router, save its API key, and add a routing step with your provider credential. Open **Connect your app** on the router for cURL, Python or Node.js examples using your own URL. [Hosted quickstart](https://www.dodorouter.com/docs/quickstart/).

For the commands below, replace `my-agent` with your router slug. In Bash or Zsh, run the `read` command, paste the router API key, and press Enter.

```bash
export DODO_ROUTER_URL="https://api.dodorouter.com/r/my-agent"
read -rs DODO_ROUTER_API_KEY && export DODO_ROUTER_API_KEY
```

Check your URL and key without spending model tokens. Look for your router slug in `data[0].id`.

```bash
curl -i "$DODO_ROUTER_URL/v1/models" \
  -H "Authorization: Bearer $DODO_ROUTER_API_KEY"
```

Then send a Chat Completions request. Your routing step selects the model.

```bash
curl "$DODO_ROUTER_URL/v1/chat/completions" \
  -H "Authorization: Bearer $DODO_ROUTER_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model":"default","messages":[{"role":"user","content":"Hello!"}]}'
```

### Python

Install the client with `python -m pip install openai` and run this example from the same shell.

```python
import os
from openai import OpenAI

client = OpenAI(
    base_url=os.environ["DODO_ROUTER_URL"] + "/v1",
    api_key=os.environ["DODO_ROUTER_API_KEY"],
)
response = client.chat.completions.create(
    model="default",
    messages=[{"role": "user", "content": "Hello!"}],
)
print(response.choices[0].message.content)
```

For Anthropic's SDK, pass the router root (`$DODO_ROUTER_URL`) as the base URL. Its client adds `/v1/messages`. [API reference](https://www.dodorouter.com/docs/api/).

Keep the router page open during setup. **View trace** opens the request that delivered your first response. **Inspect failure** opens the provider attempts for a failed call.

## Run locally

The project requires Elixir 1.18 or later in the 1.x series. CI uses Erlang/OTP 27 and PostgreSQL 16. Install mkcert for the local HTTPS listener. Set your database connection and Infisical credentials using the [self-hosting guide](https://www.dodorouter.com/docs/self-hosting/). Infisical stores the provider credentials used for inference.

```bash
git clone https://github.com/foxwise-ai/dodorouter.git
cd dodorouter
mix setup
mix attesto_phoenix.gen.dev_https
mix phx.server
```

Visit `http://localhost:4000` and register. Your login email appears at `http://localhost:4000/dev/mailbox`. For local requests, use a router root such as `http://localhost:4000/r/my-agent`.

## Development and deployment

Run `mix precommit` before opening a pull request. It compiles the app, checks migration versions, formats the code, and runs the tests. For production, build an Elixir release, configure its environment and run the migrations. [Deployment guide](https://www.dodorouter.com/docs/deployment/).

## Demo

[![DodoRouter Demo](https://img.youtube.com/vi/2MUJZwMC5PA/0.jpg)](https://youtu.be/2MUJZwMC5PA)

## License

[O’Saasy License](https://osaasy.dev/)

Copyright © 2026, Foxwise AI.
