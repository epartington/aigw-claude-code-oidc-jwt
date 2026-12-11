# Choosing an OAuth 2.0 Flow: Device Authorization vs. Authorization Code + PKCE

This repository's `aigw-token` helper implements the **OAuth 2.0 Device Authorization Grant (RFC 8628)**, while the
[Palo Alto Networks Prisma AIRS AI Gateway OIDC JWT reference guide](https://live.paloaltonetworks.com/t5/community-blogs/how-to-configure-idira-microsoft-entra-id-okta-pingone-sign-in/ba-p/1432851)
assumes a compiled credential helper using **OAuth 2.0 Authorization Code + PKCE with a localhost (`127.0.0.1`) callback**.

Both flows authenticate users as a **public OIDC client** (no client secret on developer workstations) and produce the
same short-lived JWT access tokens and silent refresh tokens for the Prisma AIRS AI Gateway. They differ in how the
initial interactive sign-in happens, what they require from the OS and IdP, and how enterprise security teams evaluate
them.

> **3P Inference vs. Anthropic Enterprise Per-Seat:** Both [3p-device-flow/](3p-device-flow/) and
> [3p-auth-code-pkce/](3p-auth-code-pkce/) plug into Claude Code's **`apiKeyHelper`**, which is for **3P inference /
> gateway-managed provider credentials** (Bedrock, Vertex, Foundry, or a gateway-managed Anthropic API key). For
> **Anthropic Enterprise per-seat (`claude login`) passthrough**, `apiKeyHelper` cannot be used because it overwrites
> Anthropic's OAuth token—the IdP JWT must travel in `x-portkey-api-key` while `Authorization: Bearer` is preserved for
> Anthropic (see [README.md](README.md#deployment-modes-3p-inference-vs-anthropic-enterprise-per-seat)).

---

## Side-by-Side Comparison

| Dimension | Device Authorization Flow (`aigw-token`, RFC 8628) | Authorization Code + PKCE + Localhost Callback (Reference Guide) |
|---|---|---|
| **Sign-in mechanism** | Helper POSTs to `device_authorization_endpoint`, prints a URL + short code, and polls `token_endpoint` until approved. | Helper binds a temporary HTTP server on `127.0.0.1:<port>/callback`, opens the system browser to `authorization_endpoint` with PKCE, receives the code via redirect, and exchanges it at `token_endpoint`. |
| **IdP app configuration** | Public client + **Device Authorization** grant (Okta) or **Allow public client flows** (Entra ID). No redirect URIs required. | Public client + **Authorization Code** grant + **PKCE required** + `http://127.0.0.1:<port>/callback` redirect URIs. |
| **Token renewal** | Silent renewal via `refresh_token` (supports refresh token rotation). | Silent renewal via `refresh_token` (supports refresh token rotation). |
| **First-time UX** | User opens/copies the printed URL, confirms the code in a browser, approves, and re-sends their Claude Code message (or runs `tok login` once beforehand). | Browser opens automatically, user completes SSO/MFA, redirect closes the loop, and Claude Code continues immediately. |
| **Remote / SSH / containers** | Works natively over SSH, devcontainers, WSL, and remote VMs (can approve from any browser/device). | Requires local browser access and loopback connectivity (breaks over SSH/containers unless port-forwarded). |
| **OS & runtime dependencies** | Pure HTTP client only (`curl`/`jq`/`openssl` in Bash on macOS/Linux, or built-in .NET in PowerShell on Windows—no listening socket, no browser launcher, no compilation). | Requires an embedded HTTP server and OS browser launcher; best implemented as a compiled binary (Go, Rust, etc.). |
| **Local firewall / EDR impact** | Never opens a listening TCP port. | Temporarily binds a loopback port on `127.0.0.1` (can occasionally prompt local firewall/EDR controls). |

---

## Security Considerations

**Authorization Code + PKCE is the stronger flow for local developer workstations** and is generally preferred for
broad enterprise rollouts:

1. **Device code phishing exposure:** Device Authorization is intentionally designed so *any* browser on *any* device
   can approve a code. Attackers abuse this by initiating a device flow and tricking a user into entering the code on
   the legitimate IdP sign-in page, handing the attacker the resulting tokens.
2. **Enterprise Conditional Access / IdP blocks:** Because of device code phishing, Microsoft's security baselines
   explicitly recommend **blocking Device Code Flow via Entra ID Conditional Access**, and many Okta administrators
   disable the Device Authorization grant tenant-wide or restrict it to specific apps/groups.
3. **PKCE request binding:** Authorization Code + PKCE cryptographically binds the browser sign-in to the exact local
   process that initiated it (`code_challenge` / `code_verifier`), preventing authorization code interception. RFC 8628
   Device Flow does not define PKCE (and Okta rejects `code_verifier` on device-flow token requests, which is why
   `aigw-token` sets `AIGW_DEVICE_PKCE=0`).
4. **Loopback locality:** With a `127.0.0.1` callback, the authorization code is delivered only to the process listening
   on the same machine. Device Flow has no locality check between the requesting terminal and the approving browser.

**Security controls shared by both flows:**
- **Public client (no client secret):** Nothing secret is embedded in configs or distributed to developer machines.
- **Short-lived access tokens + refresh token rotation:** Limits blast radius if a token is exposed (Okta's *Rotate
  token after every use* is supported by `aigw-token`).
- **Explicit app assignment:** Only assigned users/groups can request tokens (and Entra Conditional Access / Okta sign-on
  policies still enforce MFA and device compliance during sign-in).
- **Least-privilege local cache:** `aigw-token` writes tokens with `umask 077` (mode `600`). A compiled helper can
  optionally store refresh tokens in the OS keychain (macOS Keychain, Windows Credential Manager, Linux Secret Service).

---

## When to Choose Each Flow (Likely Enterprise Choices)

- **Choose Device Authorization (`aigw-token` as-is) when:**
  - You want **zero-build, transparent scripts** (Bash on macOS/Linux, native PowerShell on Windows) for a PoC, pilot, or
    team without compiling binaries.
  - Developers frequently run Claude Code over **SSH, remote VMs, devcontainers, or cloud workspaces** where a local
    browser callback to `127.0.0.1` isn't available.
  - Your security team allows Device Authorization scoped narrowly to this specific app and assigned developer group.

- **Choose Authorization Code + PKCE (compiled binary, per the
  [Palo Alto Networks reference guide](https://live.paloaltonetworks.com/t5/community-blogs/how-to-configure-idira-microsoft-entra-id-okta-pingone-sign-in/ba-p/1432851))
  when:**
  - Your organization **blocks Device Code Flow** in Entra ID Conditional Access or Okta policy.
  - You are rolling out to a large fleet of **native Windows and macOS** workstations and want zero shell/WSL
    dependencies plus one-click browser sign-in.
  - Security review requires PKCE enforcement and OS keychain storage for refresh tokens.

*(Note: Production helpers often implement Authorization Code + PKCE as the default for local desktops and fall back to
Device Authorization only when running in a headless/SSH session—provided IdP policy permits it.)*

---

## Divergences Between the Reference Guide and This Repository (`aigw-token`)

The [3p-device-flow/README.md](3p-device-flow/README.md) guide aligns with the
[Palo Alto Networks reference guide](https://live.paloaltonetworks.com/t5/community-blogs/how-to-configure-idira-microsoft-entra-id-okta-pingone-sign-in/ba-p/1432851)
(and [3p-auth-code-pkce/README.md](3p-auth-code-pkce/README.md)) for **Strata Cloud Manager setup, JWT claims,
scopes, and JWKS URLs**, and diverges **only where required for the Device Authorization flow**:

| Area | Reference Guide (Auth Code + PKCE) | This Repo (`aigw-token`, Device Flow) |
|---|---|---|
| **Okta — App grant types** | **Authorization Code** + **Refresh Token**; *Require PKCE* checked. | **Device Authorization** + **Refresh Token**. *(You can keep Authorization Code enabled if sharing the app, but Device Authorization must be enabled.)* |
| **Okta — Redirect URIs** | `http://127.0.0.1:8126/callback` (and `8127`, `8128`). | Not used by Device Flow (Okta still requires a placeholder redirect URI when creating a Native App, which is unused at runtime). |
| **Okta — Access Policy rule** | Allows **Authorization Code** grant. | Must allow **Device Authorization** grant (plus **Refresh Token**). |
| **Okta — PKCE flag** | PKCE required (`S256`). | Must set `AIGW_DEVICE_PKCE=0` (Okta rejects `code_verifier` on device-flow token requests). |
| **Entra ID — Public client / redirects** | Sets `"publicClient": { "redirectUris": ["http://127.0.0.1/callback"] }` in the app manifest. | Must enable **Authentication → Advanced settings → Allow public client flows: Yes** (`"isFallbackPublicClient": true` in manifest) so Entra accepts device code requests without a client secret. Redirect URIs are not used. |
| **Entra ID — Conditional Access** | Works under baselines that block Device Code Flow. | Requires Device Code Flow to be **allowed** (or excluded for this app/group) in Conditional Access policies. |
| **Entra ID — PKCE flag** | PKCE required (`S256`). | Set `AIGW_DEVICE_PKCE=0` (Entra's device code flow does not use PKCE). |
| **PingOne — Grant types & redirects** | **Authorization Code** (`S256_REQUIRED`) + **Refresh Token** + `127.0.0.1` redirect URIs. | Enable **Device Authorization** + **Refresh Token** (redirect URIs unused; set `AIGW_DEVICE_PKCE=0`). |
| **Idira — Device flow support** | Custom OIDC web app with **Authorization Code + PKCE** + `127.0.0.1` redirect URIs. | Requires `device_authorization_endpoint` in OIDC discovery. Standard Idira custom OIDC web apps typically do not advertise it—if absent, use an Auth Code + PKCE helper per the reference guide. |
| **Everything else** | SCM workspace slug (`portkey_workspace`), SaaS org ID (`portkey_oid`), `scopes` (or `scope` on PingOne) = `completions.write`, `email_id`, JWKS URL (with `?appid=<client-id>` for Entra), Block Inline Configurations, `OIDC_SCOPE` values. | **Identical.** |
