# Enterprise & Fleet Deployment Guide (`customHeadersHelper` Mode)

This guide covers packaging, securing, and rolling out **`enterprise-3p-customheadershelper`** across managed macOS,
Windows, and Linux developer fleets using **Jamf Pro**, **Kandji**, **Mosyle**, **Microsoft Intune**, **SCCM**, or
configuration management tools (**Ansible**, **Chef**, **Puppet**).

---

## 1. Why `customHeadersHelper` Is Ideal for Fleet Rollout

Compared to local proxy or hook-based setups, Claude Code's native
[`customHeadersHelper`](https://code.claude.com/docs/en/settings-reference#customheadershelper) (requires **Claude Code
v2.1.341+**) removes almost all endpoint operational overhead:

- **100% immutable `managed-settings.json`:** No split config and no JWTs written to `~/.claude/settings.json`.
- **No background service:** No macOS `LaunchAgent`, Windows Scheduled Task, or `systemd` unit to monitor or restart.
- **No loopback port:** Safe on shared, VDI, and multi-user machines with zero port collisions.
- **Single package for Enterprise + 3P:** Supports Anthropic Enterprise per-seat (`claude login`) passthrough and 3P
  inference (Bedrock, Vertex, Foundry) through the same Prisma AIRS AI Gateway.
- **Zero embedded secrets:** PKCE (`3p-auth-code-pkce/`) and Device Flow (`3p-device-flow/`) are OAuth 2.0 public
  clients—no client secrets or static gateway keys ever live inside MDM packages.

---

## 2. Defense-in-Depth Control Boundaries

| Layer | Control | What it enforces |
|---|---|---|
| **Endpoint (MDM)** | Read-only scripts in `/opt/aigw/bin` or `C:\Program Files\aigw\bin` + immutable `managed-settings.json` | Locks `ANTHROPIC_BASE_URL` and `customHeadersHelper` so users cannot redirect traffic or swap scripts |
| **Prisma AIRS AI Gateway** *(primary boundary)* | **JWT Authentication** + **Block Inline Configurations = ON** + IdP claims (`portkey_workspace`, `portkey_oid` on SaaS) | Prevents guardrail bypass, workspace switching, or custom `x-portkey-provider` / `x-portkey-config` overrides |
| **Identity Provider (IdP)** | Bundled **PKCE** (`aigw-token-pkce*`; see [../AUTH-FLOWS.md](../AUTH-FLOWS.md)) + Conditional Access (compliant device + phishing-resistant MFA) + short access token TTLs (50–60 min) | Blocks unmanaged devices and device-code phishing; ensures fast revocation on offboarding |
| **Network / SASE** *(optional hard boundary)* | Allow workstation inference egress only to your AI Gateway FQDN *(keep Anthropic's OAuth login host reachable for `claude login`)*; block direct `api.anthropic.com` / 3P endpoints | Prevents gateway bypass via alternate CLIs or manual environment overrides |

> **Important `managed-settings.json` security note:** Claude Code attaches `customHeadersHelper` headers to all model
> requests (and to Claude sign-in requests when configured in `managed-settings.json`). Always lock
> `ANTHROPIC_BASE_URL` to your AI Gateway in the **same** `managed-settings.json` so the IdP JWT is never sent to an
> unintended endpoint. Do **not** set `ANTHROPIC_CUSTOM_HEADERS` in `managed-settings.json` if you want user-scoped
> `customHeadersHelper` overrides to work during pilot testing.

---

## 3. Immutable vs. User-Writable File Matrix

| Artifact | macOS / Linux | Windows | Owner & ACL | MDM-Managed? | User-Writable? |
|---|---|---|---|---|---|
| **Token & header scripts** (`aigw-token-pkce*`, `tok*`, `aigw-headers*`, `run-headers*`) | `/opt/aigw/bin/` | `C:\Program Files\aigw\bin\` | macOS/Linux: `root:wheel` `0755`<br>Windows: `Administrators:F`, `SYSTEM:F`, `Users:RX` | **Yes** | **No (immutable)** |
| **Claude Code Managed Settings** | macOS: `/Library/Application Support/ClaudeCode/managed-settings.json`<br>Linux: `/etc/claude-code/managed-settings.json` | `C:\Program Files\ClaudeCode\managed-settings.json` | macOS/Linux: `root:wheel` `0644`<br>Windows: `Administrators:F`, `SYSTEM:F`, `Users:R` | **Yes** | **No (immutable)** |
| **IdP Token Cache & Optional Logs** | `~/.cache/aigw-token-pkce/` | `%LOCALAPPDATA%\aigw-token-pkce\` | Current user only (`0700` dir, `0600` files / NTFS user-only ACL with inheritance disabled — enforced by the scripts) | **No** (created on first sign-in) | **Yes** (per-user runtime state) |
| **Claude Code User Settings** | `~/.claude/settings.json` | `%USERPROFILE%\.claude\settings.json` | Current user only | **No** | **Yes** *(not used for gateway auth; cannot override `managed-settings.json`)* |

---

## 4. Fleet `managed-settings.json` Templates

### macOS & Linux
Deploy to `/Library/Application Support/ClaudeCode/managed-settings.json` (macOS) or
`/etc/claude-code/managed-settings.json` (Linux):

```json
{
  "customHeadersHelper": "/opt/aigw/bin/run-headers",
  "env": {
    "ANTHROPIC_BASE_URL": "https://<gateway-host>",
    "CLAUDE_CODE_CUSTOM_HEADERS_HELPER_TTL_MS": "3000000"
  }
}
```

### Windows
Deploy to `C:\Program Files\ClaudeCode\managed-settings.json` *(Claude Code runs `customHeadersHelper` via `cmd.exe`
on Windows—keep the escaped inner quotes `\"...\"` and double backslashes `\\` so the space in `Program Files` is
handled cleanly; for per-user installs using `%LOCALAPPDATA%\aigw-token-pkce\bin`, see
[settings.windows.example.json](settings.windows.example.json))*:

