# Claude Code → Prisma AIRS AI Gateway with IdP JWTs

Authenticate Claude Code to a Prisma AIRS AI Gateway (SaaS or hybrid) using short-lived JWTs from your identity
provider (IdP) instead of a static gateway key. Works with any OIDC IdP, with setup guides for **Okta**, **Microsoft
Entra ID**, **PingOne**, and **Idira**, aligned with the
[Palo Alto Networks Prisma AIRS AI Gateway OIDC JWT reference guide](https://live.paloaltonetworks.com/t5/community-blogs/how-to-configure-idira-microsoft-entra-id-okta-pingone-sign-in/ba-p/1432851).

## Choose an Authentication Flow

This repository is organized into two OAuth 2.0 public-client flows. See **[AUTH-FLOWS.md](AUTH-FLOWS.md)** for a full
comparison of UX, OS dependencies, security posture (including Entra ID Conditional Access device-code blocks), and
exact IdP setup divergences.

| Flow | Directory | Status | Best for |
|---|---|---|---|
| **Device Authorization (RFC 8628)** | [device-flow/](device-flow/) | Ready (macOS, Linux, Windows) | Zero-build scripts (Bash + native PowerShell), SSH / remote VMs / devcontainers, fast PoCs where IdP permits device code flow. |
| **Authorization Code + PKCE (localhost callback)** | [auth-code-pkce/](auth-code-pkce/) | Ready (macOS, Linux, Windows) | Enterprise desktop rollouts, tenants that block Device Code Flow via Conditional Access, one-click browser SSO, and Idira custom OIDC apps. |

## Repository Layout

```text
.
├── README.md                 # High-level overview & shared Strata Cloud Manager gateway setup
├── AUTH-FLOWS.md             # Comparison of Device Flow vs. Auth Code + PKCE & enterprise security guidance
├── LICENSE                   # MIT (original aigw-token © thresh97; modifications & docs © David Spears)
├── device-flow/              # RFC 8628 Device Authorization scripts (Bash & Windows PowerShell) + settings templates
│   ├── README.md
│   ├── aigw-token            # macOS / Linux Bash helper
│   ├── aigw-token.ps1/.cmd   # Native Windows PowerShell helper + .cmd shim
│   ├── tok / tok.ps1/.cmd    # Optional wrappers for terminal login/status/logout
│   └── settings*.example.json
└── auth-code-pkce/           # Authorization Code + PKCE (127.0.0.1 callback) per PANW reference guide
    ├── README.md
    ├── aigw-token-pkce       # macOS / Linux Python 3 helper (stdlib only)
    ├── aigw-token-pkce.ps1/.cmd  # Native Windows PowerShell helper + .cmd shim
    ├── tok / tok.ps1/.cmd    # Optional wrappers for terminal login/status/logout
    └── settings*.example.json
```

## Shared Prerequisites: Strata Cloud Manager & Gateway (admin, once)

These gateway steps are identical for both flows. Complete them alongside your chosen flow's IdP setup:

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
- **[device-flow/README.md](device-flow/README.md)** — Device Authorization Grant (`aigw-token`)
- **[auth-code-pkce/README.md](auth-code-pkce/README.md)** — Authorization Code + PKCE (`127.0.0.1` callback)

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
- Need **SSH / remote VM / devcontainer** support or Bash-only tooling? Go to **[device-flow/README.md](device-flow/README.md)**.
- Deploying to **desktop workstations** (especially Entra ID tenants blocking Device Code Flow, or Idira)? Go to
  **[auth-code-pkce/README.md](auth-code-pkce/README.md)**.
