# Anthropic Enterprise Per-Seat + 3P Inference — File / Hook Mode (`enterprise-hooks`)

> **Supported Modes: Anthropic Enterprise Per-Seat (`claude login`) AND 3P Inference (No Local Proxy)**
> Use this directory when developers sign in with their own **Anthropic Enterprise / Claude.ai seat (`claude login`)**
> and you want Prisma AIRS AI Gateway JWT authentication (`x-portkey-api-key`) **without running a local background
> proxy**. Also works for 3P inference (Bedrock, Vertex, Foundry) through the same gateway.
>
> Prefer keeping JWTs strictly in memory with instant HTTP `498` fail-fast? See
> **[../enterprise-proxy/README.md](../enterprise-proxy/README.md)**.

Inspired by the file mode in
[thresh97/aigw-claude-code-native-login](https://github.com/thresh97/aigw-claude-code-native-login), this folder
provides zero-dependency hook scripts (**Python 3 stdlib** on macOS/Linux; **native PowerShell 5.1/7+** on Windows)
that reuse the token helpers from **[../3p-auth-code-pkce/](../3p-auth-code-pkce/)** or
**[../3p-device-flow/](../3p-device-flow/)**.

## How it works

```text
User submits prompt
  │
  ▼
UserPromptSubmit hook (`run-hook precheck`)
  ├── JWT in settings.json still valid? ──► exit 0 immediately (no delay)
  ├── JWT expiring/missing? ──► calls tok / aigw-token-pkce ──► writes x-portkey-api-key to settings.json ──► waits 3 s for Claude Code reload
  └── Signed out? ──► writes `x-portkey-api-key: expired` & blocks prompt (prevents 4-min Anthropic 401 loop)
  │
  ▼
Claude Code (native `claude login` — NO apiKeyHelper)
  │  Authorization: Bearer <anthropic-oauth-token>
  │  x-portkey-api-key: <idp-jwt>   (from env.ANTHROPIC_CUSTOM_HEADERS)
  ▼
https://<gateway-host>  (Prisma AIRS AI Gateway)
  ├── validates x-portkey-api-key (IdP JWT) & logs user attribution
  └── forwards Authorization + anthropic-beta to api.anthropic.com (or routes to 3P provider)
```

If the gateway rejects a token mid-turn (e.g. key rotation or revocation), the **`StopFailure` hook**
(`run-hook stop-failure`) refreshes `x-portkey-api-key` in `settings.json` and prompts the user to retry.

### Trade-offs vs. `enterprise-proxy/`
- **Pros:** No local background proxy service or open loopback port; works on multi-user machines.
- **Cons:** The short-lived JWT is written to `settings.json` on disk; on-demand renewal pauses ~3 s for Claude Code to
  hot-reload `settings.json` (can be avoided by running `run-hook sync` periodically via cron / launchd / Task
  Scheduler).

## Files

| File | What it is |
|---|---|
| `aigw-hook` | macOS/Linux hook script (Python 3 stdlib only): `precheck`, `stop-failure`, `sync`. |
| `aigw-hook.ps1` / `aigw-hook.cmd` | Native Windows hook script (PowerShell 5.1 / 7+) and `.cmd` shim. |
| `run-hook` / `run-hook.ps1` / `run-hook.cmd` | Optional wrappers setting `AIGW_TOKEN_HELPER` and `AIGW_CLAUDE_SETTINGS` so hook commands in `settings.json` stay short. |
| `passthrough-config.example.json` | Example Prisma AIRS / Portkey gateway routing config forwarding `authorization` and `anthropic-beta` to Anthropic. |
| `settings.example.json` | macOS/Linux Claude Code settings template (`ANTHROPIC_BASE_URL` + `UserPromptSubmit` & `StopFailure` hooks; **no `apiKeyHelper`**). |
| `settings.windows.example.json` | Windows Claude Code settings template (uses Git Bash `$LOCALAPPDATA` + `powershell.exe -File .../run-hook.ps1`; **no `apiKeyHelper`**). |

## 1. Prerequisites

1. **Gateway & IdP JWT setup:** Complete the shared gateway setup in **[../README.md](../README.md)** and configure a
   working token helper in either **[../3p-auth-code-pkce/](../3p-auth-code-pkce/)** or
   **[../3p-device-flow/](../3p-device-flow/)**. Verify `tok login` and `tok status` return a valid JWT first.
2. **Gateway passthrough config:** Create a routing config in Strata Cloud Manager using
   [passthrough-config.example.json](passthrough-config.example.json) and set it as your workspace's **User API Key
   Configuration**.
3. **Gateway accepts JWT in `x-portkey-api-key`:** Confirm your gateway validates the IdP JWT in `x-portkey-api-key`
   while forwarding `Authorization: Bearer` downstream.

## 2. Install & Configure

### macOS / Linux
1. Install `aigw-hook` and `run-hook` (keep them in the same folder), then edit `run-hook` to point `AIGW_TOKEN_HELPER`
   at your configured `tok` wrapper:
   ```bash
   install -m 755 aigw-hook /usr/local/bin/aigw-hook
   install -m 755 run-hook /usr/local/bin/run-hook
   ```
2. Copy [settings.example.json](settings.example.json) into `~/.claude/settings.json` and fill in `ANTHROPIC_BASE_URL`.
3. Sign in to your IdP and prime `settings.json`:
   ```bash
   /usr/local/bin/tok login
   /usr/local/bin/run-hook sync
   ```

### Windows (native PowerShell)
1. Copy the scripts into the same `%LOCALAPPDATA%\aigw-token-pkce\bin` folder as your PKCE token helper (or
   `%LOCALAPPDATA%\aigw-token\bin` if using Device Flow, or `C:\ProgramData\aigw-token-pkce` machine-wide) and confirm
   `AIGW_TOKEN_HELPER` and `AIGW_CLAUDE_SETTINGS` in `run-hook.ps1`:
   ```powershell
   $dest = "$env:LOCALAPPDATA\aigw-token-pkce\bin"
   New-Item -ItemType Directory -Force $dest | Out-Null
   Copy-Item aigw-hook.ps1, aigw-hook.cmd, run-hook.ps1, run-hook.cmd $dest
   ```
   *(If you are testing with a project `.claude\settings.local.json` instead of `%USERPROFILE%\.claude\settings.json`,
   update `AIGW_CLAUDE_SETTINGS` in `run-hook.ps1` to point at that `settings.local.json`.)*
2. Copy [settings.windows.example.json](settings.windows.example.json) into `%USERPROFILE%\.claude\settings.json` (or
   your project's `.claude\settings.local.json`) and fill in `ANTHROPIC_BASE_URL`.
   *(Claude Code executes hook commands via Git Bash `/usr/bin/bash` on Windows, so the template uses `$LOCALAPPDATA`
   rather than `%LOCALAPPDATA%`—`%...` triggers Bash job-control `fg: no job control`.)*
3. *(Optional — first prompt also signs in automatically via `UserPromptSubmit`)* Sign in to your IdP and prime
   `settings.json` upfront to verify:
   ```powershell
   & "$env:LOCALAPPDATA\aigw-token-pkce\bin\tok.cmd" login
   & "$env:LOCALAPPDATA\aigw-token-pkce\bin\run-hook.cmd" sync
   ```

- **Do NOT set `apiKeyHelper`, `ANTHROPIC_API_KEY`, or `ANTHROPIC_AUTH_TOKEN` for Anthropic Enterprise per-seat
  users** — removing them lets Claude Code use its native **`claude login`** (Anthropic Enterprise per-seat OAuth).
- **Pure-3P-only users (no Anthropic Enterprise seat):** If a user has no Anthropic account and only routes to 3P
  providers (Bedrock / Vertex / Foundry), add `"ANTHROPIC_API_KEY": "gateway-managed"` in `settings.json` `env` so
  Claude Code skips `/login`—the gateway still authenticates via `x-portkey-api-key` and injects its own provider
  catalog credentials upstream.
- **Selecting provider / config (`x-portkey-provider` / `x-portkey-config`):**
  - If **Block Inline Configurations** is **ON** in Strata Cloud Manager, leave these unset—the gateway applies the
    workspace's **User API Key Configuration** automatically.
  - If **Block Inline Configurations** is **OFF**, `aigw-hook` updates **only** the `x-portkey-api-key:` line in
    `ANTHROPIC_CUSTOM_HEADERS` and preserves all other lines, e.g.:
    - Enterprise passthrough: `"ANTHROPIC_CUSTOM_HEADERS": "x-portkey-api-key: expired\nx-portkey-provider: anthropic"`
    - 3P catalog provider: `"ANTHROPIC_CUSTOM_HEADERS": "x-portkey-api-key: expired\nx-portkey-provider: @<provider_name>"`
      (or `x-portkey-config: <config-id>`)

## 3. Verify

1. Start `claude` and run `/login` to sign in with your **Anthropic Enterprise** account (once).
2. Send a prompt—`UserPromptSubmit` checks `x-portkey-api-key`, renews it automatically when within
   `AIGW_REFRESH_MARGIN` seconds of expiry, and lets the request proceed.
3. In **Strata Cloud Manager → AI Security → AI Gateway → Observability → Logs**, confirm requests show your IdP user
   (`email_id`) and `auth_type=JWT`.

## Environment Variables

| Variable | Meaning | Default |
|---|---|---|
| `AIGW_TOKEN_HELPER` | Path to your configured `tok` / `tok.cmd` (or `aigw-token-pkce` / `aigw-token`) | *(required)* |
| `AIGW_CLAUDE_SETTINGS` | Path to Claude Code `settings.json` | `~/.claude/settings.json` / `%USERPROFILE%\.claude\settings.json` |
| `AIGW_JWT_HEADER` | Header name managed inside `env.ANTHROPIC_CUSTOM_HEADERS` | `x-portkey-api-key` |
| `AIGW_REFRESH_MARGIN` | Renew when fewer than N seconds remain on the JWT | `60` |
| `AIGW_SETTINGS_SETTLE` | Seconds to sleep after updating `settings.json` in `precheck` | `3` |
| `AIGW_SENTINEL` | Placeholder written when no valid JWT can be obtained | `expired` |

## Troubleshooting

| Symptom | Fix |
|---|---|
| Prompt blocked with `AI Gateway sign-in required` | Run `tok login` (or `tok.cmd login`), then resend your prompt |
| Downstream Anthropic returns `x-api-key missing or invalid` | Make sure `apiKeyHelper` is **removed** from `settings.json`, run `/login` in Claude Code, and confirm your gateway passthrough config includes `"forward_headers": ["authorization", "anthropic-beta"]` |
| First prompt after expiry still hits a gateway `401` | Increase `AIGW_SETTINGS_SETTLE` (e.g. `4` or `5` s) or run `run-hook sync` on a background timer ahead of expiry |
| Hooks not running | Confirm `hooks.UserPromptSubmit` and `hooks.StopFailure` are in your active `settings.json` and that `run-hook` / `run-hook.cmd` is executable at the configured path |