```json
{
  "customHeadersHelper": "\"C:\\Program Files\\aigw\\bin\\run-headers.cmd\"",
  "env": {
    "ANTHROPIC_BASE_URL": "https://<gateway-host>",
    "CLAUDE_CODE_CUSTOM_HEADERS_HELPER_TTL_MS": "3000000"
  }
}
```

### Variations
- **Per-IdP `CLAUDE_CODE_CUSTOM_HEADERS_HELPER_TTL_MS`:** `"3000000"` (~50 min) for **Microsoft Entra ID** /
  **PingOne** (~60 min JWTs); `"600000"` (10 min) for **Okta** / **Idira** / shorter JWTs. Claude Code also
  automatically refreshes whenever a JWT is within 30 s of `exp` or a request returns `401`/`403`.
- **Pure-3P-only groups (no Anthropic Enterprise seat):** Add `"ANTHROPIC_API_KEY": "gateway-managed"` under `"env"` so
  Claude Code skips `/login` while the gateway authenticates via `x-portkey-api-key` and injects upstream Bedrock /
  Vertex / Foundry credentials.

---

## 5. MDM Packaging & Distribution Recipes

### macOS — Jamf Pro / Kandji / Mosyle (`.pkg`)

1. **Stage payload directory (`pkgroot/`)** — all 4 scripts come directly from `enterprise-3p-customheadershelper/`:
   ```text
   pkgroot/
   ├── opt/aigw/bin/
   │   ├── aigw-token-pkce       (0755)
   │   ├── tok                   (0755, preconfigured with OIDC_ISSUER, OIDC_CLIENT_ID, OIDC_SCOPE; caches in per-user XDG cache)
   │   ├── aigw-headers          (0755)
   │   └── run-headers           (0755, auto-resolves $D/tok)
   └── Library/Application Support/ClaudeCode/
       └── managed-settings.json (0644)
   ```
2. **Build and sign the installer package:**
   ```bash
   pkgbuild \
     --root pkgroot \
     --identifier com.company.aigw-claude-headers \
     --version 1.0.0 \
     --ownership recommended \
     --sign "Developer ID Installer: Your Org (TEAMID)" \
     aigw-claude-headers-1.0.0.pkg
   ```
3. **Deploy via MDM:** Upload to Jamf Pro / Kandji / Mosyle, scope to devices with **Claude Code >= v2.1.341**, and
   enforce `0755` on `/opt/aigw/bin/*` and `0644` on `managed-settings.json` (`root:wheel`).

### Windows — Microsoft Intune / SCCM (`.intunewin`)

1. **Stage payload directory (`winroot/`)** — all 8 scripts come directly from `enterprise-3p-customheadershelper/`:
   - `aigw-token-pkce.ps1`, `aigw-token-pkce.cmd`, configured `tok.ps1` *(caches in per-user `%LOCALAPPDATA%\aigw-token-pkce`)*, `tok.cmd`
   - `aigw-headers.ps1`, `aigw-headers.cmd`, `run-headers.ps1` *(auto-resolves `tok.cmd` in the same folder — no path edit needed)*, `run-headers.cmd`
   - `managed-settings.json`
