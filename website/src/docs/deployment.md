---
title: Deployment
description: Elixir release boot sequence, migrations, and health checks for production.
section: Operations
order: 18
---

# Deployment

## Cut over live voice clients

This release removes the Google WebSocket service path. Coordinate the change with every caller before deploying. Clients that append the Google path automatically need a transport that accepts an explicit URL.

1. Prepare the [Live voice](/docs/api/gemini-live/) URL in each client. Use `/r/{router_slug}/v1/live` or `/a/{application_id}/v1/live` with `X-Dodo-Route`. Preserve the authorization and session headers. The native OpenAI Realtime endpoint stays at `/v1/realtime`.
2. Allow active calls to finish. Apply the normal migrations, including `20261230000100_add_gpt_live_backend`, before starting the new version. The new field starts empty. Configure a separately billed backend explicitly for GPT-Live routes that receive functions.
3. Switch clients and check the WebSocket upgrade, `setupComplete`, reply audio and the resulting conversation log. A provider test can incur charges. Check that the edge forwards upgrade headers on both new paths.
4. Refresh MCP discovery. Confirm `tools/list` exposes `gpt_live_backend` on `replay_voice_session` and `get_guide` mentions `gemini-live-duplex-1`. These checks make no model calls.

If you roll back to a release that predates `/v1/live`, restore the previous client URL and a compatible routing step together. A transcript checkpoint cannot be restored by a version without checkpoint support.

## Security checks

The **Security scans** workflow checks the current checkout for secrets with Gitleaks, the Hex lockfile with MixAudit and the website lockfile with npm audit. Review the run summary and individual step logs on pull requests to main. Findings are advisory on PRs. Monday and manual runs fail if a scan reports findings or cannot finish. Release and deployment workflows run independently.

Serve the dashboard over HTTPS and verify that the edge preserves `Secure` on both session and remember-me cookies. Check the public HTTPS response for your HSTS policy.

## Build the release

On a build machine compatible with the target operating system and architecture, run the following from the repository root. The release includes Erlang's runtime.

```bash
export MIX_ENV=prod
mix deps.get --only prod
mix compile
mix assets.deploy
mix release
```

## Start a new installation

Place the unpacked release on the target host and make PostgreSQL reachable. Set the runtime environment for the migration process and the application service. Generate `SECRET_KEY_BASE` once with `mix phx.gen.secret` on the build machine, store it with the service's secrets, and reuse it across restarts. Set `PHX_SERVER=true` to start the HTTP listener. [Production environment variables](/docs/self-hosting/#production-environment-variables).

From the unpacked release directory, migrate the database before starting the server.

```bash
bin/dodo_router eval 'DodoRouter.Release.migrate()'
bin/dodo_router start
```

Check `GET /api/version` for the running version and `GET /health` for readiness. A healthy instance returns `200` with `{"status":"ok"}`. The endpoint returns `503` while the application is draining or the database is unavailable.

## GitHub Actions and Tailscale

The app and website deployment workflows use `tailscale/github-action@v4` with
the existing `TS_OAUTH_CLIENT_ID`, `TS_OAUTH_SECRET`, and `tag:github`. The OAuth
client needs permission to create auth keys for that tag, as described in the
[action's setup instructions](https://github.com/tailscale/github-action).

The older v2 action installs Tailscale 1.42.0, whose OAuth support requires an
experimental environment flag. On runners where `sudo -E` does not preserve
the environment, it exits with `oauth authkeys are in experimental status`
before authenticating. Use v4's newer client; rotating credentials does not
repair a missing environment flag.

After merging a workflow correction, start a fresh run from the updated branch.
GitHub's **Re-run jobs** uses the original commit and therefore the old workflow.
Website documentation changes on `main` automatically start **Deploy Website**;
workflow-only changes require its **Run workflow** action.

The **Build & Release** workflow publishes with `GITHUB_TOKEN`, whose release
event does not trigger another workflow. Open **Deploy to Production** on
`main` and choose **Run workflow**. Leave the version blank to deploy the
stable release GitHub marks **Latest**. You can start the deploy as soon as
you merge. It waits up to five minutes for the build of the selected `main`
commit before looking up the release. If production already serves the
target version, a normal deploy skips installation and verifies health and the live MCP catalog. To target
a specific published release, enter its version with or without the `v`
prefix. Leave **Force full install** disabled for a normal hot upgrade.
Enable it when required by an OTP/ERTS change or when crossing the Decimal
2 to 3 or Hackney 1 to 4 upgrade. Those dependency transitions require a
restart. Schedule a maintenance window and expect a brief interruption.
If a selected or intermediate release carries the `full-install-required`
marker, deployment stops before migrations or installation unless you
explicitly select **Force full install**. The build also marks releases
when it cannot download the previous archive to generate upgrade instructions.
Rerun with **Force full install** to install the target version directly.
Later releases can use hot upgrades again. Confirm the running version
at `GET /api/version` and health at `GET /health` after deployment.

The MCP catalog embeds the agent guide and tool definitions at compile time.
The release generator compares module names across changed files. Renaming a LiveView module removes the old module and adds the new one. Rollback reverses those steps. Moving a file while keeping its module name reloads the existing module.

The release generator reloads `DodoRouter.MCP.Tools` on every hot upgrade
and downgrade. After the health check, deployment uses release RPC to compare
the running version and loaded catalog module with the target release on disk.
A mismatch or unavailable RPC fails verification. Check the running node and
upgrade instructions before retrying. A same-version deploy checks the
loaded code without reinstalling it. After a successful check, refresh
`tools/list` and read `get_guide` in your MCP client.

OAuth configuration caches are cleared during the application's hot-upgrade
configuration callback. After an OAuth policy update, check
`/.well-known/oauth-authorization-server` for the new advertised methods; they
must agree with registration and token exchange. For the Claude registration
fix, the list is `client_secret_basic`, `client_secret_post`, and `none`.
Previously broken confidential clients need a fresh registration: remove and
re-add the connector after upgrading.

## Upgrading MCP authorization

The AttestoPhoenix 2 to 5 transition requires **Force full install**.
Back up PostgreSQL and schedule downtime. Drain any additional instances
and stop all OAuth writers before applying the eight migrations from
`20261211212915` through `20261211212925`. The deploy workflow stops the
managed service before running pending OAuth migrations with the new
release. Do not run a mixed-version cluster. If migration fails, keep the
service stopped while investigating. Some schema changes cannot be safely
reversed after new tokens have been issued.

Keep the issuer, audience, OAuth signing key and `SECRET_KEY_BASE` stable.
The last value also derives the key for encrypted refresh retry state.
After startup, verify discovery, registration, consent, a tool call and a
token refresh. Old access tokens remain valid until expiry. Clients then
[reconnect once](/docs/agent-access/#reconnecting-after-the-oauth-upgrade).
Leave older refresh tokens without issuer bindings unmodified.

## Upgrading to multiple router API keys

For migration `20260925222451_create_router_api_keys`, stop all application instances, run migrations, then start the new release. This transition needs a restart rather than a hot or rolling upgrade: the old release can create or regenerate a key after the migration has copied the existing credentials, leaving the new key out of the new table.

Existing credentials are preserved as keys named **Default**. Once the new release is running, additional keys can be created and revoked independently. Do not roll back to a single-key release after managing keys: it cannot authenticate additional keys and its legacy router columns do not reflect revocations.
