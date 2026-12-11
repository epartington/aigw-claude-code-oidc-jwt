# 3P Inference — Authorization Code + PKCE Flow (Localhost Callback)

> **Supported Mode: 3P Inference / Gateway-Managed Credentials ONLY (`apiKeyHelper`)**
> Use this directory when the Prisma AIRS AI Gateway holds your upstream provider credentials (**Amazon Bedrock**,
> **Google Vertex AI**, **Azure AI Foundry**, or a gateway-managed Anthropic API key).
> **This will NOT work for Anthropic Enterprise per-seat (`claude login`) passthrough:** `apiKeyHelper` replaces
> Claude Code's native Anthropic OAuth token, causing downstream Anthropic to return `x-api-key missing or invalid`.
> See **[../README.md](../README.md#deployment-modes-3p-inference-vs-anthropic-enterprise-per-seat)** for details.

Setup guide and zero-dependency helpers for the **OAuth 2.0 Authorization Code + PKCE with `127.0.0.1` loopback
callback** flow, aligned directly with the
[Palo Alto Networks Prisma AIRS AI Gateway OIDC JWT reference guide](https://live.paloaltonetworks.com/t5/community-blogs/how-to-configure-idira-microsoft-entra-id-okta-pingone-sign-in/ba-p/1432851).

> **New to this repo?** Read the top-level **[README.md](../README.md)** for shared Strata Cloud Manager / Gateway setup,
> and **[AUTH-FLOWS.md](../AUTH-FLOWS.md)** for when to choose Authorization Code + PKCE vs. Device Authorization
> (**[../3p-device-flow/README.md](../3p-device-flow/README.md)**).

## Files

| File | What it is |
|---|---|
| `aigw-token-pkce` | macOS/Linux helper script (Python 3 standard library only — zero external packages). |
| `aigw-token-pkce.ps1` / `aigw-token-pkce.cmd` | Native Windows helper script (PowerShell 5.1 / 7+, .NET built-ins only, `HttpListener` on `127.0.0.1`) and `.cmd` shim for Claude Code's `apiKeyHelper`. |
| `tok` / `tok.ps1` / `tok.cmd` | Optional wrappers (macOS/Linux and Windows): set IdP settings as environment variables, then run `aigw-token-pkce`. Handy for `tok login` / `tok status` / `tok logout` and project-level `.claude/settings.local.json`. |
| `settings.example.json` | Generic macOS/Linux Claude Code settings template (Option A below). |
| `settings.<idp>.example.json` | macOS/Linux settings templates for **Okta** (`okta`), **Microsoft Entra ID** (`entra`), **PingOne** (`pingone`), and **Idira** (`idira`). |
| `settings.windows.example.json` | Generic Windows Claude Code settings template (with JSON-escaped `C:\\...\\aigw-token-pkce.cmd` path). |
| `settings.windows.<idp>.example.json` | Windows settings templates for **Okta** (`okta`), **Microsoft Entra ID** (`entra`), **PingOne** (`pingone`), and **Idira** (`idira`). |

## Quick start

**macOS / Linux (Python 3 stdlib — no `pip`, `jq`, `curl`, or `openssl` required):**
```bash
git clone https://github.com/epartington/aigw-claude-code-oidc-jwt.git
cd aigw-claude-code-oidc-jwt/3p-auth-code-pkce
python3 --version
install -m 755 aigw-token-pkce /usr/local/bin/aigw-token-pkce   # or ~/.local/bin
# then: copy settings.okta.example.json or settings.entra.example.json -> ~/.claude/settings.json,
# fill in the <...> values, and run `claude` (browser opens automatically on first sign-in)
```

**Windows (native PowerShell — zero external dependencies):**
```powershell
git clone https://github.com/epartington/aigw-claude-code-oidc-jwt.git
cd aigw-claude-code-oidc-jwt\3p-auth-code-pkce
New-Item -ItemType Directory -Force C:\ProgramData\aigw-token-pkce | Out-Null
Copy-Item aigw-token-pkce.ps1, aigw-token-pkce.cmd C:\ProgramData\aigw-token-pkce
# then: copy settings.windows.okta.example.json or settings.windows.entra.example.json -> $env:USERPROFILE\.claude\settings.json,
# fill in the <...> values, and run `claude`
```

## How it works

```text
Claude Code ──apiKeyHelper──► helper (127.0.0.1 callback + PKCE) ──► browser ──► IdP
     │                                 ▲                                          │
     │                                 └────────── redirect with auth code ───────┘
     └── Authorization: Bearer <JWT> ──► AI Gateway ──► model provider
```

1. On first sign-in, the credential helper binds a temporary HTTP listener on `127.0.0.1:<port>/callback`, generates a
   PKCE `code_verifier` / `S256` `code_challenge`, and opens the user's default browser to the IdP's authorization
   endpoint.
2. The user signs in with SSO/MFA; the browser redirects back to `http://127.0.0.1:<port>/callback?code=...`.
3. The helper exchanges the authorization code + `code_verifier` at `token_endpoint` for a short-lived JWT access token
   and a refresh token, caches them locally, and prints the JWT to stdout for Claude Code.
4. Subsequent renewals use the refresh token silently in the background.

## 1. Prerequisites

Complete **Step 1 (Collect values from Strata Cloud Manager)** in
**[../README.md](../README.md#1-collect-values-from-strata-cloud-manager)** first to get your `workspace slug` (and
`organisation ID` for SaaS gateways).

## 2. Configure your IdP (Authorization Code + PKCE)

Unlike the Device Authorization flow in [../3p-device-flow/](../3p-device-flow/), this flow uses **Authorization Code + PKCE
(`S256`)** and **`127.0.0.1` redirect URIs**—matching the Palo Alto Networks reference guide verbatim and working even
in tenants that block Device Code Flow via Conditional Access.

### Option A: Okta
1. **Authorization server:** **Security → API → Authorization Servers** — use `default` or a dedicated custom
   authorization server (not the org server `https://<domain>/oauth2/v1/…`). Copy the **Issuer URI**.
2. **Create Native App:** **Applications → Create App Integration → OIDC - OpenID Connect → Native Application.**
   - Grants: **Authorization Code** + **Refresh Token**.
   - Sign-in redirect URIs (match the ports your helper listens on):
     - `http://127.0.0.1:8126/callback`
     - `http://127.0.0.1:8127/callback`
     - `http://127.0.0.1:8128/callback`
   - Confirm **Client authentication: None** and **Require PKCE as additional verification** is checked.
   - Under **General Settings → Refresh Token**, select **Rotate token after every use**.
   - Assign allowed groups (**Assignments → Assign → Assign to Groups**) and copy the **Client ID**.
3. **Claims** (**Authorization Servers → `<server>` → Claims → Add Claim**, Access Token / Always, Expression, Any scope):
   - `portkey_workspace`: `"<workspace-slug>"` (or group expression for multiple workspaces)
   - `portkey_oid`: `"<organisation-id>"` *(SaaS gateway only; omit on hybrid)*
   - `scopes`: `"completions.write"`
   - `email_id`: `user.email`
4. **Access Policy:** Allow **Authorization Code** (and **Refresh Token**), **Any user assigned the app**, scopes
   `openid`, `profile`, `offline_access`, access token lifetime `15 minutes` recommended (max 1 hour).
5. **Helper values:**
   - Issuer: `https://<your-okta-domain>/oauth2/default`
   - Scopes: `openid profile offline_access`
   - JWKS URL: `<issuer>/v1/keys`

### Option B: Microsoft Entra ID
1. **Register the app:** **Entra ID → App registrations → New registration** (Single tenant only; leave Redirect URI
   empty). Copy **Application (client) ID** and **Directory (tenant) ID**.
2. **Edit the app manifest** (**App registrations → `<app>` → Manifest**):
   ```json
   "api": {
     "acceptMappedClaims": true,
     "requestedAccessTokenVersion": 2
   },
   "publicClient": {
     "redirectUris": [ "http://127.0.0.1/callback" ]
   }
   ```
   *(Entra ID ignores the port on `127.0.0.1` addresses, so one entry covers any port your helper listens on. Do **not**
   add the redirect URI under `Web`, or sign-in will fail with `AADSTS7000218`.)*
3. **Expose an API & grant admin consent:**
   - **Expose an API → Application ID URI → Add:** keep `api://<client-id>` → **Save**.
   - **Add a scope:** `completions.write` (Admins only, Enabled).
   - **API permissions → Add a permission → My APIs → `<app>` → Delegated permissions:** check `completions.write` →
     **Add permissions** → **Grant admin consent for `<your directory>`**.
4. **Assign groups:** **Enterprise apps → `<app>` → Properties** → **Assignment required? Yes → Save** → **Users and
   groups → Add user/group**.
5. **Claims** (**Enterprise apps → `<app>` → Single sign-on → Attributes & Claims → Edit**; ignore the custom signing
   keys banner):
   - `portkey_workspace`: `"<workspace-slug>"` (or **Claim conditions** per group)
   - `portkey_oid`: `"<organisation-id>"` *(SaaS gateway only; omit on hybrid)*
   - `scopes`: `"completions.write"`
   - `email_id`: `user.mail` *(unquoted attribute)*
6. **Helper values:**
   - Issuer: `https://login.microsoftonline.com/<tenant-id>/v2.0`
   - Scopes: `openid profile offline_access api://<client-id>/completions.write`
   - JWKS URL: `https://login.microsoftonline.com/<tenant-id>/discovery/v2.0/keys?appid=<client-id>`

### Option C: PingOne
1. **Custom resource** (**Applications → Resources → `+`**):
   - Name, Audience, Access token TTL `≤ 3600` s.
   - Attributes: `portkey_workspace` (`'<workspace-slug>'`), `portkey_oid` (`'<organisation-id>'`, SaaS only),
     `email_id` (`Email Address`), keep default `sub`.
   - Scope: `completions.write` *(written to `scope`, which AIRS AI Gateway reads; do not add a custom `scope`
     attribute)*.
2. **Native app** (**Applications → Applications → `+` → Native**):
   - Grant Type: **Authorization Code** (`S256_REQUIRED`) + **Refresh Token**.
   - Redirect URIs: `http://127.0.0.1:8126/callback`, `8127`, `8128`.
   - Token Endpoint Authentication Method: `None`. Turn on the **enable toggle** at the top of the app.
3. **Allow scopes** (**Resources**): `completions.write` + `profile` (`openid` always granted).
4. **Assign groups** (**Access → Group Membership Policy**): select allowed groups.
5. **Helper values** (**Overview → Connection Details**):
   - Issuer: `https://auth.pingone.com/<environment-id>/as` *(region-specific host)*
   - Scopes: `openid profile completions.write`
   - JWKS URL: `https://auth.pingone.com/<environment-id>/as/jwks`

### Option D: Idira (CyberArk Identity)
1. **Create OpenID Connect app:** **Identity Administration → Apps & Widgets → Web Apps → Add Web Apps → Custom →
   OpenID Connect → Add.** Set **Application ID** (e.g. `CLAUDE_CODE_AIGW`) and **Name** → **Save**.
2. **Trust:** Copy **Client ID**, **Issuer** (`https://<your-tenant>.id.cyberark.cloud/<app-id>/`), and **JWKS URL**
   (`https://<your-tenant>.id.cyberark.cloud/OAuth2/Keys/<app-id>`). Leave client secret unused. Add Authorized redirect
   URIs: `http://127.0.0.1:8126/callback`, `8127`, `8128`.
3. **Tokens:** Access & ID token lifetime `15 minutes`, check **Issue refresh tokens**, refresh lifetime `30 days`, idle
   expiration `7 days`, check **Rotate token after use**, behavior `Revoke active tokens on reuse detection`.
4. **Scope:** Add `completions.write`.
5. **Claim script:**
   ```js
   setClaim('portkey_workspace', '<workspace-slug>');
   setClaim('scopes', 'completions.write');
   setClaim('email_id', LoginUser.Get('mail'));
   // SaaS gateway only (omit on hybrid):
   // setClaim('portkey_oid', '<organisation-id>');
   ```
6. **Permissions:** Add allowed groups with **Run** checked.
7. **Helper values:**
   - Issuer: `https://<your-tenant>.id.cyberark.cloud/<app-id>/`
   - Scopes: `openid profile completions.write`
   - JWKS URL: `https://<your-tenant>.id.cyberark.cloud/OAuth2/Keys/<app-id>`

## 3. Point the AIRS AI Gateway at your IdP

Complete **Step 3** in **[../README.md](../README.md#3-point-the-airs-ai-gateway-at-your-idp)** (JWT Authentication JWKS
URL + Block Inline Configurations).

## 4. Workstation Setup

### Install

#### macOS / Linux
- **Requirements:** `python3` (standard library only — no third-party packages, no `jq`, no `curl`) and **Claude Code
  2.1.246+**.
- **Install** (run from inside `3p-auth-code-pkce/`):
  ```bash
  install -m 755 aigw-token-pkce /usr/local/bin/aigw-token-pkce   # or ~/.local/bin
  install -m 755 tok /usr/local/bin/tok                           # optional wrapper (Option B)
  ```
  Don't put the scripts under `~/Documents`, `~/Desktop` or `~/Downloads` (macOS privacy controls can block them).

#### Windows (native PowerShell)
- **Requirements:** Windows 10/11 built-in **Windows PowerShell 5.1** (or PowerShell 7+) and **Claude Code 2.1.246+**.
  Uses `System.Net.HttpListener` on `http://127.0.0.1:8126/` (served via Windows HTTP.sys with no firewall prompts) and
  restricts `%LOCALAPPDATA%\aigw-token-pkce` to the current user via NTFS ACLs.
- **Install** (run from inside `3p-auth-code-pkce\`):
  ```powershell
  # Machine-wide (recommended for managed settings; requires elevated PowerShell for ProgramData):
  New-Item -ItemType Directory -Force C:\ProgramData\aigw-token-pkce | Out-Null
  Copy-Item aigw-token-pkce.ps1, aigw-token-pkce.cmd C:\ProgramData\aigw-token-pkce
  Copy-Item tok.ps1, tok.cmd C:\ProgramData\aigw-token-pkce       # optional wrapper (Option B)

  # Or per-user (no admin required):
  # $dest = "$env:LOCALAPPDATA\aigw-token-pkce\bin"
  # New-Item -ItemType Directory -Force $dest | Out-Null
  # Copy-Item aigw-token-pkce.ps1, aigw-token-pkce.cmd, tok.ps1, tok.cmd $dest
  ```

### Environment Variables

| Variable | Meaning | Default |
|---|---|---|
| `OIDC_ISSUER` | Authorization server issuer (`$OIDC_ISSUER/.well-known/openid-configuration`) | *(required)* |
| `OIDC_CLIENT_ID` | Public OIDC app client ID | *(required)* |
| `OIDC_SCOPE` | Scopes per IdP (see step 2 above) | `openid profile offline_access` |
| `AIGW_CALLBACK_PORTS` | Comma-separated `127.0.0.1` ports to try in order | `8126,8127,8128` |
| `AIGW_CALLBACK_PATH` | Callback path | `/callback` |
| `AIGW_LOGIN_TIMEOUT` | Seconds to wait for the browser callback | `120` |
| `AIGW_HTTP_TIMEOUT` | Seconds per IdP HTTP call | `15` |
| `AIGW_REFRESH_MARGIN` | Renew when fewer than N seconds remain | `60` |
| `AIGW_RETRY_WINDOW` | Re-run within N seconds of serving → force refresh | `5` |
| `AIGW_TOKEN_CACHE` | Token cache directory | `~/.cache/aigw-token-pkce` / `%LOCALAPPDATA%\aigw-token-pkce` |
| `AIGW_TOKEN_LOG` | Optional one-line-per-run log (never contains tokens) | *(unset)* |
| `AIGW_NO_BROWSER` | `1` = print auth URL to stderr instead of auto-opening browser | `0` |

### Configure Claude Code

**Option A: settings only** (recommended for managed rollout). Start from the template for your OS and IdP:
- **macOS / Linux** (`~/.claude/settings.json`): `settings.okta.example.json`, `settings.entra.example.json`,
  `settings.pingone.example.json`, `settings.idira.example.json`, or `settings.example.json`.
- **Windows** (`%USERPROFILE%\.claude\settings.json`): `settings.windows.<idp>.example.json` or
  `settings.windows.example.json`. Choose the `apiKeyHelper` path matching your install location:
  - **Machine-wide (`C:\ProgramData\aigw-token-pkce`):**
    `"apiKeyHelper": "C:\\ProgramData\\aigw-token-pkce\\aigw-token-pkce.cmd"`
  - **Per-user (`$env:LOCALAPPDATA\aigw-token-pkce\bin`, portable across users):**
    `"apiKeyHelper": "\"%LOCALAPPDATA%\\aigw-token-pkce\\bin\\aigw-token-pkce.cmd\""`

**Option B: wrapper** (recommended when testing in project-level `.claude/settings.local.json`).
- **macOS / Linux:** Put `tok` next to `aigw-token-pkce`, edit its IdP values, and set `"apiKeyHelper": "/path/to/tok"`.
- **Windows:** Put `tok.ps1` and `tok.cmd` next to `aigw-token-pkce.ps1`, edit `tok.ps1` with your IdP values, and set
  `"apiKeyHelper": "C:\\ProgramData\\aigw-token-pkce\\tok.cmd"` (machine-wide) or
  `"apiKeyHelper": "\"%LOCALAPPDATA%\\aigw-token-pkce\\bin\\tok.cmd\""` (per-user).
- Keep `ANTHROPIC_BASE_URL`, `CLAUDE_CODE_API_KEY_HELPER_TTL_MS` (and `ANTHROPIC_MODEL` if used) in the settings `env`.

Either way: **don't set `ANTHROPIC_API_KEY` or `ANTHROPIC_AUTH_TOKEN`** (they override `apiKeyHelper`).

#### Token Cache TTL & Optional Proactive Refresh Margin
`CLAUDE_CODE_API_KEY_HELPER_TTL_MS` is a **Claude Code** setting (not read by `aigw-token-pkce`) that controls how long
Claude Code caches the JWT in memory before re-invoking `apiKeyHelper` (default `300000` ms / 5 min). Raising it avoids
re-spawning the helper every 5 minutes—especially noticeable on Windows—while keeping it shorter than your IdP's access
token lifetime:

| IdP | Access token lifetime (this guide) | `CLAUDE_CODE_API_KEY_HELPER_TTL_MS` | Optional `AIGW_REFRESH_MARGIN` |
|---|---|---|---|
| **Microsoft Entra ID** | 60–90 min | `3000000` (~50 min) | `600` (10 min) |
| **PingOne** | 60 min (`3600` s) | `3000000` (~50 min) | `600` (10 min) |
| **Okta** | 15 min *(or 5 min)* | `600000` (10 min) *(or `240000`)* | `300` (5 min) |
| **Idira** | 15 min | `600000` (10 min) | `300` (5 min) |

- **Optional `AIGW_REFRESH_MARGIN` pairing:** By default `aigw-token-pkce` refreshes when fewer than `60` seconds remain
  (and Claude Code retries automatically if a 401 occurs at expiry). If you want the helper to **proactively refresh**
  on the exact call triggered by `CLAUDE_CODE_API_KEY_HELPER_TTL_MS` (avoiding any 401 retry), set `AIGW_REFRESH_MARGIN`
  (in `tok` / `tok.ps1` or `settings.json` `env`) to the remaining buffer shown above (e.g. `600` s with `3000000` ms on
  Entra ID/PingOne, or `300` s with `600000` ms on Okta/Idira).

## 5. Verify

**macOS / Linux:**
```bash
tok login          # opens browser for PKCE sign-in, waits for 127.0.0.1 callback
tok status         # token claims + seconds to expiry (never the token itself)
```

**Windows (PowerShell):**
```powershell
& "$env:LOCALAPPDATA\aigw-token-pkce\bin\tok.cmd" login    # or C:\ProgramData\aigw-token-pkce\tok.cmd
& "$env:LOCALAPPDATA\aigw-token-pkce\bin\tok.cmd" status
```

- `status` shows `sub`, `email_id`, `scopes` (`completions.write`, or `scope` on PingOne), `portkey_workspace` (and
  `portkey_oid` on SaaS), no `email` claim, `expires_in`, and `refresh_token: "cached"`.
- **After changing IdP claims or manifest settings:** `status` is read-only. Run `logout` → `login` → `status` to mint
  a fresh token with updated claims.
- **Testing in isolation:** Use `CLAUDE_CONFIG_DIR` with a temporary directory containing your test `settings.json`
  (`CLAUDE_CONFIG_DIR=/tmp/claude-aigw-test claude` on macOS/Linux; `$env:CLAUDE_CONFIG_DIR = 'C:\temp\claude-aigw-test'; claude` on Windows).
- In **Strata Cloud Manager → AI Security → AI Gateway → Observability → Logs**, confirm requests show the user's email
  (`email_id`) and `auth_type=JWT`.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `aigw-token-pkce: set OIDC_ISSUER` in Claude Code `/status` | `apiKeyHelper` ran without the `env` block (common with project-level `.claude/settings.local.json`). Use **Option B** (`tok` / `tok.cmd`), or place config in user `~/.claude/settings.json` / `CLAUDE_CONFIG_DIR` |
| `AADSTS50011` (Entra ID) or `redirect_uri` mismatch (Okta / PingOne / Idira) | Confirm `http://127.0.0.1:8126/callback` (and `8127`, `8128`) or `http://127.0.0.1/callback` (Entra `publicClient.redirectUris`) is registered on the IdP app |
| `AADSTS7000218` (client secret required, Entra ID) | Ensure `redirectUris` is under `"publicClient"` (not `"web"`) in the Entra app manifest |
| `AADSTS50146` / `AADSTS501461` (Entra ID) | Set `"acceptMappedClaims": true` in the manifest and include `api://<client-id>/completions.write` in `OIDC_SCOPE` |
| `AADSTS65001` or admin approval prompt (Entra ID) | Click **Grant admin consent** under **API permissions** |
| `could not bind any callback port` | Ports `8126–8128` are in use; set `AIGW_CALLBACK_PORTS` to free ports (and register matching redirect URIs for Okta/PingOne/Idira) |
| `401 JWT verification failed: fetch failed` (Entra ID) | Replace `login.microsoftonline.com` with `login.windows.net` in the SCM JWKS URL, keeping `?appid=<client-id>` and keeping `OIDC_ISSUER` as `login.microsoftonline.com` |
| `401` or `403` from AI Gateway | Check `portkey_workspace`, `portkey_oid` (SaaS), `scopes` (`completions.write`), `requestedAccessTokenVersion: 2` (Entra), and SCM JWKS URL propagation (~1 min) |
| `400` asking for `x-portkey-config` | Set **User API Key Configuration** on the workspace in SCM |
