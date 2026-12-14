# Enterprise Distribution, MDM Packaging & Security Model

This guide explains how to package, deploy, and lock down the scripts in this repository across managed developer
workstations using enterprise MDM (**Jamf Pro**, **Kandji**, **Mosyle**, **Microsoft Intune**, **SCCM**, or
configuration management tools like **Ansible** / **Chef**).

---

## 1. Defense-in-Depth Control Boundaries

Endpoint file permissions prevent accidental misconfiguration and casual tampering, but they should be paired with
gateway, network, and IdP controls:

| Layer | Control | What it prevents |
|---|---|---|
| **Endpoint (MDM)** | Immutable scripts (`Program Files` / `/opt/aigw/bin`) + immutable Claude Code `managed-settings.json` | Users changing `ANTHROPIC_BASE_URL`, swapping helper/hook scripts, or disabling gateway auth |
| **Prisma AIRS AI Gateway** *(primary boundary)* | **JWT Authentication** + **Block Inline Configurations = ON** + IdP-asserted `portkey_workspace` / `portkey_oid` | Users bypassing guardrails, switching workspaces, injecting custom provider headers, or spoofing another user |
| **Identity Provider (IdP)** | Prefer **PKCE** ([3p-auth-code-pkce/](3p-auth-code-pkce/)) + Conditional Access (compliant device + phishing-resistant MFA) + short JWT TTLs (50–60 min) | Device-code phishing, unmanaged device access, and lingering access after offboarding |
| **Network / SASE** *(optional hard boundary)* | Block direct workstation egress to `api.anthropic.com` and 3P inference APIs; allow only your AI Gateway FQDN *(keep Anthropic's OAuth login host reachable for `claude login`)* | Users bypassing the gateway with an alternate CLI or custom environment variables |

> **Zero embedded secrets:** Both OAuth 2.0 flows in this repo (**Authorization Code + PKCE** and **Device
> Authorization**) are **public-client** flows. No client secrets or static gateway API keys are ever embedded in MDM
> packages, wrapper scripts, or `managed-settings.json`.

---

## 2. File Immutability & Ownership Matrix

Separating **machine-wide immutable code/policy** from **per-user writable runtime state** is the foundation of a clean
enterprise rollout:

| Artifact | macOS / Linux | Windows | Owner & Permissions | Pushed by MDM? | User-Writable? |
|---|---|---|---|---|---|
| **Helper, proxy & hook scripts** (`aigw-token*`, `tok*`, `aigw-proxy*`, `run-proxy*`, `aigw-hook*`, `run-hook*`) | `/opt/aigw/bin/` *(or `/usr/local/bin/`)* | `C:\Program Files\aigw\bin\` *(or `C:\ProgramData\aigw\bin\`)* | macOS/Linux: `root:wheel` `0755`<br>Windows: `Administrators:F`, `SYSTEM:F`, `Users:RX` | **Yes** (`.pkg` / `.msi` / Intune Win32) | **No (immutable)** |
| **Claude Code Managed Settings** (`managed-settings.json`) | macOS: `/Library/Application Support/ClaudeCode/managed-settings.json`<br>Linux: `/etc/claude-code/managed-settings.json` | `C:\Program Files\ClaudeCode\managed-settings.json` | macOS/Linux: `root:wheel` `0644`<br>Windows: `Administrators:F`, `SYSTEM:F`, `Users:R` | **Yes** (MDM profile / package) | **No (immutable)** |
| **Claude Code User Settings** (`settings.json`) | `~/.claude/settings.json` | `%USERPROFILE%\.claude\settings.json` | Current user only (`0600` / user-only NTFS ACL) | No *(optional seed)* | **Yes** — **required** for `enterprise-hooks/` JWT writes; unused/optional for `3p-*` and `enterprise-proxy/` |
| **IdP Token Cache & Helper Logs** | `~/.cache/aigw-token*/` | `%LOCALAPPDATA%\aigw-token*\cache\` & `logs\` | Current user only (`0700` dir, `0600` files / NTFS user-only ACL with inheritance disabled — enforced automatically by the scripts) | **No** (created on first sign-in) | **Yes** (per-user runtime state) |
| **Background Proxy Service** *(`enterprise-proxy/` only)* | `/Library/LaunchAgents/com.company.aigw-proxy.plist` *(Linux: `/etc/systemd/user/aigw-proxy.service`)* | Scheduled Task (*At Logon*, running in the logged-in user's context) | `root:wheel` `0644` / Admin-owned task definition | **Yes** | **No** (service definition immutable; process runs as user) |

---

## 3. `managed-settings.json` Design by Deployment Mode

Claude Code's `managed-settings.json` takes highest precedence and cannot be overridden by user or project settings.
How much you lock inside `managed-settings.json` depends on which deployment mode you choose:

### Mode A: 3P Inference (`3p-auth-code-pkce/` or `3p-device-flow/`) — **100% Immutable**
All gateway routing and `apiKeyHelper` configuration lives in `managed-settings.json`. Users have no reason to edit
`~/.claude/settings.json` for gateway auth.

Example `managed-settings.json` (Windows, PKCE + Entra ID):
```json
{
  "apiKeyHelper": "\"C:\\Program Files\\aigw\\bin\\aigw-token-pkce.cmd\"",
  "env": {
    "ANTHROPIC_BASE_URL": "https://<gateway-host>",
    "CLAUDE_CODE_API_KEY_HELPER_TTL_MS": "3000000",
    "OIDC_ISSUER": "https://login.microsoftonline.com/<tenant-id>/v2.0",
    "OIDC_CLIENT_ID": "<client-id>",
    "OIDC_SCOPE": "openid profile offline_access api://<client-id>/completions.write"
  }
}
```
*(On macOS/Linux, set `"apiKeyHelper": "/opt/aigw/bin/aigw-token-pkce"`.)*

### Mode B: Anthropic Enterprise Per-Seat + 3P — Local Proxy (`enterprise-proxy/`) — **100% Immutable (Strongest Enterprise Lockdown)**
Because `aigw-proxy` keeps the IdP JWT strictly in memory and injects `x-portkey-api-key` on the wire, **100% of Claude
Code's gateway config stays immutable in `managed-settings.json`** and no JWT is ever written to `settings.json`.

Example `managed-settings.json` (macOS, Linux, and Windows):
```json
{
  "env": {
    "ANTHROPIC_BASE_URL": "http://127.0.0.1:8787"
  }
}
```
MDM installs the immutable proxy scripts in `/opt/aigw/bin/` or `C:\Program Files\aigw\bin\` and deploys the immutable
LaunchAgent / Logon Scheduled Task pointing at `run-proxy` / `run-proxy.ps1`.

### Mode C: Anthropic Enterprise Per-Seat + 3P — File / Hooks (`enterprise-hooks/`) — **Split Config Required**
`aigw-hook` rewrites `env.ANTHROPIC_CUSTOM_HEADERS` (`x-portkey-api-key: <jwt>`) every ~hour when the IdP JWT renews.
Because standard users cannot write to `managed-settings.json` (and managed keys override user keys), you **must split**
the configuration:

- **Immutable (`managed-settings.json`):** Lock `env.ANTHROPIC_BASE_URL`, `hooks.UserPromptSubmit`, and
  `hooks.StopFailure` (and optionally `"allowManagedHooksOnly": true` if you want to block user-defined hooks).
- **Do NOT set `env.ANTHROPIC_CUSTOM_HEADERS` in `managed-settings.json`!** Doing so overrides `~/.claude/settings.json`
  and prevents `aigw-hook` from updating `x-portkey-api-key`.
- **Writable (`~/.claude/settings.json` / `%USERPROFILE%\.claude\settings.json`):** Holds only
  `env.ANTHROPIC_CUSTOM_HEADERS` (`x-portkey-api-key: <jwt>`), written atomically by `aigw-hook`.

Example `managed-settings.json` (Windows — note forward slashes for Git Bash `/usr/bin/bash`):
```json
{
  "env": {
    "ANTHROPIC_BASE_URL": "https://<gateway-host>"
  },
  "hooks": {
    "UserPromptSubmit": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"C:/Program Files/aigw/bin/run-hook.ps1\" precheck",
            "timeout": 120
          }
        ]
      }
    ],
    "StopFailure": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"C:/Program Files/aigw/bin/run-hook.ps1\" stop-failure"
          }
        ]
      }
    ]
  }
}
```
*(On macOS/Linux, set `"command": "/opt/aigw/bin/run-hook precheck"` and `"/opt/aigw/bin/run-hook stop-failure"`.)*

> **Can a user tamper with `~/.claude/settings.json` in Hooks mode?**
> A user can overwrite or delete their own `x-portkey-api-key`, which only breaks their own authentication. They
> **cannot** redirect `ANTHROPIC_BASE_URL` (locked in `managed-settings.json`) and **cannot** bypass guardrails or
> switch workspaces (enforced by the gateway with **Block Inline Configurations = ON**).

---

## 4. MDM Packaging & Rollout Recipes

### macOS (Jamf Pro / Kandji / Mosyle)

1. **Build a signed `.pkg`** containing:
   - `/opt/aigw/bin/` (`root:wheel`, `0755`):
     - `3p-auth-code-pkce/aigw-token-pkce` + configured `tok` *(or `3p-device-flow/aigw-token` + `tok`)*
     - If using `enterprise-proxy/`: `aigw-proxy` + configured `run-proxy`
     - If using `enterprise-hooks/`: `aigw-hook` + configured `run-hook`
   - `/Library/Application Support/ClaudeCode/managed-settings.json` (`root:wheel`, `0644`)
2. **If using `enterprise-proxy/`, include a LaunchAgent** at
   `/Library/LaunchAgents/com.company.aigw-proxy.plist` (`root:wheel`, `0644`) so the proxy starts automatically in each
   user's login session (never as a root `LaunchDaemon`, because the proxy must access the logged-in user's token cache
   and open the user's browser for PKCE SSO):
   ```xml
   <?xml version="1.0" encoding="UTF-8"?>
   <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
     "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
   <plist version="1.0">
   <dict>
     <key>Label</key>
     <string>com.company.aigw-proxy</string>
     <key>ProgramArguments</key>
     <array>
       <string>/opt/aigw/bin/run-proxy</string>
     </array>
     <key>RunAtLoad</key>
     <true/>
     <key>KeepAlive</key>
     <true/>
     <key>StandardOutPath</key>
     <string>/tmp/aigw-proxy.log</string>
     <key>StandardErrorPath</key>
     <string>/tmp/aigw-proxy.log</string>
   </dict>
   </plist>
   ```
3. **Verify `run-hook` / `run-proxy` paths:** Point `AIGW_TOKEN_HELPER="/opt/aigw/bin/tok"` and leave
   `AIGW_CLAUDE_SETTINGS="$HOME/.claude/settings.json"` so each user updates their own profile.

### Windows (Microsoft Intune / SCCM)

1. **Package as an Intune Win32 app (`.intunewin`)** installing to `C:\Program Files\aigw\bin\`:
   - `aigw-token-pkce.ps1`, `aigw-token-pkce.cmd`, configured `tok.ps1`, `tok.cmd` *(or Device Flow equivalents)*
   - If using `enterprise-proxy/`: `aigw-proxy.ps1`, `aigw-proxy.cmd`, configured `run-proxy.ps1`, `run-proxy.cmd`
   - If using `enterprise-hooks/`: `aigw-hook.ps1`, `aigw-hook.cmd`, configured `run-hook.ps1`, `run-hook.cmd`
   - `C:\Program Files\ClaudeCode\managed-settings.json`
2. **Enforce read-only NTFS ACLs** (default for `C:\Program Files\` — `Administrators:F`, `SYSTEM:F`, `Users:RX` on
   `aigw\bin`, `Users:R` on `managed-settings.json`). Ensure `run-hook.ps1` / `run-proxy.ps1` point
   `$env:AIGW_TOKEN_HELPER = 'C:\Program Files\aigw\bin\tok.cmd'` and leave
   `$env:AIGW_CLAUDE_SETTINGS = "$env:USERPROFILE\.claude\settings.json"`.
3. **Code-sign `.ps1` scripts (recommended for strict PowerShell policies):**
   - Sign `aigw-token-pkce.ps1`, `tok.ps1`, `aigw-hook.ps1`, `run-hook.ps1`, `aigw-proxy.ps1`, `run-proxy.ps1` with your
     enterprise code-signing certificate (`Set-AuthenticodeSignature`) trusted via Intune/GPO.
   - Once signed, remove `-ExecutionPolicy Bypass` from the `.cmd` shims and `managed-settings.json` hook commands so
     workstations can enforce `AllSigned` or `RemoteSigned`.
4. **If using `enterprise-proxy/`, register a Logon Scheduled Task** (running as `BUILTIN\Users` — interactive user
   context, **not** `SYSTEM`, so the proxy accesses the user's `%LOCALAPPDATA%` token cache and launches their browser):
   ```powershell
   $action   = New-ScheduledTaskAction -Execute 'powershell.exe' `
                 -Argument '-NoProfile -NonInteractive -WindowStyle Hidden -File "C:\Program Files\aigw\bin\run-proxy.ps1"'
   $trigger  = New-ScheduledTaskTrigger -AtLogOn
   $principal = New-ScheduledTaskPrincipal -GroupId 'BUILTIN\Users' -RunLevel Limited
   $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                 -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
   Register-ScheduledTask -TaskName 'AIGW-Claude-Proxy' -Action $action -Trigger $trigger `
     -Principal $principal -Settings $settings -Force
   ```
5. **Windows hook shell note:** Claude Code runs `hooks.*.command` through **Git Bash (`/usr/bin/bash`)** on Windows,
   so always use forward slashes (`"C:/Program Files/aigw/bin/run-hook.ps1"`) or `$LOCALAPPDATA/...` — never
   `%LOCALAPPDATA%` (which triggers Bash `%` job-control syntax).

---

## 5. Security & Operations Checklist

- [ ] **Block Inline Configurations = ON** in Strata Cloud Manager (**Admin Settings → Security → Inline Configuration**)
  so users cannot override the workspace's **User API Key Configuration** with custom `x-portkey-provider` /
  `x-portkey-config` headers.
- [ ] **Prefer PKCE (`3p-auth-code-pkce/`) over Device Flow** on managed laptops and enforce Conditional Access
  (compliant device + MFA; block Device Code Flow tenant-wide where possible). See [AUTH-FLOWS.md](AUTH-FLOWS.md).
- [ ] **Shared / VDI / multi-user hosts:**
  - Prefer **`enterprise-hooks/`** (no shared loopback port) or **`3p-auth-code-pkce/`** (`apiKeyHelper`).
  - If using **`enterprise-proxy/`** on a multi-user host, assign per-user ports or set a per-user `AIGW_PROXY_SECRET`
    so another local user cannot send requests through your proxy.
- [ ] **Offboarding & incident response:** Revoke the user's IdP sessions / refresh tokens (e.g., Entra ID *Revoke
  sessions*, Okta *Clear User Sessions*). Cached refresh tokens immediately stop renewing, and the remaining access
  token expires within its short lifetime (typically ≤ 60 min).
- [ ] **Pilot safely before broad MDM rollout:** Test new `managed-settings.json` and wrapper changes on a pilot group
  or locally using `CLAUDE_CONFIG_DIR` to isolate settings from existing developer profiles.
- [ ] **Verify attribution in Observability:** Confirm **Strata Cloud Manager → AI Security → AI Gateway → Observability
  → Logs** shows `auth_type=JWT` and each pilot user's `email_id` before rolling out org-wide.
