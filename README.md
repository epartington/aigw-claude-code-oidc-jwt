# Claude Code → Prisma AIRS AI Gateway with IdP JWTs (aigw-token)

Claude Code authenticates to a Prisma AIRS AI Gateway (SaaS or hybrid) with short-lived JWTs from your identity provider
(IdP) instead of a static gateway key. A small helper script, `aigw-token`, signs the developer in once in a browser and
then renews tokens silently using the **OAuth 2.0 Device Authorization Grant (RFC 8628)**. Works with any OIDC IdP that
supports device authorization; this guide includes configuration examples for **Okta**, **Microsoft Entra ID**,
**PingOne**, and **Idira**, aligned with the
[Prisma AIRS AI Gateway OIDC JWT reference guide](https://live.paloaltonetworks.com/t5/community-blogs/how-to-configure-idira-microsoft-entra-id-okta-pingone-sign-in/ba-p/1432851).

> **Device Flow vs. Browser (Auth Code + PKCE) Flow:** This repo uses **Device Authorization** so the helper works as a
> zero-build Bash script (including over SSH/containers), whereas the reference guide assumes a compiled **Authorization
> Code + PKCE** helper with a `127.0.0.1` callback. See **[AUTH-FLOWS.md](AUTH-FLOWS.md)** for a full comparison of UX,
> OS dependencies, enterprise security considerations (e.g. Entra Conditional Access device-code blocks), and the exact
> setup divergences from the reference guide.

## Files

| File | What it is |
|---|---|
| `aigw-token` | macOS/Linux helper script (Bash). Claude Code runs it as its `apiKeyHelper`; it prints a valid access token (cached, refreshed or newly signed in). Based on `github.com/thresh97/aigw-claude-code-jwt` (MIT) with local patches (below). |
| `aigw-token.ps1` / `aigw-token.cmd` | Native Windows helper script (PowerShell 5.1 / 7+, zero external dependencies) and `.cmd` shim for Claude Code's `apiKeyHelper`. |
| `tok` / `tok.ps1` / `tok.cmd` | Optional wrappers (macOS/Linux and Windows): set IdP settings as environment variables, then run `aigw-token`. Handy for `tok login` / `tok status` / `tok logout` in a terminal. |
| `settings.example.json` | Generic macOS/Linux Claude Code settings template (Option A below): copy into `~/.claude/settings.json` or managed settings and fill in the `<…>` values. |
| `settings.<idp>.example.json` | macOS/Linux Claude Code settings templates pre-formatted for **Okta** (`okta`), **Microsoft Entra ID** (`entra`), **PingOne** (`pingone`), and **Idira** (`idira`). |
| `settings.windows.example.json` | Generic Windows Claude Code settings template (with JSON-escaped `C:\\...\\aigw-token.cmd` path). |
| `settings.windows.<idp>.example.json` | Windows Claude Code settings templates pre-formatted for **Okta** (`okta`), **Microsoft Entra ID** (`entra`), **PingOne** (`pingone`), and **Idira** (`idira`). |
| `AUTH-FLOWS.md` | Comparison of Device Authorization (`aigw-token`) vs. Authorization Code + PKCE (reference guide): UX, OS dependencies, security, enterprise choices, and setup divergences. |
| `LICENSE` | MIT (original `aigw-token` © thresh97; modifications and docs © David Spears) |

## Quick start

**macOS / Linux:**
```bash
git clone https://github.com/epartington/aigw-claude-code-oidc-jwt.git
cd aigw-claude-code-oidc-jwt
for t in bash curl jq openssl; do command -v "$t" >/dev/null && echo "ok  $t" || echo "MISSING  $t"; done
install -m 755 aigw-token /usr/local/bin/aigw-token      # or ~/.local/bin (sudo may be needed for /usr/local/bin)
# then: copy settings.okta.example.json or settings.entra.example.json -> ~/.claude/settings.json,
# fill in the <...> values, run `claude`, and approve the sign-in link once
```

**Windows (native PowerShell — no WSL or extra tools required):**
```powershell
git clone https://github.com/epartington/aigw-claude-code-oidc-jwt.git
cd aigw-claude-code-oidc-jwt
New-Item -ItemType Directory -Force C:\ProgramData\aigw-token | Out-Null
Copy-Item aigw-token.ps1, aigw-token.cmd C:\ProgramData\aigw-token
# then: copy settings.windows.okta.example.json or settings.windows.entra.example.json -> $env:USERPROFILE\.claude\settings.json,
# fill in the <...> values, run `claude`, and approve the sign-in link once
```
Supported: **macOS**, **Linux**, and **Windows 10/11** (native Windows PowerShell 5.1 or PowerShell 7+; WSL/Git Bash
also works with the Bash scripts). Admin prerequisites (Strata Cloud Manager settings, IdP app) are in **Setup** below.

Local patches in this `aigw-token` copy (not in upstream):
- `AIGW_DEVICE_PKCE=0` turns off PKCE on the device flow. **Required for Okta** (its device endpoint ignores
  `code_challenge`, then rejects `code_verifier` with `invalid_request: PKCE code challenge should be specified…`) and
  **recommended for Microsoft Entra ID** (Entra's device code flow does not use PKCE).
- `AIGW_HTTP_TIMEOUT` (default 15 s, connect 5 s) on every IdP call. A stalled call fails fast, and a refresh that gets
  no answer keeps the refresh token instead of forcing a new sign-in.
- `status` prints `scopes` and `scp` alongside `scope` so Okta and Entra ID gateway scope claims are visible.

## How it works

```
Claude Code ──apiKeyHelper──► tok (optional) ──► aigw-token ──► IdP (device flow / refresh)
     │
     └── Authorization: Bearer <JWT> ──► AI Gateway ──► model provider
                                         (checks signature, exp, claims against the IdP's JWKS)
```

1. **First sign-in (once per developer).** `aigw-token` starts an OAuth 2.0 device authorization (RFC 8628) and prints
   `Sign in to the AI Gateway: open <link> and confirm code <code>`. Claude Code shows that message. The developer opens
   the link (the IdP's own sign-in page), signs in with SSO/MFA and approves. On the next message the helper collects a
   short-lived access token (per IdP policy, e.g. 15 min in Okta or 60–90 min in Entra ID) and a refresh token and caches
   them (`~/.cache/aigw-token`, mode 600).
2. **Every request.** Claude Code sends the JWT as `Authorization: Bearer`. The gateway verifies signature, expiry,
   workspace (`portkey_workspace`), organisation (`portkey_oid` on SaaS), and scopes (`scopes`/`scope`) against cached
   IdP public keys (no IdP call per request), applies the workspace's **User API Key Configuration**, runs guardrails,
   calls the provider with its own credentials, and logs the request under `email_id` (or `sub`).
3. **Renewal.** Claude Code re-runs the helper every 5 minutes, after a 401/403, and when the cached JWT has expired
   (Claude Code 2.1.246+). The helper uses the refresh token (and stores rotated refresh tokens automatically); if that
   is expired or revoked, it starts a new sign-in.

No client secret is needed on developer machines: the device flow uses a **public** client, so only the client ID is
configured. A client secret is used only for shared/CI machines (`AIGW_AUTH_MODE=client-credentials`, secret in a file
readable only by the service account via `OIDC_CLIENT_SECRET_FILE`).

## Setup

### 1. Collect values from Strata Cloud Manager (admin, once)

#### 1a. Workspace slug and User API Key Configuration
- **Strata Cloud Manager → AI Security → AI Gateway → Workspace Control → `<workspace>` → General**
- Copy the **workspace slug** shown at the top right (e.g. `ws-example-1a2b3c`). You need this for `portkey_workspace`
  in step 2.
- Make sure **User API Key Configuration** is set: it is the routing config applied to every request from these users.
  Prefer a provider-only config; a config that forces `override_params.model` breaks Claude Code when it requests a
  different model.

#### 1b. Organisation ID (SaaS gateway only)
- Skip this on a **hybrid** gateway (it takes the organisation from its own configuration, with `JWT_ENABLED=ON` in Helm
  values).
- On a **SaaS** gateway, obtain the organisation ID (`ORGANISATIONS_TO_SYNC`) from a temporary hybrid gateway
  registration's `values.yaml` (**Admin Settings → Gateway Registration → Add New Gateway** → click through to
  **Configure Gateway Deployment** → copy `ORGANISATIONS_TO_SYNC` under `environment → data` → delete the temporary
  gateway; do not save the other secrets shown on that page). You need this for `portkey_oid` in step 2.

### 2. Configure your IdP

Any OIDC IdP configured for `aigw-token` needs:
- A **public** OIDC client (no client secret) with **Device Authorization** (RFC 8628) and **Refresh Token** grants
  enabled. *(Divergence from the
  [Palo Alto Networks reference guide](https://live.paloaltonetworks.com/t5/community-blogs/how-to-configure-idira-microsoft-entra-id-okta-pingone-sign-in/ba-p/1432851):
  that guide configures localhost redirect URIs for Authorization Code + PKCE; steps below call out the Device
  Authorization changes needed for `aigw-token`—see
  [AUTH-FLOWS.md](AUTH-FLOWS.md#divergences-between-the-reference-guide-and-this-repository-aigw-token) for the full
  diff.)*
- User or group assignment controlling who is allowed to sign in.
- Access token claims read by the Prisma AIRS AI Gateway:
  - `portkey_workspace`: workspace slug from step 1a (required).
  - `portkey_oid`: organisation ID from step 1b (**SaaS gateway only**; not needed on hybrid).
  - `scopes` (or `scope`): must include `completions.write` (required; missing → `403`).
  - `email_id`: user email for attribution in **Observability → Logs**.
  - **No `email` claim** unless every user is a member of the gateway workspace (otherwise
    `403 User is not a member of the resolved workspace`).

#### Option 2a: Okta
1. **Choose the authorization server:** **Security → API → Authorization Servers** — use `default` or a dedicated custom
   authorization server (not the org authorization server `https://<domain>/oauth2/v1/…`). Copy the **Issuer URI** (e.g.
   `https://<your-okta-domain>/oauth2/default`).
2. **Create the app integration:** **Applications → Applications → Create App Integration → OIDC - OpenID Connect →
   Native Application.**
   - Grants: check **Device Authorization** *(divergence from reference guide, which uses Authorization Code)* and
     **Refresh Token**.
   - Client authentication: **None** (public client). Localhost redirect URIs from the reference guide are not used by
     `aigw-token` (keep the default placeholder redirect URI if Okta requires one).
   - Under **General Settings → Refresh Token**, select **Rotate token after every use**.
   - Assign the groups allowed to use Claude Code (**Assignments → Assign → Assign to Groups**).
   - Copy the **Client ID**.
3. **Add claims on the authorization server:** **Security → API → Authorization Servers → `<server>` → Claims → Add
   Claim.** For each row below, set **Include in token type:** `Access Token` / `Always`, **Value type:** `Expression`,
   **Include in:** `Any scope` (literal strings require double quotes):

   | Name | Value | Purpose |
   |---|---|---|
   | `portkey_workspace` | `"<workspace-slug>"` | AIRS AI Gateway workspace (required; for multiple workspaces use a group expression such as `isMemberOfGroupName("Team A") ? "ws-a" : "ws-b"`) |
   | `portkey_oid` | `"<organisation-id>"` | AIRS AI Gateway organisation (SaaS gateway only; omit on hybrid) |
   | `scopes` | `"completions.write"` | Permission to call models (required; Okta puts scopes in `scp`, which the gateway does not read) |
   | `email_id` | `user.email` | User identity in AIRS AI Gateway logs |

4. **Access policy:** **Security → API → Authorization Servers → `<server>` → Access Policies** — ensure a policy applies
   to the app and its rule allows **Device Authorization** *(divergence from reference guide, which allows Authorization
   Code)* and **Refresh Token**, **Any user assigned the app**, scopes `openid`, `profile`, `offline_access`, **Access
   token lifetime** `15 minutes` recommended (at most 1 hour), and **Refresh token lifetime** per policy (e.g. 90 days,
   expire if unused for 7 days).
5. **JWKS URL:** `<issuer>/v1/keys` (e.g. `https://<your-okta-domain>/oauth2/default/v1/keys`).

#### Option 2b: Microsoft Entra ID
1. **Register the app:** **Microsoft Entra admin center → Entra ID → App registrations → New registration.**
   - Supported account types: **Single tenant only**. Leave Redirect URI empty.
   - From **Overview**, copy the **Application (client) ID** and **Directory (tenant) ID**.
2. **Enable public client flows (divergence from reference guide; required for `aigw-token`):** **Authentication →
   Advanced settings → Allow public client flows: Yes → Save** (sets `"isFallbackPublicClient": true`). *The reference
   guide instead adds `publicClient.redirectUris` for a localhost callback; `aigw-token` does not use redirect URIs, and
   also requires that Entra Conditional Access does not block Device Code Flow for this app/group.*
3. **Edit the app manifest:** **App registrations → `<app>` → Manifest** — set `acceptMappedClaims` and
   `requestedAccessTokenVersion` under `api`, then **Save**:
   ```json
   "api": {
     "acceptMappedClaims": true,
     "requestedAccessTokenVersion": 2
   }
   ```
   - `acceptMappedClaims: true` allows the custom claims added in step 6 (without it, sign-in fails with `AADSTS50146`).
     Set this only on a single-tenant app.
   - `requestedAccessTokenVersion: 2` ensures Entra issues v2.0 JWTs matching the `/v2.0` issuer and JWKS URL.
4. **Expose an API and grant admin consent:**
   - **Expose an API → Application ID URI → Add:** keep the default `api://<client-id>` and **Save**.
   - **Add a scope:** Scope name `completions.write`, Who can consent: `Admins only`, State: `Enabled` → **Add scope**.
   - **API permissions → Add a permission → My APIs → `<app>` → Delegated permissions:** check `completions.write` →
     **Add permissions**.
   - Click **Grant admin consent for `<your directory>` → Yes** and verify Status shows **Granted**.
   - *Do not skip this step:* requesting `api://<client-id>/completions.write` makes Entra issue a token for your app
     with your custom claims instead of a Microsoft Graph token (which the gateway cannot validate).
5. **Assign user groups:** **Entra ID → Enterprise apps → All applications → `<app>` → Properties** → set **Assignment
   required?** to **Yes → Save**. Then under **Users and groups → Add user/group**, assign the groups allowed to use
   Claude Code.
6. **Add claims:** **Enterprise apps → `<app>` → Single sign-on → Attributes & Claims → Edit.** Ignore the banner about
   custom signing keys (`acceptMappedClaims` in step 3 covers this). Click **Add new claim** for each row (leave
   **Namespace** empty, **Source:** `Attribute`; pick the quoted entry for fixed values and the unquoted `user.mail` for
   `email_id`):

   | Name | Source attribute | Purpose |
   |---|---|---|
   | `portkey_workspace` | `"<workspace-slug>"` | AIRS AI Gateway workspace (required; for multiple workspaces use **Claim conditions** per group) |
   | `portkey_oid` | `"<organisation-id>"` | AIRS AI Gateway organisation (SaaS gateway only; omit on hybrid) |
   | `scopes` | `"completions.write"` | Permission to call models (required; Entra puts the delegated scope in `scp`, which the gateway does not read) |
   | `email_id` | `user.mail` | User identity in AIRS AI Gateway logs |

   *(Entra v2.0 access tokens omit `email` by default; do not add it unless every user is a gateway workspace member.
   Access tokens are valid for 60–90 minutes and refresh tokens for 90 days; use Conditional Access sign-in frequency if
   you need shorter sessions.)*
7. **Issuer and JWKS URL:**
   - **Issuer:** `https://login.microsoftonline.com/<tenant-id>/v2.0`
   - **JWKS URL:** `https://login.microsoftonline.com/<tenant-id>/discovery/v2.0/keys?appid=<client-id>`
     *(The `?appid=<client-id>` query parameter is required by Microsoft for apps with custom claims. If the gateway
     reports `fetch failed`, use `login.windows.net` in the JWKS URL while keeping `login.microsoftonline.com` as the
     issuer.)*

#### Option 2c: PingOne
1. **Create a custom resource:** **PingOne admin console → `<environment>` → Applications → Resources → `+`.**
   - Enter a **Resource Name** (e.g. `AIRS AI Gateway - Claude Code` — letters, digits, spaces, dashes, periods and
     underscores only), an **Audience** (e.g. `https://aigw-claude-code.example.com`; the gateway does not check it),
     and set **Access token time to live** to `3600` seconds or less → **Next**.
   - **Attributes:** keep the default `sub` attribute and click **`+ Add`** for each row below (for expressions, click
     the gear icon and wrap literal strings in single quotes):

     | Attribute | PingOne mapping | Purpose |
     |---|---|---|
     | `portkey_workspace` | Expression: `'<workspace-slug>'` | AIRS AI Gateway workspace (required) |
     | `portkey_oid` | Expression: `'<organisation-id>'` | AIRS AI Gateway organisation (SaaS gateway only; omit on hybrid) |
     | `email_id` | `Email Address` | User identity in AIRS AI Gateway logs |

   - **Scopes:** click **`+ Add Scope`** and add `completions.write` → **Save**. *(PingOne writes granted scopes into
     the token's `scope` claim, which the AIRS AI Gateway reads; do not add a custom attribute named `scope`.)*
2. **Create the Native app:** **Applications → Applications → `+` → Native → Save.**
   - On **Configuration** (pencil icon): under **Grant Type**, enable **Device Authorization** *(divergence from
     reference guide, which uses Authorization Code + PKCE `S256_REQUIRED` and localhost redirect URIs)* and **Refresh
     Token**. Confirm **Token Endpoint Authentication Method** is `None` → **Save**.
   - Turn on the **enable toggle** at the top of the app (new apps start disabled).
   - Copy the **Client ID** from **Overview**.
3. **Allow scopes:** **Applications → `<app>` → Resources** (pencil icon) → select `completions.write` under your
   resource from step 1 and `profile` under OpenID Connect (`openid` is always granted) → **Save**.
4. **Assign groups:** **Applications → `<app>` → Access** (pencil icon) → under **Group Membership Policy**, select
   each group allowed to use Claude Code → **Save**. *(With no group listed, every user in the environment can sign in.)*
5. **Issuer and JWKS URL:** **Applications → `<app>` → Overview → Connection Details** — copy **Issuer ID** (e.g.
   `https://auth.pingone.com/<environment-id>/as`; host varies by region: `.com`, `.eu`, `.ca`, `.asia`, `.com.au`) and
   **JWKS Endpoint** (e.g. `https://auth.pingone.com/<environment-id>/as/jwks`).

#### Option 2d: Idira (CyberArk Identity)
> **Device Flow compatibility note:** `aigw-token` requires the IdP's discovery document
> (`$OIDC_ISSUER/.well-known/openid-configuration`) to advertise `device_authorization_endpoint`. Standard Idira custom
> OpenID Connect web apps are typically configured for Authorization Code + PKCE and may not advertise a device
> authorization endpoint—check your app's discovery document first. If `device_authorization_endpoint` is not present,
> use an Authorization Code + PKCE helper per the
> [Palo Alto Networks reference guide](https://live.paloaltonetworks.com/t5/community-blogs/how-to-configure-idira-microsoft-entra-id-okta-pingone-sign-in/ba-p/1432851)
> (see [AUTH-FLOWS.md](AUTH-FLOWS.md)).

1. **Create the OpenID Connect app:** **Identity Administration → Apps & Widgets → Web Apps → Add Web Apps → Custom →
   OpenID Connect → Add.** On **Settings**, enter an **Application ID** (e.g. `CLAUDE_CODE_AIGW` — becomes part of the
   issuer and JWKS URLs) and a **Name** → **Save**.
2. **Trust:** **Web Apps → `<app>` → Trust → Identity Provider Configuration.**
   - Copy the **OpenID Connect client ID**.
   - Copy the **Issuer** from the OpenID Connect metadata URL (everything up to `.well-known/`, e.g.
     `https://<your-tenant>.id.cyberark.cloud/CLAUDE_CODE_AIGW/`).
   - Copy the **JWKS URL** (`https://<your-tenant>.id.cyberark.cloud/OAuth2/Keys/<app-id>`).
   - Leave the client secret unused (public client).
3. **Tokens:** **Web Apps → `<app>` → Tokens** — set **Access and ID token lifetime** to `15 minutes`, check **Issue
   refresh tokens**, set **Refresh token lifetime** (e.g. `30 days`) and **Refresh token idle expiration** (`7 days`),
   check **Rotate token after use**, and set **Refresh token behavior** to `Revoke active tokens on reuse detection`.
4. **Scope:** **Web Apps → `<app>` → Scope → Authorized scopes → Add** — add `completions.write`.
5. **Claim script:** **Web Apps → `<app>` → Tokens → Script to set custom claims and headers:**
   ```js
   setClaim('portkey_workspace', '<workspace-slug>');
   setClaim('scopes', 'completions.write');
   setClaim('email_id', LoginUser.Get('mail'));
   // SaaS gateway only (omit on a hybrid gateway):
   // setClaim('portkey_oid', '<organisation-id>');
   ```
   *(For multiple workspaces, branch on `LoginUser.RoleNames` as shown in the reference guide.)*
6. **Assign groups:** **Web Apps → `<app>` → Permissions → Add** — add each allowed group, ensure **Run** is checked,
   and **Save**.

### 3. Point the AIRS AI Gateway at your IdP (admin, once)

#### 3a. JWT Authentication
- **Strata Cloud Manager → AI Security → AI Gateway → Admin Settings → Authentication → JWT Authentication**
- Turn on **JWT Authentication**, select **JWKS URL**, paste the JWKS URL from step 2, leave **JWT Validation Settings**
  empty, and click **Save**:
  - **Okta:** `https://<your-okta-domain>/oauth2/<auth-server-id>/v1/keys`
  - **Microsoft Entra ID:** `https://login.microsoftonline.com/<tenant-id>/discovery/v2.0/keys?appid=<client-id>`
  - **PingOne:** `https://auth.pingone.com/<environment-id>/as/jwks` *(use your region's host)*
  - **Idira:** `https://<your-tenant>.id.cyberark.cloud/OAuth2/Keys/<app-id>`
- The setting applies org-wide across gateways (several URLs can be comma-separated on gateway 2.21+) and propagates in
  about a minute.

#### 3b. Block Inline Configurations
- **Admin Settings → Security → Inline Configuration** → turn on **Block Inline Configurations**, so clients cannot
  override the workspace's **User API Key Configuration** from step 1a.

### 4. Workstation

#### Build / install (there is nothing to compile)
`aigw-token` (macOS/Linux Bash) and `aigw-token.ps1` (Windows PowerShell) are plain scripts—nothing to compile.

##### macOS / Linux
| Tool | Used for | macOS | Linux (Debian/Ubuntu) |
|---|---|---|---|
| bash ≥ 3.2 | runs the scripts | built in | built in |
| curl | IdP calls (discovery, device flow, token, revoke) | built in | `sudo apt install curl` |
| jq | JSON (cache, claims, responses) | `brew install jq` | `sudo apt install jq` |
| openssl | base64url, PKCE (when on) | built in (LibreSSL is fine) | `sudo apt install openssl` |
| date, stat, tr, base64, cksum | timestamps, cache key | built in (BSD and GNU both handled) | coreutils |
| Claude Code | client | 2.1.246+ | 2.1.246+ |

```bash
# 1. Check the tools
for t in bash curl jq openssl; do command -v "$t" >/dev/null && echo "ok  $t" || echo "MISSING  $t"; done

# 2. Syntax check (optional: shellcheck aigw-token tok)
bash -n aigw-token && bash -n tok && echo "syntax ok"

# 3. Install (keep tok next to aigw-token: tok runs the aigw-token in its own folder)
install -m 755 aigw-token /usr/local/bin/aigw-token     # or ~/.local/bin
install -m 755 tok /usr/local/bin/tok                    # optional wrapper (Option B)
```
Don't put the scripts under `~/Documents`, `~/Desktop` or `~/Downloads` (macOS privacy controls can block them).

##### Windows (native PowerShell)
- **Requirements:** Windows 10/11 built-in **Windows PowerShell 5.1** (or PowerShell 7+) and **Claude Code 2.1.246+**.
  No `curl`, `jq`, `openssl`, WSL, or Git Bash required—the script uses .NET built-ins directly and restricts the token
  cache directory (`%LOCALAPPDATA%\aigw-token` by default) to the current user via NTFS ACLs.
- **Install** (keep `aigw-token.cmd` next to `aigw-token.ps1`, and `tok.cmd` / `tok.ps1` in the same folder if using
  Option B):
  ```powershell
  # Machine-wide (recommended for managed settings; requires elevated PowerShell for ProgramData):
  New-Item -ItemType Directory -Force C:\ProgramData\aigw-token | Out-Null
  Copy-Item aigw-token.ps1, aigw-token.cmd C:\ProgramData\aigw-token
  Copy-Item tok.ps1, tok.cmd C:\ProgramData\aigw-token     # optional wrapper (Option B)

  # Or per-user (no admin required):
  # $dest = "$env:LOCALAPPDATA\aigw-token\bin"
  # New-Item -ItemType Directory -Force $dest | Out-Null
  # Copy-Item aigw-token.ps1, aigw-token.cmd, tok.ps1, tok.cmd $dest
  ```
- **JSON path escaping:** In `%USERPROFILE%\.claude\settings.json` (or Windows managed settings), escape backslashes
  in `apiKeyHelper`:
  - Machine-wide: `"apiKeyHelper": "C:\\ProgramData\\aigw-token\\aigw-token.cmd"`
  - Per-user (`$env:LOCALAPPDATA\aigw-token\bin`, generic across users): `"apiKeyHelper": "\"%LOCALAPPDATA%\\aigw-token\\bin\\aigw-token.cmd\""` *(uses `cmd.exe` `%LOCALAPPDATA%` expansion rather than `$env:LOCALAPPDATA`, with inner quotes in case the Windows username contains spaces)*
- *(Note: `aigw-token.cmd` invokes `powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ...`. If your
  organization enforces `AllSigned` via GPO, sign `aigw-token.ps1` with your internal code-signing certificate.)*

#### IdP values at a glance

| IdP | `OIDC_ISSUER` | `OIDC_SCOPE` (`device`) | `AIGW_DEVICE_PKCE` | JWKS URL (gateway) |
|---|---|---|---|---|
| **Okta** | `https://<domain>/oauth2/default` | `openid profile offline_access` *(custom `scopes` claim adds `completions.write`)* | `0` (required) | `<issuer>/v1/keys` |
| **Microsoft Entra ID** | `https://login.microsoftonline.com/<tenant-id>/v2.0` | `openid profile offline_access api://<client-id>/completions.write` | `0` (recommended) | `https://login.microsoftonline.com/<tenant-id>/discovery/v2.0/keys?appid=<client-id>` |
| **PingOne** | `https://auth.pingone.com/<environment-id>/as` | `openid profile completions.write` *(`offline_access` not needed; Refresh Token grant issues it)* | `0` (recommended) | `https://auth.pingone.com/<environment-id>/as/jwks` |
| **Idira** | `https://<tenant>.id.cyberark.cloud/<app-id>/` | `openid profile completions.write` *(`offline_access` not needed; see Device Flow note in 2d)* | `0` (recommended) | `https://<tenant>.id.cyberark.cloud/OAuth2/Keys/<app-id>` |

*(For `AIGW_AUTH_MODE=client-credentials`: Okta/PingOne/Idira use `completions.write`; Microsoft Entra ID uses
`api://<client-id>/.default`.)*

#### The `tok` wrapper
Replace the `<…>` placeholders in `OIDC_ISSUER`, `OIDC_CLIENT_ID` and `OIDC_SCOPE` with your IdP's values from the table
above:

```bash
#!/usr/bin/env bash
# Wrapper: runs aigw-token with your IdP settings. Usage: tok [login|status|logout|token]
D="$(cd "$(dirname "$0")" && pwd)"
export AIGW_AUTH_MODE=device
export OIDC_ISSUER="https://<your-idp-issuer>"
export OIDC_CLIENT_ID="<public-app-client-id>"
export OIDC_SCOPE="openid profile offline_access <gateway-scopes>"
export AIGW_DEVICE_PKCE=0
export AIGW_TOKEN_CACHE="$D/.cache"
export AIGW_TOKEN_LOG="$D/helper.log"
exec "$D/aigw-token" "$@"
```

| Variable | Meaning |
|---|---|
| `AIGW_AUTH_MODE` | `device` (a person signs in once) or `client-credentials` (shared/CI; also `OIDC_CLIENT_SECRET_FILE`) |
| `OIDC_ISSUER` | Authorization server issuer; endpoints come from `$OIDC_ISSUER/.well-known/openid-configuration` |
| `OIDC_CLIENT_ID` | The public OIDC app client ID |
| `OIDC_SCOPE` | Standard OIDC scopes (`openid profile`), `offline_access` (silent renewal), plus any IdP-required API scope |
| `AIGW_DEVICE_PKCE=0` | Disables PKCE on the device flow (required for Okta; recommended for Entra ID) |
| `AIGW_TOKEN_CACHE` | Token/refresh-token cache (`tok` keeps it next to itself in `.cache`; default `~/.cache/aigw-token`) |
| `AIGW_TOKEN_LOG` | Optional one-line-per-run log, never contains tokens |

Other options (`AIGW_REFRESH_MARGIN`, `AIGW_RETRY_WINDOW`, `AIGW_CLAUDE_SETTINGS`, `AIGW_HTTP_TIMEOUT`, …) are documented
in the header of `aigw-token`.

#### Configure Claude Code

**Option A: settings only** (recommended for rollout, push as managed settings). Start from the template for your OS
and IdP:

- **macOS / Linux** (`~/.claude/settings.json`) — use `settings.okta.example.json`, `settings.entra.example.json`,
  `settings.pingone.example.json`, `settings.idira.example.json`, or `settings.example.json`:
  - **Okta** (`settings.okta.example.json`):
    ```json
    {
      "apiKeyHelper": "/usr/local/bin/aigw-token",
      "env": {
        "ANTHROPIC_BASE_URL": "https://<gateway-host>",
        "ANTHROPIC_MODEL": "<model-id>",
        "AIGW_AUTH_MODE": "device",
        "OIDC_ISSUER": "https://<your-okta-domain>/oauth2/default",
        "OIDC_CLIENT_ID": "<okta-native-app-client-id>",
        "OIDC_SCOPE": "openid profile offline_access",
        "AIGW_DEVICE_PKCE": "0"
      }
    }
    ```
  - **Microsoft Entra ID** (`settings.entra.example.json`):
    ```json
    {
      "apiKeyHelper": "/usr/local/bin/aigw-token",
      "env": {
        "ANTHROPIC_BASE_URL": "https://<gateway-host>",
        "ANTHROPIC_MODEL": "<model-id>",
        "AIGW_AUTH_MODE": "device",
        "OIDC_ISSUER": "https://login.microsoftonline.com/<tenant-id>/v2.0",
        "OIDC_CLIENT_ID": "<entra-app-client-id>",
        "OIDC_SCOPE": "openid profile offline_access api://<entra-app-client-id>/completions.write",
        "AIGW_DEVICE_PKCE": "0"
      }
    }
    ```
- **Windows** (`%USERPROFILE%\.claude\settings.json`) — use `settings.windows.okta.example.json`,
  `settings.windows.entra.example.json`, `settings.windows.pingone.example.json`, `settings.windows.idira.example.json`,
  or `settings.windows.example.json`. The `env` block is identical; choose the `apiKeyHelper` path matching your install
  location:
  - **Machine-wide (`C:\ProgramData\aigw-token`):**
    `"apiKeyHelper": "C:\\ProgramData\\aigw-token\\aigw-token.cmd"`
  - **Per-user (`$env:LOCALAPPDATA\aigw-token\bin`, portable across users):**
    `"apiKeyHelper": "\"%LOCALAPPDATA%\\aigw-token\\bin\\aigw-token.cmd\""` *(Claude Code runs `apiKeyHelper` via
    `cmd.exe` on Windows, which expands `%LOCALAPPDATA%`; inner quotes handle usernames with spaces)*

  ```json
  {
    "apiKeyHelper": "C:\\ProgramData\\aigw-token\\aigw-token.cmd",
    "env": {
      "ANTHROPIC_BASE_URL": "https://<gateway-host>",
      "ANTHROPIC_MODEL": "<model-id>",
      "AIGW_AUTH_MODE": "device",
      "OIDC_ISSUER": "https://login.microsoftonline.com/<tenant-id>/v2.0",
      "OIDC_CLIENT_ID": "<entra-app-client-id>",
      "OIDC_SCOPE": "openid profile offline_access api://<entra-app-client-id>/completions.write",
      "AIGW_DEVICE_PKCE": "0"
    }
  }
  ```
- **Other OIDC IdPs:** start from `settings.example.json` (macOS/Linux) or `settings.windows.example.json` (Windows)
  and fill in your IdP's issuer, client ID and scopes.
- *(Optional)* If your workspace does **not** have a **User API Key Configuration** set (step 1a) and inline
  configurations are not blocked (step 3b), add `"ANTHROPIC_CUSTOM_HEADERS": "x-portkey-config: <config-id>"` to `env`.

**Option B: wrapper.**
- **macOS / Linux:** Put `tok` next to `aigw-token`, edit its `OIDC_ISSUER`, `OIDC_CLIENT_ID` and `OIDC_SCOPE`, and set
  `"apiKeyHelper": "/path/to/tok"`.
- **Windows:** Put `tok.ps1` and `tok.cmd` next to `aigw-token.ps1`, edit `tok.ps1` with your IdP values, and set
  `"apiKeyHelper": "C:\\ProgramData\\aigw-token\\tok.cmd"` (machine-wide) or
  `"apiKeyHelper": "\"%LOCALAPPDATA%\\aigw-token\\bin\\tok.cmd\""` (per-user).
- Keep `ANTHROPIC_BASE_URL` (and `ANTHROPIC_MODEL` if used) in the settings `env`.

Either way: **don't set `ANTHROPIC_API_KEY` or `ANTHROPIC_AUTH_TOKEN`** (they override the helper; `ANTHROPIC_AUTH_TOKEN`
also disables the re-run on 401/expiry). Start Claude Code from a shell that doesn't export a gateway key.

## Verify

**macOS / Linux:**
```bash
tok login          # or: aigw-token login (with the env vars set) — shows the link, waits for approval
tok status         # token claims + seconds to expiry (never the token itself)
```

**Windows (PowerShell):**
```powershell
& "$env:LOCALAPPDATA\aigw-token\bin\tok.cmd" login    # or C:\ProgramData\aigw-token\tok.cmd
& "$env:LOCALAPPDATA\aigw-token\bin\tok.cmd" status
```

- `status` shows `sub`, `email_id`, `scopes` (`completions.write`), `portkey_workspace` (and `portkey_oid` on SaaS), no
  `email` claim, an `expires_in` matching your IdP policy (e.g. ~900 s in Okta, ~3600 s in Entra ID), and
  `refresh_token: "cached"`.
- **After changing IdP claims or manifest settings:** `status` is read-only and never contacts the IdP. Run `logout`,
  then `login`, then `status` to mint a fresh token with the updated claims.
- **Testing in isolation (without touching your main `~/.claude/settings.json`):** Point `CLAUDE_CONFIG_DIR` at a
  temporary folder containing your test `settings.json`:
  - macOS/Linux: `CLAUDE_CONFIG_DIR=/tmp/claude-aigw-test claude`
  - Windows (PowerShell): `$env:CLAUDE_CONFIG_DIR = 'C:\temp\claude-aigw-test'; claude`
- In Claude Code, a session longer than the access token lifetime keeps working (silent renewal).
- In **Strata Cloud Manager → AI Security → AI Gateway → Observability → Logs**, confirm requests show the user's email
  (`email_id`) and `auth_type=JWT`.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `aigw-token: set AIGW_AUTH_MODE (device or client-credentials)` in Claude Code `/status` | `apiKeyHelper` ran without the `env` block (common with project-level `.claude/settings.local.json`). Use **Option B** (`tok` / `tok.cmd`), or place the config in user `~/.claude/settings.json` / `CLAUDE_CONFIG_DIR` |
| `…\aigw-token.cmd is not recognized` (Windows) | Confirm both `aigw-token.cmd` and `aigw-token.ps1` exist at that path (per-user installs use `\bin`), use `%LOCALAPPDATA%` (not `$env:LOCALAPPDATA`), escape `\` as `\\`, and wrap paths with spaces in `\"...\"` |
| `invalid_request: PKCE code challenge should be specified…` (Okta) | Set `AIGW_DEVICE_PKCE=0` |
| `access_denied` or `no_matching_policy` (Okta) | User not assigned to the app, or no access policy rule allows Device Authorization for this app (step 2a) |
| `AADSTS7000218` / client secret required (Entra ID) | Enable **Allow public client flows: Yes** under **Authentication → Advanced settings** (step 2b) |
| `AADSTS53003` / blocked by Conditional Access (Entra ID) | Your tenant blocks Device Code Flow via Conditional Access; allow/exclude this app & group, or use an Authorization Code + PKCE helper (see [AUTH-FLOWS.md](AUTH-FLOWS.md)) |
| `AADSTS65001` or asks for administrator approval (Entra ID) | Click **Grant admin consent** under **API permissions** (step 2b) |
| `AADSTS50146` or `AADSTS501461` (Entra ID) | Set `"acceptMappedClaims": true` in the app manifest and ensure `OIDC_SCOPE` includes `api://<client-id>/completions.write` (step 2b) |
| `User is not assigned to the client application` (Okta), `AADSTS50105` (Entra ID), or `access_denied` (Idira / PingOne) | Assign the user/group to the app, or check whether the browser approved under a different IdP session (use a private window, sign in as the assigned user, get a fresh code) |
| `invalid_scope` (PingOne) | Ensure `completions.write` is added on the custom resource (step 2c) and allowed under the app's **Resources** |
| `the IdP doesn't advertise device_authorization_endpoint` (e.g. Idira) | The IdP app does not expose RFC 8628 device authorization; use an Authorization Code + PKCE helper per the reference guide (see [AUTH-FLOWS.md](AUTH-FLOWS.md)) |
| Token renewal fails with `invalid_client` (Idira) | The Idira tenant refuses refresh requests without a client secret for this app; contact Idira support to allow public-client refresh |
| `401 JWT verification failed: fetch failed` (Entra ID) | Replace `login.microsoftonline.com` with `login.windows.net` in the SCM JWKS URL (step 3a), keeping `?appid=<client-id>` and keeping `OIDC_ISSUER` as `login.microsoftonline.com` |
| `401` / invalid signature or `nonce` header in JWT (Entra ID) | Missing `api://<client-id>/completions.write` in `OIDC_SCOPE` (Entra issued a Microsoft Graph token), `requestedAccessTokenVersion` not set to `2` (v1 token with `sts.windows.net` issuer), or missing `?appid=<client-id>` on the JWKS URL |
| `401 No matching key found for kid` | JWKS URL in SCM doesn't match the issuer/app, or was just changed (wait ~1 minute for propagation) |
| `401` (general) or `401 Invalid API Key. Error Code: 03` | `portkey_workspace` missing/wrong, `portkey_oid` missing/wrong (SaaS), not a JWT, or JWT auth off / wrong gateway |
| `403 … Error Code: 033` | `scopes` claim missing `completions.write` (both Okta and Entra put delegated scopes in `scp` by default), or an `email` claim for a non-member |
| `400` asking for `x-portkey-config` | Set **User API Key Configuration** on the workspace (step 1a), or pass `ANTHROPIC_CUSTOM_HEADERS: "x-portkey-config: <config-id>"` if inline configs are allowed |
| Vertex `"thinking.type.enabled" is not supported…` | Config forces a different model than Claude Code requested; use a provider-only config or set Claude Code's model IDs to match |
| Helper hangs or `apiKeyHelper failed: timed out` | Use this patched copy (`AIGW_HTTP_TIMEOUT`) |
| Browser sign-in at every token expiry | Missing `offline_access` in `OIDC_SCOPE`, or Refresh Token grant not enabled |
| `status` says refresh token "cached" but renewal fails `invalid_grant` | Refresh token was revoked or expired at the IdP; run `login` again |

Sign out / revoke: `tok logout` deletes the local cache and revokes the refresh token at the IdP when the IdP advertises
a `revocation_endpoint` in OIDC discovery (supported by Okta; Microsoft Entra ID does not advertise a revocation endpoint,
so `logout` clears the local cache only).
