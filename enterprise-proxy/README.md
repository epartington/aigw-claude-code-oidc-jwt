# Anthropic Enterprise Per-Seat + 3P Inference — Local Proxy Mode (`enterprise-proxy`)

> **Supported Modes: Anthropic Enterprise Per-Seat (`claude login`) AND 3P Inference (Local Loopback Proxy)**
> Use this directory when developers sign in with their own **Anthropic Enterprise / Claude.ai seat (`claude login`)**
> and you want requests governed, attributed, and guarded by the Prisma AIRS AI Gateway using short-lived IdP JWTs
> (Entra ID, Okta, PingOne, Idira)—without overwriting Anthropic's OAuth token. Also works for 3P inference
> (Bedrock, Vertex, Foundry) through the same gateway.
>
> Prefer a **no-proxy** setup using Claude Code hooks instead of a local background service? See
> **[../enterprise-hooks/README.md](../enterprise-hooks/README.md)**.

Inspired by [thresh97/aigw-claude-code-native-login](https://github.com/thresh97/aigw-claude-code-native-login), this
folder provides a lightweight, zero-dependency local loopback proxy (**Python 3 stdlib** on macOS/Linux; **native
PowerShell 5.1/7+** on Windows) that reuses the token helpers from **[../3p-auth-code-pkce/](../3p-auth-code-pkce/)**
or **[../3p-device-flow/](../3p-device-flow/)**.

## How it works

```text
Claude Code (native `claude login` — NO apiKeyHelper)
  │  Authorization: Bearer <anthropic-oauth-token>
  ▼
http://127.0.0.1:8787  (aigw-proxy)
  │  calls tok / aigw-token-pkce / aigw-token (caches JWT in memory)
  │  injects:    x-portkey-api-key: <idp-jwt>
  │  preserves:  Authorization: Bearer <anthropic-oauth-token> + anthropic-beta
  ▼
https://<gateway-host>  (Prisma AIRS AI Gateway)
  ├── validates x-portkey-api-key (IdP JWT) & logs user attribution
  ├── Anthropic Enterprise seat: forwards Authorization + anthropic-beta to api.anthropic.com
  └── 3P inference: applies gateway's upstream Bedrock / Vertex / Foundry credentials
```

### Why HTTP `498` Fail-Fast Matters
When Claude Code is signed in via `claude login` and receives HTTP **`401`**, it assumes its *Anthropic* OAuth token
expired and enters a ~4-minute, 13-attempt Anthropic OAuth refresh loop. To prevent that:
- If the proxy has no usable IdP JWT (e.g. you haven't signed in to your IdP yet), it immediately answers **HTTP `498`**
  so Claude Code stops after 1 attempt and displays the message without touching your Anthropic login.
- If the gateway returns `401` with a gateway/JWT error (`Invalid API Key`, `JWT`, `No matching key`), the proxy
  refreshes the JWT once and retries; if still rejected, it returns **HTTP `498`**.
- Real Anthropic `401` responses pass through untouched so Claude Code can refresh your Anthropic OAuth session normally.

## Files

| File | What it is |
|---|---|
| `aigw-proxy` | macOS/Linux local loopback proxy (Python 3 stdlib only, `ThreadingHTTPServer`, full SSE streaming). |
| `aigw-proxy.ps1` / `aigw-proxy.cmd` | Native Windows local loopback proxy (PowerShell 5.1 / 7+, `System.Net.HttpListener` via HTTP.sys, full SSE streaming). |
| `run-proxy` / `run-proxy.ps1` / `run-proxy.cmd` | Optional launcher wrappers setting `AIGW_UPSTREAM_URL`, `AIGW_TOKEN_HELPER`, and `AIGW_PROXY_PORT`. |
| `passthrough-config.example.json` | Example Prisma AIRS / Portkey gateway routing config forwarding `authorization` and `anthropic-beta` to Anthropic. |
| `settings.example.json` | Claude Code settings template (**no `apiKeyHelper`**, points `ANTHROPIC_BASE_URL` at `http://127.0.0.1:8787`). |

## 1. Prerequisites

1. **Gateway & IdP JWT setup:** Complete the shared gateway setup in **[../README.md](../README.md)** and configure a
   working token helper in either **[../3p-auth-code-pkce/](../3p-auth-code-pkce/)** (recommended for desktops) or
   **[../3p-device-flow/](../3p-device-flow/)**. Verify `tok login` and `tok status` return a valid JWT first.
2. **Gateway passthrough config:** In Strata Cloud Manager, create a routing config using
   [passthrough-config.example.json](passthrough-config.example.json) (forwarding `authorization` and `anthropic-beta`
   to `anthropic`) and set it as your workspace's **User API Key Configuration** (or target it per request).
3. **Gateway accepts JWT in `x-portkey-api-key`:** Confirm your Prisma AIRS / Portkey gateway validates the IdP JWT
   in `x-portkey-api-key` while passing `Authorization: Bearer` downstream.

## 2. Configure & Run the Proxy

### macOS / Linux
1. Edit `run-proxy` with your gateway URL and the path to your configured `tok` wrapper:
   ```bash
   export AIGW_UPSTREAM_URL="https://<gateway-host>"
   export AIGW_TOKEN_HELPER="/usr/local/bin/tok"   # from 3p-auth-code-pkce/ or 3p-device-flow/
   export AIGW_PROXY_PORT="8787"
   ```
2. Sign in to your IdP once (if not already cached) and start the proxy:
   ```bash
   /usr/local/bin/tok login
   ./run-proxy
   ```

### Windows (native PowerShell)
1. Edit `run-proxy.ps1` with your gateway URL and the path to your configured `tok.cmd`:
   ```powershell
   $env:AIGW_UPSTREAM_URL = 'https://<gateway-host>'
   $env:AIGW_TOKEN_HELPER = "$env:LOCALAPPDATA\aigw-token-pkce\bin\tok.cmd"
   $env:AIGW_PROXY_PORT = '8787'
   ```
2. Sign in to your IdP once and start the proxy:
   ```powershell
   & "$env:LOCALAPPDATA\aigw-token-pkce\bin\tok.cmd" login
   .\run-proxy.cmd
   ```

## 3. Configure Claude Code

Copy [settings.example.json](settings.example.json) into `~/.claude/settings.json` (macOS/Linux) or
`%USERPROFILE%\.claude\settings.json` (Windows):

```json
{
  "env": {
    "ANTHROPIC_BASE_URL": "http://127.0.0.1:8787"
  }
}
```

- **Do NOT set `apiKeyHelper`, `ANTHROPIC_API_KEY`, or `ANTHROPIC_AUTH_TOKEN` for Anthropic Enterprise per-seat
  users** — removing them lets Claude Code use its native **`claude login`** (Anthropic Enterprise per-seat OAuth).
- **Pure-3P-only users (no Anthropic Enterprise seat):** If a user has no Anthropic account and only routes to 3P
  providers (Bedrock / Vertex / Foundry), add `"ANTHROPIC_API_KEY": "gateway-managed"` in `settings.json` `env` so
  Claude Code skips `/login`—the gateway still authenticates via `x-portkey-api-key` and injects its own provider
  catalog credentials upstream.
- **Optional per-user loopback secret:** On shared machines, set `AIGW_PROXY_SECRET="<random-secret>"` on the proxy and
  add `"ANTHROPIC_CUSTOM_HEADERS": "x-aigw-proxy-secret: <random-secret>"` to Claude Code's `env`.
- **Selecting provider / config (`x-portkey-provider` / `x-portkey-config`):**
  - If **Block Inline Configurations** is **ON** in Strata Cloud Manager, leave these unset—the gateway applies the
    workspace's **User API Key Configuration** automatically.
  - If **Block Inline Configurations** is **OFF**, `aigw-proxy` forwards any `ANTHROPIC_CUSTOM_HEADERS` untouched, e.g.:
    - Enterprise passthrough: `"ANTHROPIC_CUSTOM_HEADERS": "x-portkey-provider: anthropic"`
    - 3P catalog provider: `"ANTHROPIC_CUSTOM_HEADERS": "x-portkey-provider: @<provider_name>"` (or
      `"x-portkey-config: <config-id>"`)

## 4. Verify

1. With `run-proxy` (or `run-proxy.cmd`) running, start `claude`.
2. Run `/login` inside Claude Code and sign in with your **Anthropic Enterprise** account (once).
3. Send a prompt—the proxy terminal logs `[aigw-proxy] POST /v1/messages -> 200` and streams the response.
4. In **Strata Cloud Manager → AI Security → AI Gateway → Observability → Logs**, confirm the request is attributed to
   your IdP user (`email_id`) with `auth_type=JWT`.

## Environment Variables

| Variable | Meaning | Default |
|---|---|---|
| `AIGW_UPSTREAM_URL` | AI Gateway base URL (`https://<gateway-host>`) | *(required)* |
| `AIGW_TOKEN_HELPER` | Path to your configured `tok` / `tok.cmd` (or `aigw-token-pkce` / `aigw-token`) | *(required)* |
| `AIGW_PROXY_PORT` | Loopback port on `127.0.0.1` | `8787` |
| `AIGW_JWT_HEADER` | Header name used to send the IdP JWT to the gateway | `x-portkey-api-key` |
| `AIGW_REFRESH_MARGIN` | Refresh in-memory JWT when fewer than N seconds remain | `60` |
| `AIGW_PROXY_SECRET` | Optional shared secret required in `x-aigw-proxy-secret` | *(unset)* |
| `AIGW_UPSTREAM_TIMEOUT` | Upstream socket timeout in seconds | `300` |

## Troubleshooting

| Symptom | Fix |
|---|---|
| `498 Gateway Token Required: AI Gateway JWT unavailable` | Your IdP session isn't signed in or expired; run `tok login` (or `tok.cmd login`) and retry |
| Downstream Anthropic returns `x-api-key missing or invalid` | Make sure `apiKeyHelper` is **removed** from Claude Code settings, run `/login` in Claude Code, and confirm your gateway passthrough config includes `"forward_headers": ["authorization", "anthropic-beta"]` |
| `498` after gateway rejected JWT | Check `tok status` (verify `portkey_workspace`, `portkey_oid` on SaaS, `scopes: completions.write`) and verify your gateway accepts JWTs in `x-portkey-api-key` |
| Claude Code cannot connect to `http://127.0.0.1:8787` | Confirm `run-proxy` / `run-proxy.cmd` is running and listening on the same port as `ANTHROPIC_BASE_URL` |
