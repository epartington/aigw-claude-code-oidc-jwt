# Claude Code → Prisma AIRS AI Gateway with IdP JWTs

Authenticate Claude Code to a Prisma AIRS AI Gateway (SaaS or hybrid) using short-lived JWTs from your identity
provider (IdP) instead of a static gateway key. Works with any OIDC IdP, with setup guides for **Okta**, **Microsoft
Entra ID**, **PingOne**, and **Idira**, aligned with the
[Palo Alto Networks Prisma AIRS AI Gateway OIDC JWT reference guide](https://live.paloaltonetworks.com/t5/community-blogs/how-to-configure-idira-microsoft-entra-id-okta-pingone-sign-in/ba-p/1432851).

## Deployment Modes: 3P Inference vs. Anthropic Enterprise Per-Seat

Before picking a folder, identify how Claude Code authenticates to your downstream model provider:

| Mode | Downstream Model Provider | How Auth Works | Folder(s) | Status |
|---|---|---|---|---|
| **3P Inference (`apiKeyHelper`)** | **Gateway-managed credentials:** Amazon Bedrock, Google Vertex AI, Azure AI Foundry, or a gateway-managed Anthropic API key | Claude Code's `apiKeyHelper` puts the IdP JWT into `Authorization: Bearer` / `x-api-key`. The gateway validates the JWT and injects its own upstream provider credentials. **Does NOT work for Anthropic Enterprise per-seat (`claude login`) passthrough** (`apiKeyHelper` replaces Anthropic's OAuth token, causing Anthropic to return `x-api-key missing or invalid`). | [3p-device-flow/](3p-device-flow/)<br>[3p-auth-code-pkce/](3p-auth-code-pkce/) | **Ready** (macOS, Linux, Windows) |
| **Anthropic Enterprise Per-Seat + 3P (`customHeadersHelper`)** | **Anthropic Enterprise seats (`claude login`)** and/or 3P providers | **Recommended on Claude Code v2.1.341+:** Native [`customHeadersHelper`](https://code.claude.com/docs/en/settings-reference#customheadershelper) injects `{"x-portkey-api-key": "<idp-jwt>"}` in memory alongside `claude login` (`Authorization: Bearer`)—no proxy, no hooks, 100% immutable `managed-settings.json`. | [enterprise-3p-customheadershelper/](enterprise-3p-customheadershelper/) | **Ready** (macOS, Linux, Windows) |
| **Anthropic Enterprise Per-Seat + 3P (Local Proxy)** | **Anthropic Enterprise seats (`claude login`)** and/or 3P providers | Keeps `claude login` untouched in `Authorization: Bearer` (no `apiKeyHelper`) and injects the IdP JWT into `x-portkey-api-key` in memory via a local loopback proxy with HTTP `498` fail-fast (inspired by [thresh97/aigw-claude-code-native-login](https://github.com/thresh97/aigw-claude-code-native-login)). | [enterprise-proxy/](enterprise-proxy/) | **Ready** (macOS, Linux, Windows) |
| **Anthropic Enterprise Per-Seat + 3P (File / Hooks)** | **Anthropic Enterprise seats (`claude login`)** and/or 3P providers | Same two-header auth **without** a local proxy: Claude Code `UserPromptSubmit` & `StopFailure` hooks keep `x-portkey-api-key` fresh in `settings.json` and block prompts if signed out. | [enterprise-hooks/](enterprise-hooks/) | **Ready** (macOS, Linux, Windows) |

## Choose an OAuth 2.0 Flow (3P Inference)

Both 3P inference directories use Claude Code's `apiKeyHelper`. See **[AUTH-FLOWS.md](AUTH-FLOWS.md)** for a full
comparison of UX, OS dependencies, security posture (including Entra ID Conditional Access device-code blocks), and
exact IdP setup divergences.

| Flow | Mode | Directory | Status | Best for |
|---|---|---|---|---|
| **Device Authorization (RFC 8628)** | 3P Inference (`apiKeyHelper`) | [3p-device-flow/](3p-device-flow/) | Ready (macOS, Linux, Windows) | Zero-build scripts (Bash + native PowerShell), SSH / remote VMs / devcontainers, fast PoCs where IdP permits device code flow. |
| **Authorization Code + PKCE (localhost callback)** | 3P Inference (`apiKeyHelper`) | [3p-auth-code-pkce/](3p-auth-code-pkce/) | Ready (macOS, Linux, Windows) | Enterprise desktop rollouts, tenants that block Device Code Flow via Conditional Access, one-click browser SSO, and Idira custom OIDC apps. |

## Repository Layout

```text
.
├── README.md                     # High-level overview, 3P vs. Enterprise mode guide & shared SCM gateway setup
├── AUTH-FLOWS.md                 # Comparison of Device Flow vs. Auth Code + PKCE & enterprise security guidance
├── ENTERPRISE-DEPLOYMENT.md      # MDM packaging (Jamf/Intune), managed-settings.json & immutable vs. writable files
├── LICENSE                       # MIT (original aigw-token © thresh97; modifications & docs © David Spears)
├── 3p-device-flow/               # 3P Inference (apiKeyHelper) — RFC 8628 Device Authorization (Bash & PowerShell)
│   ├── README.md
│   ├── aigw-token                # macOS / Linux Bash helper
│   ├── aigw-token.ps1/.cmd       # Native Windows PowerShell helper + .cmd shim
│   ├── tok / tok.ps1/.cmd        # Optional wrappers for terminal login/status/logout
│   └── settings*.example.json
├── 3p-auth-code-pkce/            # 3P Inference (apiKeyHelper) — Auth Code + PKCE (127.0.0.1 callback)
│   ├── README.md
│   ├── aigw-token-pkce           # macOS / Linux Python 3 helper (stdlib only)
│   ├── aigw-token-pkce.ps1/.cmd  # Native Windows PowerShell helper + .cmd shim
│   ├── tok / tok.ps1/.cmd        # Optional wrappers for terminal login/status/logout
│   └── settings*.example.json
├── enterprise-3p-customheadershelper/ # Anthropic Enterprise (claude login) + 3P — native customHeadersHelper (v2.1.341+)
│   ├── README.md
│   ├── ENTERPRISE-DEPLOYMENT.md  # Fleet/MDM rollout guide (Jamf/Intune, managed-settings.json, code signing)
│   ├── aigw-token-pkce           # macOS / Linux all-in-one PKCE + headers helper (Python 3 stdlib only)
│   ├── aigw-token-pkce.ps1/.cmd  # Native Windows all-in-one PKCE + headers helper + .cmd shim
│   ├── config.example.json       # Shared OS-agnostic IdP config (OIDC_ISSUER, OIDC_CLIENT_ID, OIDC_SCOPE)
│   ├── passthrough-config.example.json
│   └── settings*.example.json
├── enterprise-proxy/             # Anthropic Enterprise per-seat (claude login) + 3P — Local loopback proxy
│   ├── README.md
│   ├── aigw-proxy                # macOS / Linux Python 3 loopback proxy (stdlib only, SSE streaming)
│   ├── aigw-proxy.ps1/.cmd       # Native Windows PowerShell loopback proxy (HttpListener, SSE streaming)
│   ├── run-proxy / run-proxy.ps1/.cmd
│   ├── passthrough-config.example.json
│   └── settings.example.json
└── enterprise-hooks/             # Anthropic Enterprise per-seat (claude login) + 3P — No-proxy File/Hook mode
    ├── README.md
    ├── aigw-hook                 # macOS / Linux Python 3 hook script (precheck, stop-failure, sync)
    ├── aigw-hook.ps1/.cmd        # Native Windows PowerShell hook script + .cmd shim
    ├── run-hook / run-hook.ps1/.cmd
    ├── passthrough-config.example.json
    └── settings*.example.json
```

## Shared Prerequisites: Strata Cloud Manager & Gateway (admin, once)

These gateway steps are identical across flows. Complete them alongside your chosen flow's IdP setup:

### 1. Collect values from Strata Cloud Manager
- **Workspace slug & User API Key Configuration:**
  **Strata Cloud Manager → AI Security → AI Gateway → Workspace Control → `<workspace>` → General**
  - Copy the **workspace slug** (top right, e.g. `ws-example-1a2b3c`) for the `portkey_workspace` claim.
  - Ensure **User API Key Configuration** is set (prefer a provider-only config; forcing `override_params.model` breaks
    Claude Code when it requests a different model).
- **Organisation ID (SaaS gateway only — skip on hybrid):**
  Hybrid gateways set `JWT_ENABLED=ON` in Helm values and supply their own organisation ID. On a **SaaS** gateway, copy
  `ORGANISATIONS_TO_SYNC` from a temporary hybrid gateway registration's `values.yaml` (**Admin Settings → Gateway
  Registration → Add New Gateway** → **Configure Gateway Deployment** → copy `ORGANISATIONS_TO_SYNC` → delete the
  temporary gateway; do not save the other secrets shown). Use this for the `portkey_oid` claim.

### 2. Configure your IdP
Follow the IdP setup steps in the folder for your chosen flow:
- **[3p-device-flow/README.md](3p-device-flow/README.md)** — 3P Inference · Device Authorization Grant (`aigw-token`)
- **[3p-auth-code-pkce/README.md](3p-auth-code-pkce/README.md)** — 3P Inference · Authorization Code + PKCE (`127.0.0.1` callback)

### 3. Point the AIRS AI Gateway at your IdP
- **JWT Authentication:** **Strata Cloud Manager → AI Security → AI Gateway → Admin Settings → Authentication → JWT
  Authentication** — turn on **JWT Authentication**, select **JWKS URL**, paste your IdP's JWKS URL, leave **JWT
  Validation Settings** empty, and click **Save**:
  - **Okta:** `https://<your-okta-domain>/oauth2/<auth-server-id>/v1/keys`
  - **Microsoft Entra ID:** `https://login.microsoftonline.com/<tenant-id>/discovery/v2.0/keys?appid=<client-id>`
    *(the `?appid=` parameter is required for apps with custom claims; if the gateway reports `fetch failed`, use
    `login.windows.net` in the JWKS URL while keeping `login.microsoftonline.com` as the issuer)*
  - **PingOne:** `https://auth.pingone.com/<environment-id>/as/jwks` *(use your region's host)*
  - **Idira:** `https://<your-tenant>.id.cyberark.cloud/OAuth2/Keys/<app-id>`
  - Applies org-wide across gateways (multiple URLs can be comma-separated on gateway 2.21+) and propagates in ~1 min.
- **Block Inline Configurations:** **Admin Settings → Security → Inline Configuration** → turn on **Block Inline
  Configurations** so clients always use the workspace's **User API Key Configuration**.

## Next Steps
- **3P inference over SSH / remote VMs / devcontainers** (or Bash-only tooling): go to
  **[3p-device-flow/README.md](3p-device-flow/README.md)**.
- **3P inference on desktop workstations** (especially Entra ID tenants blocking Device Code Flow, or Idira): go to
  **[3p-auth-code-pkce/README.md](3p-auth-code-pkce/README.md)**.
- **Anthropic Enterprise per-seat (`claude login`) + 3P combined:**
  - Local proxy (in-memory JWT, instant `498` fail-fast): **[enterprise-proxy/README.md](enterprise-proxy/README.md)**
  - No-proxy script/hooks (`UserPromptSubmit` + `StopFailure`): **[enterprise-hooks/README.md](enterprise-hooks/README.md)**
- **Enterprise MDM rollout & security hardening** (Jamf/Intune packaging, `managed-settings.json`, immutable vs.
  writable files): **[ENTERPRISE-DEPLOYMENT.md](ENTERPRISE-DEPLOYMENT.md)**
