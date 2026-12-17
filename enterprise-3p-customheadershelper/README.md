# Anthropic Enterprise Per-Seat + 3P Inference — `customHeadersHelper` Mode (`enterprise-3p-customheadershelper`)

> **Supported Modes: Anthropic Enterprise Per-Seat (`claude login`) AND 3P Inference (Requires Claude Code v2.1.341+)**
> Uses Claude Code's native
> **[`customHeadersHelper`](https://code.claude.com/docs/en/settings-reference#customheadershelper)** setting to inject
> the short-lived IdP JWT into `x-portkey-api-key` **in memory**, while leaving native **`claude login`**
> (`Authorization: Bearer` + `anthropic-beta`) untouched.
>
> - **1 script per OS + 1 shared `config.json`** (`aigw-token-pkce` on macOS/Linux; `aigw-token-pkce.ps1` + `.cmd` on Windows)
> - **No local proxy, no hooks, no `settings.json` rewrites, no wrapper scripts**
> - **100% immutable `managed-settings.json`** for enterprise MDM rollouts (and sign `aigw-token-pkce.ps1` once—never edit it for tenant config)
> - **Works for both Anthropic Enterprise per-seat passthrough AND 3P inference** (Bedrock, Vertex, Foundry)
>
> On Claude Code **< v2.1.341**? Use **[../enterprise-proxy/](../enterprise-proxy/)** or
> **[../enterprise-hooks/](../enterprise-hooks/)**.

**100% self-contained** with zero external dependencies (**Python 3 stdlib** on macOS/Linux; **native PowerShell
5.1/7+** on Windows).

## How it works

```text
Claude Code v2.1.341+ (native `claude login` — NO apiKeyHelper, NO hooks, NO proxy)
  │  calls customHeadersHelper (`aigw-token-pkce headers`)
  │  reads adjacent `config.json` (or env vars) & caches IdP token per user
  │  receives JSON on stdout:  {"x-portkey-api-key": "<idp-jwt>"}
  │  caches headers in memory (auto-refreshes before JWT exp, on TTL, or on 401/403)
  │
  │  Authorization: Bearer <anthropic-oauth-token>   (from `claude login`)
  │  anthropic-beta: oauth-2025-04-20,...            (from `claude login`)
  │  x-portkey-api-key: <idp-jwt>                    (from customHeadersHelper)
  ▼
https://<gateway-host>  (Prisma AIRS AI Gateway)
  ├── validates x-portkey-api-key (IdP JWT) & logs user attribution (`email_id`)
  ├── Anthropic Enterprise seat: forwards Authorization + anthropic-beta to api.anthropic.com
  └── 3P inference: injects gateway's upstream Bedrock / Vertex / Foundry credentials
```

### Automatic Refresh & Timeout Rules (Claude Code `customHeadersHelper`)
Claude Code caches the JSON headers in memory and reruns `customHeadersHelper` automatically when:
1. The cached headers are older than **5 minutes** (or `CLAUDE_CODE_CUSTOM_HEADERS_HELPER_TTL_MS`),
2. A **JWT in the headers expires within 30 seconds** (and had >30 s remaining when printed), or
3. A request fails with **`401` or `403`** (Claude Code retries the request once if the refreshed headers differ).

> **30-second timeout & failure note:** Claude Code fails `customHeadersHelper` if it exits non-zero or takes longer
> than **30 seconds**. On a first-run / expiring-JWT / `401` / `403` failure, Claude Code sends the request **without**
> the helper's headers and shows the error in `/status`.
> - `aigw-token-pkce headers` caps `AIGW_LOGIN_TIMEOUT` to `25` s so interactive login exits cleanly before the 30 s
>   cutoff.
> - If your IdP requires slow interactive MFA (>25 s), run `aigw-token-pkce login` (or `aigw-token-pkce.cmd login`)
>   once in a terminal before launching `claude`.

## Files

| File | What it is |
|---|---|
| `aigw-token-pkce` | macOS/Linux all-in-one PKCE helper (Python 3 stdlib, direct `#!/usr/bin/python3` shebang): `headers`, `desktop`, `token`, `login`, `status`, `logout`, optional `--config <path>`. |
| `aigw-token-pkce.ps1` / `aigw-token-pkce.cmd` | Native Windows all-in-one PKCE helper (PowerShell 5.1/7+, `System.Net.HttpListener`) and `.cmd` shim. |
| `config.example.json` | Shared OS-agnostic IdP config template (`OIDC_ISSUER`, `OIDC_CLIENT_ID`, `OIDC_SCOPE`, `AIGW_JWT_HEADER`). Copy to `config.json` alongside the script. |
| `passthrough-config.example.json` | Example Prisma AIRS / Portkey gateway routing config forwarding `authorization` and `anthropic-beta` to Anthropic. |
| `settings.example.json` | macOS/Linux Claude Code settings template (`customHeadersHelper` + `ANTHROPIC_BASE_URL`; **no `apiKeyHelper`**). |
| `settings.windows.example.json` | Windows Claude Code settings template (uses `"\"%LOCALAPPDATA%\\aigw-token-pkce\\bin\\aigw-token-pkce.cmd\" headers"` via `cmd.exe`). |
| `ENTERPRISE-DEPLOYMENT.md` | Fleet & MDM rollout guide (Jamf/Kandji `.pkg`, Intune `.intunewin`, `managed-settings.json`, ACLs, single-script code signing, phased rollout). |

## 1. Prerequisites

1. **Claude Code v2.1.341 or later** (`claude --version`).
2. **Gateway & IdP OIDC app setup:** Complete the shared Strata Cloud Manager gateway setup in
   **[../README.md](../README.md)** and register a public OIDC app in your IdP with redirect URIs
   `http://127.0.0.1:8126/callback`, `http://127.0.0.1:8127/callback`, `http://127.0.0.1:8128/callback` (full per-IdP
   click-by-click setup steps are also in [../3p-auth-code-pkce/README.md](../3p-auth-code-pkce/README.md)):

   | IdP | `OIDC_ISSUER` | `OIDC_SCOPE` | Recommended `TTL_MS` |
   |---|---|---|---|
   | **Microsoft Entra ID** | `https://login.microsoftonline.com/<tenant-id>/v2.0` | `openid profile offline_access api://<client-id>/completions.write` | `3000000` (~50 min) |
   | **Okta** | `https://<your-okta-domain>/oauth2/default` | `openid profile offline_access` | `600000` (10 min) |
   | **PingOne** | `https://auth.pingone.com/<environment-id>/as` | `openid profile completions.write` | `3000000` (~50 min) |
   | **Idira (CyberArk)** | `https://<your-tenant>.id.cyberark.cloud/<app-id>/` | `openid profile completions.write` | `600000` (10 min) |

3. **Gateway passthrough config:** In Strata Cloud Manager, create a routing config using
   [passthrough-config.example.json](passthrough-config.example.json) and set it as your workspace's **User API Key
   Configuration**.
4. **Gateway accepts JWT in `x-portkey-api-key`:** Confirm your gateway validates the IdP JWT in `x-portkey-api-key`
   while forwarding `Authorization: Bearer` downstream.

## 2. Install & Configure

### macOS / Linux
1. Install `aigw-token-pkce` and `config.json` into `/usr/local/bin` (or `~/.local/bin` per-user, or `/opt/aigw/bin`
   for MDM), then edit `config.json` with your `OIDC_ISSUER`, `OIDC_CLIENT_ID`, and `OIDC_SCOPE`:
   ```bash
   install -m 755 aigw-token-pkce /usr/local/bin/aigw-token-pkce
   install -m 644 config.example.json /usr/local/bin/config.json
   ```
   *(Token cache is stored per-user in `~/.cache/aigw-token-pkce`, so the install directory can be read-only.)*
2. Sign in once and verify `headers` prints valid JSON:
   ```bash
   /usr/local/bin/aigw-token-pkce login
   /usr/local/bin/aigw-token-pkce status
   /usr/local/bin/aigw-token-pkce headers
   # {"x-portkey-api-key":"eyJ..."}
   ```
3. Copy [settings.example.json](settings.example.json) into `~/.claude/settings.json` and fill in `ANTHROPIC_BASE_URL`
   *(for per-user `~/.local/bin`, set `"customHeadersHelper": "$HOME/.local/bin/aigw-token-pkce headers"`; for MDM
   fleet rollout using `/opt/aigw/bin` + `managed-settings.json`, see [ENTERPRISE-DEPLOYMENT.md](ENTERPRISE-DEPLOYMENT.md))*:
   - **Scope note:** `customHeadersHelper` is **User or Managed scope only**—Claude Code ignores it in `.claude/settings.json`
     and `.claude/settings.local.json`. For isolated testing, use `CLAUDE_CONFIG_DIR=/tmp/claude-test` with
     `settings.json` inside that directory.

### Windows (native PowerShell)
1. Copy `aigw-token-pkce.ps1`, `aigw-token-pkce.cmd`, and `config.example.json` (as `config.json`) into
   `%LOCALAPPDATA%\aigw-token-pkce\bin` (or `C:\Program Files\aigw\bin` for MDM), then edit `config.json` with your
   `OIDC_ISSUER`, `OIDC_CLIENT_ID`, and `OIDC_SCOPE`:
   ```powershell
   $dest = "$env:LOCALAPPDATA\aigw-token-pkce\bin"
   New-Item -ItemType Directory -Force $dest | Out-Null
   Copy-Item aigw-token-pkce.ps1, aigw-token-pkce.cmd $dest
   Copy-Item config.example.json (Join-Path $dest 'config.json')
   ```
   *(Token cache is stored per-user in `%LOCALAPPDATA%\aigw-token-pkce`, so the install directory can be read-only.)*
2. Sign in once and verify `headers` prints valid JSON:
   ```powershell
   & "$env:LOCALAPPDATA\aigw-token-pkce\bin\aigw-token-pkce.cmd" login
   & "$env:LOCALAPPDATA\aigw-token-pkce\bin\aigw-token-pkce.cmd" status
   & "$env:LOCALAPPDATA\aigw-token-pkce\bin\aigw-token-pkce.cmd" headers
   # {"x-portkey-api-key":"eyJ..."}
   ```
3. Copy [settings.windows.example.json](settings.windows.example.json) into `%USERPROFILE%\.claude\settings.json` and
   fill in `ANTHROPIC_BASE_URL` *(for MDM fleet rollout using `C:\Program Files\aigw\bin` +
   `C:\Program Files\ClaudeCode\managed-settings.json`, see [ENTERPRISE-DEPLOYMENT.md](ENTERPRISE-DEPLOYMENT.md))*.
   - **Scope note:** `customHeadersHelper` is **User or Managed scope only**—Claude Code ignores it in project
     `.claude\settings.json` or `.claude\settings.local.json`. For isolated testing without touching your main profile,
     set `$env:CLAUDE_CONFIG_DIR = "$env:TEMP\claude-test"` and place `settings.json` inside that folder.
   - **Shell & quoting note:** On Windows, `customHeadersHelper` executes via `cmd.exe` (like `apiKeyHelper`), so keep
     the escaped inner quotes and double backslashes in JSON so spaces in paths or usernames work reliably:
     - Per-user: `"customHeadersHelper": "\"%LOCALAPPDATA%\\aigw-token-pkce\\bin\\aigw-token-pkce.cmd\" headers"`
     - MDM fleet: `"customHeadersHelper": "\"C:\\Program Files\\aigw\\bin\\aigw-token-pkce.cmd\" headers"`

### Mode & Routing Options
- **Anthropic Enterprise per-seat users:** Do **NOT** set `apiKeyHelper`, `ANTHROPIC_API_KEY`, or
  `ANTHROPIC_AUTH_TOKEN` — Claude Code uses native **`claude login`**.
- **Pure-3P-only users (no Anthropic Enterprise seat):** Add `"ANTHROPIC_API_KEY": "gateway-managed"` in `settings.json`
  `env` so Claude Code skips `/login`—the gateway still validates `x-portkey-api-key` and injects its own Bedrock /
  Vertex / Foundry credentials upstream.
- **Selecting provider / config (`x-portkey-provider` / `x-portkey-config`):**
  - If **Block Inline Configurations** is **ON** in Strata Cloud Manager (recommended), leave `AIGW_PORTKEY_PROVIDER`
    and `AIGW_PORTKEY_CONFIG` unset—the gateway applies the workspace's **User API Key Configuration** automatically.
  - If **Block Inline Configurations** is **OFF**, add `"AIGW_PORTKEY_PROVIDER": "anthropic"` (or `"@<provider_name>"`
    for a 3P catalog provider, or `"AIGW_PORTKEY_CONFIG": "<config-id>"`) to `config.json` (or `env`).
- **Do NOT also set `ANTHROPIC_CUSTOM_HEADERS` in `managed-settings.json`** if you rely on user-level
  `customHeadersHelper` (Claude Code ignores user-level `customHeadersHelper` when managed settings define
  `ANTHROPIC_CUSTOM_HEADERS`).
- **Per-IdP `CLAUDE_CODE_CUSTOM_HEADERS_HELPER_TTL_MS`:**
  - **Microsoft Entra ID / PingOne** (~60 min JWT): `"3000000"` (~50 min)
  - **Okta / Idira / shorter JWTs**: `"600000"` (10 min) — Claude Code also auto-refreshes when a JWT is within 30 s of
    `exp`.

## 3. Verify

1. Start `claude` and run `/login` to sign in with your **Anthropic Enterprise** account (once).
2. Run `/status` to confirm `customHeadersHelper` succeeded with no errors.
3. Send a prompt and confirm in **Strata Cloud Manager → AI Security → AI Gateway → Observability → Logs** that the
   request shows your IdP user (`email_id`) and `auth_type=JWT`.

## 4. Using the Same Script with Claude Desktop on 3P (`inferenceCredentialHelper`)

The same `aigw-token-pkce` / `aigw-token-pkce.cmd` script also satisfies
[Claude Desktop's credential helper specification](https://claude.com/docs/third-party/claude-desktop/credential-helper)
with zero changes to CLI behavior:

- **Default (no args) → bare token:** Prints only `<idp-jwt>` on stdout (logs to stderr).
- **`desktop` subcommand → JSON token + headers:** Prints `{"token":"<idp-jwt>","headers":{...}}` when
  `AIGW_PORTKEY_PROVIDER` or `AIGW_PORTKEY_CONFIG` is configured (or `{"token":"<idp-jwt>"}` otherwise).
- **`CLAUDE_HELPER_CONTEXT` aware:** Allows interactive browser sign-in only when `CLAUDE_HELPER_CONTEXT` is unset
  (CLI) or `interactive`; for `mid-session-refresh`, `scheduled-task`, `setup-test`, and `background`, attempts silent
  cache/refresh only and exits `1` rather than blocking on browser input.
- **Enterprise Admin Console ready:** Uses direct `#!/usr/bin/python3` (not `#!/usr/bin/env`) on macOS/Linux and installs
  to `C:\Program Files\aigw\bin` (not `Program Files (x86)`) on Windows.

Example cross-platform Claude Desktop configuration (bare token):
```json
{
  "inferenceCredentialHelper": "/opt/aigw/bin/aigw-token-pkce",
  "inferenceCredentialHelperWindows": "C:\\Program Files\\aigw\\bin\\aigw-token-pkce.cmd",
  "inferenceCredentialHelperTtlSec": 3000,
  "inferenceCredentialHelperTimeoutSec": 60,
  "inferenceCredentialHelperSilentRefreshEnabled": true
}
```

| Claude Desktop Key | Purpose |
|---|---|
| `inferenceCredentialHelper` | Full path on macOS/Linux (e.g. `/opt/aigw/bin/aigw-token-pkce`). |
| `inferenceCredentialHelperWindows` | Full path on Windows (e.g. `C:\Program Files\aigw\bin\aigw-token-pkce.cmd`) so one config serves all OSes. |
| `inferenceCredentialHelperArgs` | Optional JSON string array (no `"`, `%`, or control chars): omit for bare token, `["desktop"]` for JSON + headers, or `["--config", "/opt/aigw/bin/prod.json"]` for multi-tenant setups. |
| `inferenceCredentialHelperTtlSec` | Cache lifetime in seconds (`3000` for Entra/PingOne; `600` for Okta/Idira; values `<= 120` skip per-turn expiry checks). |
| `inferenceCredentialHelperTimeoutSec` | Per-run timeout in seconds (default `60`, max `600`; `mid-session-refresh` is capped at `20` s—our `15` s HTTP timeout fits cleanly). |
| `inferenceCredentialHelperSilentRefreshEnabled` | Default `true`; set `false` only if you want an expiry prompt instead of silent mid-session refresh. |

## Configuration Keys (`config.json` or Environment Variables)

Environment variables always override `config.json` (set `AIGW_CONFIG` to load a config file from a custom path).

| Key | Meaning | Default |
|---|---|---|
| `OIDC_ISSUER` | OIDC issuer URL (`.well-known/openid-configuration`) | *(required)* |
| `OIDC_CLIENT_ID` | Public OIDC application client ID | *(required)* |
| `OIDC_SCOPE` | OAuth scopes to request | `openid profile offline_access` |
| `AIGW_JWT_HEADER` | JSON header key for `headers` mode (cannot be `Authorization`, `Host`, `x-api-key`, `If-*`, or `anthropic-*`) | `x-portkey-api-key` |
| `AIGW_PORTKEY_PROVIDER` | Optional `x-portkey-provider` header (`anthropic` or `@<provider_name>`) | *(unset)* |
| `AIGW_PORTKEY_CONFIG` | Optional `x-portkey-config` header | *(unset)* |
| `AIGW_LOGIN_TIMEOUT` | Seconds to wait for browser sign-in (`headers` mode caps at `25` s) | `120` |
| `AIGW_REFRESH_MARGIN` | Renew cached JWT when fewer than N seconds remain | `60` |
| `AIGW_TOKEN_CACHE` | Per-user cache directory | `~/.cache/aigw-token-pkce` / `%LOCALAPPDATA%\aigw-token-pkce` |
| `AIGW_TOKEN_LOG` | Optional one-line-per-run log file (never logs tokens) | *(unset)* |

## Troubleshooting

| Symptom | Fix |
|---|---|
| `customHeadersHelper` ignored | Confirm `claude --version` is **v2.1.341+**, put `customHeadersHelper` in **User** (`~/.claude/settings.json` / `$CLAUDE_CONFIG_DIR/settings.json`) or **Managed** (`managed-settings.json`)—not project `.claude/settings*.json`, ensure `managed-settings.json` does not set `ANTHROPIC_CUSTOM_HEADERS`, and confirm the session provider isn't coming from Claude Desktop or the Enterprise Admin Console |
| `/status` shows `set OIDC_ISSUER` | Confirm `config.json` sits in the same folder as `aigw-token-pkce` / `aigw-token-pkce.ps1` (or pass `OIDC_*` in `env`) |
| `/status` shows timeout after 25 s / 30 s | Run `aigw-token-pkce login` (or `aigw-token-pkce.cmd login`) in a terminal once so the IdP token is cached before launching `claude` |
| `/status` shows `$LOCALAPPDATA/... does not exist` on Windows | `customHeadersHelper` runs via `cmd.exe` (not Git Bash)—use `"\"%LOCALAPPDATA%\\aigw-token-pkce\\bin\\aigw-token-pkce.cmd\" headers"` as in [settings.windows.example.json](settings.windows.example.json) |
| Downstream Anthropic returns `x-api-key missing or invalid` | Ensure `apiKeyHelper` is **removed**, run `/login` in Claude Code, and confirm your gateway passthrough config includes `"forward_headers": ["authorization", "anthropic-beta"]` |
| Gateway returns `401` (`no API key`) | Run `aigw-token-pkce headers` (or `aigw-token-pkce.cmd headers`) manually in a terminal to confirm it prints `{"x-portkey-api-key":"eyJ..."}` with exit code `0` and nothing else on stdout |