2. **Code-sign `.ps1` scripts (recommended for hardened endpoints):**
   ```powershell
   $cert = Get-ChildItem Cert:\CurrentUser\My -CodeSigningCert | Select-Object -First 1
   Get-ChildItem .\winroot\*.ps1 | ForEach-Object {
     Set-AuthenticodeSignature -FilePath $_.FullName -Certificate $cert -TimestampServer 'http://timestamp.digicert.com'
   }
   ```
   Once signed with a cert trusted by Intune/GPO, remove `-ExecutionPolicy Bypass` from the `.cmd` shims so endpoints
   can enforce `AllSigned` or `RemoteSigned`.
3. **Install script (`install.ps1`) packaged with `IntuneWinAppUtil.exe`:**
   ```powershell
   $binDir = 'C:\Program Files\aigw\bin'
   $ccDir  = 'C:\Program Files\ClaudeCode'
   New-Item -ItemType Directory -Force $binDir, $ccDir | Out-Null
   $files = @(
     'aigw-token-pkce.ps1', 'aigw-token-pkce.cmd',
     'tok.ps1', 'tok.cmd',
     'aigw-headers.ps1', 'aigw-headers.cmd',
     'run-headers.ps1', 'run-headers.cmd'
   )
   foreach ($f in $files) { Copy-Item (Join-Path $PSScriptRoot $f) $binDir -Force }
   Copy-Item (Join-Path $PSScriptRoot 'managed-settings.json') (Join-Path $ccDir 'managed-settings.json') -Force
   ```
   *(Default `C:\Program Files\` NTFS ACLs grant `Administrators:F`, `SYSTEM:F`, `Users:RX` — read-only for standard
   users.)*
4. **Intune configuration:**
   - **Install command:** `powershell.exe -NoProfile -ExecutionPolicy Bypass -File install.ps1`
   - **Install behavior:** System
   - **Detection rule:** File exists `C:\Program Files\aigw\bin\run-headers.cmd` **AND**
     `C:\Program Files\ClaudeCode\managed-settings.json`
   - **Requirement / dependency:** Claude Code **v2.1.341+** installed.

### Linux — Ansible / Chef / Puppet / DEB or RPM

- Install `aigw-token-pkce`, `tok`, `aigw-headers`, and `run-headers` to `/opt/aigw/bin/` (`root:root`, `0755`).
- Template `/etc/claude-code/managed-settings.json` (`root:root`, `0644`).
- Ensure Python 3 (stdlib only—no pip packages required) is present on developer workstations.

---

## 6. Phased Rollout & Day-2 Operations

### Recommended Rollout Rings
1. **Ring 0 — Pilot (IT / Security engineers):** Validate without overwriting existing profiles using
   `CLAUDE_CONFIG_DIR` (`$env:CLAUDE_CONFIG_DIR` on Windows) before pushing `managed-settings.json`.
   - Verify `run-headers` prints `{"x-portkey-api-key":"eyJ..."}` with exit code `0`.
   - Verify `/status` in Claude Code shows `customHeadersHelper` healthy.
   - Verify **Strata Cloud Manager → AI Security → AI Gateway → Observability → Logs** records `auth_type=JWT` and the
     pilot user's `email_id`.
2. **Ring 1 — Early Adopters (10–25 developers across macOS & Windows):** Confirm Claude Code auto-update to v2.1.341+,
   IdP Conditional Access policies, and smooth token refresh across >1-hour sessions.
3. **Ring 2 — Broad Fleet:** Push via MDM to all engineering workstations, then enable **Block Inline Configurations =
   ON** and (optionally) network egress rules blocking direct `api.anthropic.com` inference.

### First-Run UX & the 30-Second Timeout
- If a developer already has an active IdP browser session (Entra ID / Okta SSO), the first PKCE sign-in completes in
  ~2–5 seconds—well under Claude Code's 30 s `customHeadersHelper` limit.
- If first-time sign-in requires slow interactive MFA (>25 s), `aigw-headers` exits cleanly with a message instructing
  the user to run `tok login` (or `tok.cmd login`) once in a terminal; subsequent sessions refresh silently in the
  background via the cached refresh token.

### Offboarding & Incident Response
- **Revoke IdP sessions / refresh tokens** (Entra ID *Revoke sessions*, Okta *Clear User Sessions*, PingOne / Idira
  session revocation).
- Cached refresh tokens stop renewing immediately, and any in-flight JWT expires within its short lifetime (typically
  ≤ 60 min). No gateway API keys need rotation.
