# Authorization Code + PKCE Flow (Localhost Callback)

Setup guide for the **OAuth 2.0 Authorization Code + PKCE with `127.0.0.1` loopback callback** flow, aligned directly
with the
[Palo Alto Networks Prisma AIRS AI Gateway OIDC JWT reference guide](https://live.paloaltonetworks.com/t5/community-blogs/how-to-configure-idira-microsoft-entra-id-okta-pingone-sign-in/ba-p/1432851).

> **Status:** IdP configuration guide is complete below; a cross-platform helper implementation for this folder is
> planned next. If you need a ready-to-run helper today (Bash on macOS/Linux + native PowerShell on Windows), see
> **[../device-flow/README.md](../device-flow/README.md)**. See **[../AUTH-FLOWS.md](../AUTH-FLOWS.md)** for a full
> comparison of the two flows.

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

Unlike the Device Authorization flow in [../device-flow/](../device-flow/), this flow uses **Authorization Code + PKCE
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

## 4. Credential Helper (Planned)

*A cross-platform Authorization Code + PKCE helper implementation (single binary with localhost callback + OS keychain
support) will live in this directory.* Until then, see the
[Palo Alto Networks reference guide](https://live.paloaltonetworks.com/t5/community-blogs/how-to-configure-idira-microsoft-entra-id-okta-pingone-sign-in/ba-p/1432851)
or use the ready-to-run Device Authorization helper in **[../device-flow/](../device-flow/)**.
