---
title: Connect a Coding Agent
navTitle: Overview
description: Choose a client and connect it to an existing DodoRouter router.
order: 12
---

# Connect a coding agent

Start with a router that can complete a request. The client guides use two environment variables from the quickstart. `DODO_ROUTER_URL` is the router root, such as `https://api.dodorouter.com/r/my-agent`. `DODO_ROUTER_API_KEY` holds an active key for that router. [Set up and verify your router](/docs/quickstart/#check-the-url-and-key).

| Client | API format | Base URL |
| --- | --- | --- |
| [Claude Code](/docs/integrations/claude-code/) | Anthropic Messages | Router root |
| [Codex CLI](/docs/integrations/codex-cli/) | OpenAI Responses | Router root + `/v1` |
| [OpenCode](/docs/integrations/opencode/) | OpenAI Chat Completions | Router root + `/v1` |
| [Forge](/docs/integrations/forge/) | OpenAI Chat Completions | Router root + `/v1` |

The routing chain chooses the provider and model for each call. To let an agent inspect logs or run evaluations, connect it to DodoRouter's MCP server using OAuth. [Agent access](/docs/agent-access/).
