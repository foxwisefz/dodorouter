---
title: DodoRouter documentation
navTitle: Overview
description: Send a first request, connect a client, investigate a failure, or compare models on traffic your application has served.
section: Get Started
order: 1
---

# DodoRouter documentation

DodoRouter lets you compare AI models on conversations from your application. Route each part of the work through a named route, follow the requests in one conversation, then try a different model before committing to a switch.

**Start with one request.** Create an application and a route, choose a provider connection and inspect the first response. [Follow the quickstart](/docs/quickstart/).

**Already sending traffic?** Open your application’s **Overview → Where to focus**. Investigate a change in production or preview a comparison. The preview makes no provider calls. [See what qualifies](/docs/dashboard/#where-to-focus).

## Jump in

| I want to… | Start here |
| --- | --- |
| Send requests from an application | [Python and Node.js SDK examples](/docs/api/sdks/) · [API formats and base URLs](/docs/api/#base-url-authentication) |
| Route traffic from Claude Code, Codex CLI, OpenCode, or Forge | [Connect a coding agent](/docs/integrations/) |
| Understand a failed request or a fallback | [Find the request and inspect its trace](/docs/troubleshooting/#how-do-i-find-the-request-behind-a-failure-on-the-dashboard) |
| See which customer or session used the tokens | [Tag usage by application user](/docs/api/#track-usage-by-application-user) · [Group requests into sessions](/docs/concepts/#sessions) |
| Compare two writers blind with the same narrator | [Plan a comparison on captured requests](/docs/pipeline-experiments/) |
| Review a proposed switch and check production afterward | [Compare routing changes and roll back](/docs/routing-changes/) |
| Find out whether a cheaper model handles my workload | [Compare models on real requests](/docs/evaluations/) |
| Let an agent inspect traffic and run evaluations | [Connect to MCP with OAuth](/docs/agent-access/#connect-an-agent) |
| Run my own instance | [Self-host DodoRouter](/docs/self-hosting/) |

## How a request flows

1. Your client sends a Chat Completions, Messages, or Responses request with the **router API key**.
2. DodoRouter calls the first configured model using the **provider key** attached to that step. If a provider rate-limits the call and another step is available, DodoRouter tries the next step.
3. Your client receives a response in the format it requested. The request's **Trace** shows the attempts and which model answered. [Routing and fallback](/docs/concepts/#routing-steps-fallback).

## Read the docs as Markdown

Use **View as Markdown** on any guide to get its source, including code examples. For programmatic readers, the [documentation index](/llms.txt) lists the guides and the [full Markdown documentation](/llms-full.txt) combines them in one file.
