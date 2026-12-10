<#
.SYNOPSIS
  aigw-token.ps1: print a short-lived IdP JWT for the Prisma AIRS AI Gateway (Claude Code apiKeyHelper for Windows).

.DESCRIPTION
  Native Windows PowerShell (5.1 and 7+) equivalent of the bash aigw-token script. Zero external dependencies.

  Usage:
    aigw-token.cmd [token]   print an access token on stdout (cached, refreshed or re-minted as needed)
    aigw-token.cmd login     device flow only: show the sign-in URL and wait for approval
    aigw-token.cmd logout    revoke the refresh token at the IdP (if supported) and delete the local cache
    aigw-token.cmd status    show the cached token's claims and expiry (never the token itself)
    aigw-token.cmd config    print the gateway config the token names (claim defaults.config_id)

  Config (environment variables):
    AIGW_AUTH_MODE            device | client-credentials
    OIDC_ISSUER               issuer URL; endpoints come from $OIDC_ISSUER/.well-known/openid-configuration
    OIDC_CLIENT_ID            client id
    OIDC_SCOPE                scopes to request (optional), e.g. "openid profile offline_access"
    OIDC_CLIENT_SECRET_FILE   client-credentials only: file holding the client secret (trailing newline ignored)
    AIGW_TOKEN_CACHE          cache dir (default %LOCALAPPDATA%\aigw-token)
    AIGW_REFRESH_MARGIN       renew when the token has less than this many seconds left (default 60)
    AIGW_RETRY_WINDOW         a re-run within this many seconds of handing out a token means the gateway rejected it
                              (Claude Code re-runs the helper on 401/403): get a new one instead (default 5)
    AIGW_TOKEN_LOG            optional file: one line per run (what it did, never a token)
    AIGW_CLAUDE_SETTINGS      optional Claude Code settings file (e.g. %USERPROFILE%\.claude\settings.json): keep its
                              env.ANTHROPIC_CUSTOM_HEADERS x-portkey-config line equal to the token's defaults.config_id
    AIGW_SETTINGS_SETTLE      seconds to wait after changing that file, so Claude Code reloads it first (default 3)
    AIGW_HTTP_TIMEOUT         max seconds per IdP HTTP call (default 15)
    AIGW_DEVICE_PKCE          0 = no PKCE on the device flow (required for Okta; recommended for Entra ID)

  Only the token goes to stdout. Messages go to stderr; Claude Code shows a failing helper's stderr in the session,
  which is how the device-flow sign-in URL reaches the user.
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0)]
  [string]$Command = 'token'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Ensure TLS 1.2+ on Windows PowerShell 5.1
try {
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch { }

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-Stderr([string]$Message) {
  [Console]::Error.WriteLine($Message)
}

function Write-Log([string]$Message) {
  if ($script:LogFile) {
    $ts = [DateTimeOffset]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    try {
      [System.IO.File]::AppendAllText($script:LogFile, "$ts $script:AuthMode $Message`n", $Utf8NoBom)
    } catch { }
  }
}

function Fail([string]$Message) {
  Write-Stderr "aigw-token: $Message"
  Write-Log "error: $Message"
  exit 1
}

function Get-UnixNow {
  return [int64][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
}

function Get-FileMtimeUnix([string]$Path) {
  $dto = [DateTimeOffset]([System.IO.File]::GetLastWriteTimeUtc($Path))
  return [int64]$dto.ToUnixTimeSeconds()
}

function Write-AtomicUtf8([string]$Path, [string]$Content) {
  $tmp = "$Path.tmp.$PID"
  [System.IO.File]::WriteAllText($tmp, $Content, $Utf8NoBom)
  Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function ConvertTo-Base64Url([byte[]]$Bytes) {
  return [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function Get-JwtClaims([string]$Jwt) {
  $parts = $Jwt.Split('.')
  if ($parts.Length -lt 2) { return $null }
  $p = $parts[1].Replace('-', '+').Replace('_', '/')
  while (($p.Length % 4) -ne 0) { $p += '=' }
  $json = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($p))
  return ($json | ConvertFrom-Json)
}

function Protect-CacheDirectory([string]$DirPath) {
  if (-not (Test-Path -LiteralPath $DirPath)) {
    New-Item -ItemType Directory -Path $DirPath -Force | Out-Null
  }
  try {
    $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl = New-Object System.Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
      $user,
      [System.Security.AccessControl.FileSystemRights]::FullControl,
      ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit),
      [System.Security.AccessControl.PropagationFlags]::None,
      [System.Security.AccessControl.AccessControlType]::Allow
    )
    $acl.AddAccessRule($rule)
    Set-Acl -LiteralPath $DirPath -AclObject $acl
  } catch { }
}

function Invoke-HttpRequest {
  param(
    [Parameter(Mandatory = $true)][string]$Method,
    [Parameter(Mandatory = $true)][string]$Uri,
    [hashtable]$FormBody = $null
  )

  $req = [System.Net.HttpWebRequest]::Create($Uri)
  $req.Method = $Method
  $req.Timeout = $script:HttpTimeout * 1000
  $req.ReadWriteTimeout = $script:HttpTimeout * 1000
  $req.UserAgent = 'aigw-token'

  if ($null -ne $FormBody) {
    $pairs = New-Object System.Collections.Generic.List[string]
    foreach ($k in $FormBody.Keys) {
      $v = $FormBody[$k]
      if ($null -ne $v -and $v -ne '') {
        $pairs.Add(([System.Uri]::EscapeDataString([string]$k) + '=' + [System.Uri]::EscapeDataString([string]$v)))
      }
    }
    $payload = [System.Text.Encoding]::UTF8.GetBytes(($pairs -join '&'))
    $req.ContentType = 'application/x-www-form-urlencoded'
    $req.ContentLength = $payload.Length
    try {
      $stream = $req.GetRequestStream()
      try {
        $stream.Write($payload, 0, $payload.Length)
      } finally {
        $stream.Dispose()
      }
    } catch {
      return [pscustomobject]@{ StatusCode = 0; Body = ''; NetworkError = $true; ErrorMessage = $_.Exception.Message }
    }
  }

  try {
    $resp = $req.GetResponse()
    try {
      $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
      try {
        $body = $reader.ReadToEnd()
      } finally {
        $reader.Dispose()
      }
      return [pscustomobject]@{ StatusCode = [int]$resp.StatusCode; Body = $body; NetworkError = $false; ErrorMessage = '' }
    } finally {
      $resp.Dispose()
    }
  } catch [System.Net.WebException] {
    $webResp = $_.Exception.Response
    if ($null -eq $webResp) {
      return [pscustomobject]@{ StatusCode = 0; Body = ''; NetworkError = $true; ErrorMessage = $_.Exception.Message }
    }
    try {
      $reader = New-Object System.IO.StreamReader($webResp.GetResponseStream(), [System.Text.Encoding]::UTF8)
      try {
        $body = $reader.ReadToEnd()
      } finally {
        $reader.Dispose()
      }
      return [pscustomobject]@{ StatusCode = [int]$webResp.StatusCode; Body = $body; NetworkError = $false; ErrorMessage = $_.Exception.Message }
    } finally {
      $webResp.Dispose()
    }
  } catch {
    return [pscustomobject]@{ StatusCode = 0; Body = ''; NetworkError = $true; ErrorMessage = $_.Exception.Message }
  }
}

function ConvertFrom-JsonSafe([string]$Text) {
  if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
  try { return ($Text | ConvertFrom-Json) } catch { return $null }
}

function Get-Prop($Obj, [string]$Name) {
  if ($null -eq $Obj) { return $null }
  $p = $Obj.PSObject.Properties[$Name]
  if ($null -eq $p) { return $null }
  return $p.Value
}

# --- Configuration ---
$script:LogFile = if ($env:AIGW_TOKEN_LOG) { $env:AIGW_TOKEN_LOG } else { '' }
$script:AuthMode = if ($env:AIGW_AUTH_MODE) { $env:AIGW_AUTH_MODE } else { '' }
if ([string]::IsNullOrWhiteSpace($script:AuthMode)) { Fail 'set AIGW_AUTH_MODE (device or client-credentials)' }

$script:Issuer = if ($env:OIDC_ISSUER) { $env:OIDC_ISSUER } else { '' }
if ([string]::IsNullOrWhiteSpace($script:Issuer)) { Fail 'set OIDC_ISSUER' }

$script:ClientId = if ($env:OIDC_CLIENT_ID) { $env:OIDC_CLIENT_ID } else { '' }
if ([string]::IsNullOrWhiteSpace($script:ClientId)) { Fail 'set OIDC_CLIENT_ID' }

$script:Scope = if ($env:OIDC_SCOPE) { $env:OIDC_SCOPE } else { '' }
$script:Margin = if ($env:AIGW_REFRESH_MARGIN) { [int]$env:AIGW_REFRESH_MARGIN } else { 60 }
$script:RetryWindow = if ($env:AIGW_RETRY_WINDOW) { [int]$env:AIGW_RETRY_WINDOW } else { 5 }
$script:HttpTimeout = if ($env:AIGW_HTTP_TIMEOUT) { [int]$env:AIGW_HTTP_TIMEOUT } else { 15 }
$script:DevicePkce = if ($null -ne $env:AIGW_DEVICE_PKCE -and $env:AIGW_DEVICE_PKCE -ne '') { $env:AIGW_DEVICE_PKCE } else { '1' }

if ($env:AIGW_TOKEN_CACHE) {
  $script:CacheDir = $env:AIGW_TOKEN_CACHE
} elseif ($env:LOCALAPPDATA) {
  $script:CacheDir = Join-Path $env:LOCALAPPDATA 'aigw-token'
} else {
  $script:CacheDir = Join-Path $HOME '.cache\aigw-token'
}

Protect-CacheDirectory $script:CacheDir

# Deterministic cache key for issuer + client_id + auth_mode
$sha = [System.Security.Cryptography.SHA256]::Create()
try {
  $keyBytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("$($script:Issuer)|$($script:ClientId)|$($script:AuthMode)"))
  $script:Key = ([BitConverter]::ToString($keyBytes).Replace('-', '').ToLowerInvariant()).Substring(0, 16)
} finally {
  $sha.Dispose()
}

$script:TokensFile = Join-Path $script:CacheDir "$($script:Key).json"
$script:PendingFile = Join-Path $script:CacheDir "$($script:Key).pending.json"
$script:ServedFile = Join-Path $script:CacheDir "$($script:Key).served"
$script:DiscoveryFile = Join-Path $script:CacheDir "$($script:Key).discovery.json"
$script:Now = Get-UnixNow

function Get-DiscoveryEndpoint([string]$Field, [switch]$Optional) {
  $needsFetch = (-not (Test-Path -LiteralPath $script:DiscoveryFile)) -or ((Get-Item -LiteralPath $script:DiscoveryFile).Length -eq 0)
  if (-not $needsFetch) {
    if (($script:Now - (Get-FileMtimeUnix $script:DiscoveryFile)) -gt 86400) {
      $needsFetch = $true
    }
  }
  if ($needsFetch) {
    $url = "$($script:Issuer.TrimEnd('/'))/.well-known/openid-configuration"
    $res = Invoke-HttpRequest -Method 'GET' -Uri $url
    if ($res.NetworkError -or $res.StatusCode -lt 200 -or $res.StatusCode -ge 300) {
      if ($Optional) { return $null }
      Fail "can't read the discovery document of $($script:Issuer)"
    }
    Write-AtomicUtf8 $script:DiscoveryFile $res.Body
  }
  $doc = ConvertFrom-JsonSafe ([System.IO.File]::ReadAllText($script:DiscoveryFile, [System.Text.Encoding]::UTF8))
  $val = Get-Prop $doc $Field
  if ([string]::IsNullOrWhiteSpace($val)) {
    if ($Optional) { return $null }
    Fail "the IdP doesn't advertise $Field"
  }
  return [string]$val
}

function Invoke-TokenPost([hashtable]$Params) {
  $Params['client_id'] = $script:ClientId
  $endpoint = Get-DiscoveryEndpoint 'token_endpoint'
  return Invoke-HttpRequest -Method 'POST' -Uri $endpoint -FormBody $Params
}

function Read-TokensCache {
  if (-not (Test-Path -LiteralPath $script:TokensFile)) { return $null }
  return ConvertFrom-JsonSafe ([System.IO.File]::ReadAllText($script:TokensFile, [System.Text.Encoding]::UTF8))
}

function Save-TokenResponse($RespObj) {
  $at = Get-Prop $RespObj 'access_token'
  if ([string]::IsNullOrWhiteSpace($at)) { return $null }

  $exp = $null
  try {
    $claims = Get-JwtClaims $at
    $claimExp = Get-Prop $claims 'exp'
    if ($null -ne $claimExp) { $exp = [int64]$claimExp }
  } catch { }

  if ($null -eq $exp) {
    $expiresIn = Get-Prop $RespObj 'expires_in'
    if ($null -eq $expiresIn) { $expiresIn = 300 }
    $exp = $script:Now + [int64]$expiresIn
  }

  $oldRt = $null
  $existing = Read-TokensCache
  if ($null -ne $existing) { $oldRt = Get-Prop $existing 'refresh_token' }

  $newRt = Get-Prop $RespObj 'refresh_token'
  $rt = if (-not [string]::IsNullOrWhiteSpace($newRt)) { $newRt } elseif (-not [string]::IsNullOrWhiteSpace($oldRt)) { $oldRt } else { $null }

  $cacheObj = [ordered]@{
    access_token  = $at
    refresh_token = $rt
    exp           = $exp
  }
  Write-AtomicUtf8 $script:TokensFile ($cacheObj | ConvertTo-Json -Compress)
  return $at
}

function Get-CachedAccessToken {
  $tok = Read-TokensCache
  if ($null -eq $tok) { return $null }
  $exp = Get-Prop $tok 'exp'
  if ($null -eq $exp) { return $null }
  if (([int64]$exp - $script:Now) -le $script:Margin) { return $null }
  return (Get-Prop $tok 'access_token')
}

# --- client credentials ---
function Invoke-ClientCredentials {
  $secretFile = $env:OIDC_CLIENT_SECRET_FILE
  if ([string]::IsNullOrWhiteSpace($secretFile)) { Fail 'set OIDC_CLIENT_SECRET_FILE' }
  if (-not (Test-Path -LiteralPath $secretFile)) { Fail "can't read $secretFile" }
  $secret = [System.IO.File]::ReadAllText($secretFile, [System.Text.Encoding]::UTF8).TrimEnd("`r", "`n")

  $params = @{
    grant_type    = 'client_credentials'
    client_secret = $secret
  }
  if ($script:Scope) { $params['scope'] = $script:Scope }

  $res = Invoke-TokenPost $params
  $obj = ConvertFrom-JsonSafe $res.Body
  $at = Save-TokenResponse $obj
  if (-not $at) {
    $err = (Get-Prop $obj 'error_description')
    if (-not $err) { $err = Get-Prop $obj 'error' }
    if (-not $err) { $err = if ($res.Body) { $res.Body } else { $res.ErrorMessage } }
    Fail "client_credentials grant failed: $err"
  }
  Write-Log 'minted (client_credentials)'
  return $at
}

# --- device flow (RFC 8628) ---
function Invoke-Refresh {
  $tok = Read-TokensCache
  $rt = Get-Prop $tok 'refresh_token'
  if ([string]::IsNullOrWhiteSpace($rt)) { return $null }

  $res = Invoke-TokenPost @{
    grant_type    = 'refresh_token'
    refresh_token = $rt
  }
  $obj = ConvertFrom-JsonSafe $res.Body
  if ($res.NetworkError -or $null -eq $obj) {
    Fail 'identity provider not reachable (timeout or network error); will retry'
  }
  $at = Save-TokenResponse $obj
  if ($at) {
    Write-Log 'refreshed'
    return $at
  }
  $err = Get-Prop $obj 'error'
  if (-not $err) { $err = $res.Body }
  Write-Log "refresh rejected: $err"
  return $null
}

function Start-DeviceFlow {
  $verifier = ''
  $params = @{ client_id = $script:ClientId }
  if ($script:DevicePkce -ne '0') {
    $randBytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($randBytes) } finally { $rng.Dispose() }
    $verifier = ConvertTo-Base64Url $randBytes
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
      $challenge = ConvertTo-Base64Url ($sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($verifier)))
    } finally {
      $sha256.Dispose()
    }
    $params['code_challenge'] = $challenge
    $params['code_challenge_method'] = 'S256'
  }
  if ($script:Scope) { $params['scope'] = $script:Scope }

  $endpoint = Get-DiscoveryEndpoint 'device_authorization_endpoint'
  $res = Invoke-HttpRequest -Method 'POST' -Uri $endpoint -FormBody $params
  $obj = ConvertFrom-JsonSafe $res.Body
  $deviceCode = Get-Prop $obj 'device_code'
  if ([string]::IsNullOrWhiteSpace($deviceCode)) {
    $err = Get-Prop $obj 'error_description'
    if (-not $err) { $err = Get-Prop $obj 'error' }
    if (-not $err) { $err = if ($res.Body) { $res.Body } else { $res.ErrorMessage } }
    Fail "device authorization failed: $err"
  }

  $url = Get-Prop $obj 'verification_uri_complete'
  if ([string]::IsNullOrWhiteSpace($url)) { $url = Get-Prop $obj 'verification_uri' }
  $expiresIn = Get-Prop $obj 'expires_in'; if ($null -eq $expiresIn) { $expiresIn = 600 }
  $interval = Get-Prop $obj 'interval'; if ($null -eq $interval) { $interval = 5 }

  $pending = [ordered]@{
    device_code = $deviceCode
    verifier    = $verifier
    url         = $url
    user_code   = (Get-Prop $obj 'user_code')
    expires_at  = ($script:Now + [int64]$expiresIn)
    interval    = [int]$interval
    polled_at   = $script:Now
  }
  Write-AtomicUtf8 $script:PendingFile ($pending | ConvertTo-Json -Compress)
  Write-Log 'device flow started'
}

function Invoke-DevicePoll {
  # Returns @{ Status = 0|1|2; Token = $at }  (0 = signed in, 2 = pending/slow_down, 1 = gone/denied/expired)
  if (-not (Test-Path -LiteralPath $script:PendingFile)) {
    return [pscustomobject]@{ Status = 1; Token = $null }
  }
  $pending = ConvertFrom-JsonSafe ([System.IO.File]::ReadAllText($script:PendingFile, [System.Text.Encoding]::UTF8))
  if ($null -eq $pending -or ([int64](Get-Prop $pending 'expires_at') -le $script:Now)) {
    Remove-Item -LiteralPath $script:PendingFile -Force -ErrorAction SilentlyContinue
    return [pscustomobject]@{ Status = 1; Token = $null }
  }

  $polledAt = [int64](Get-Prop $pending 'polled_at')
  $interval = [int](Get-Prop $pending 'interval')
  if ($interval -le 0) { $interval = 5 }
  $wait = ($polledAt + $interval + 1) - $script:Now
  if ($wait -gt 0) {
    Start-Sleep -Seconds $wait
    $script:Now = Get-UnixNow
  }

  $params = @{
    grant_type  = 'urn:ietf:params:oauth:grant-type:device_code'
    device_code = (Get-Prop $pending 'device_code')
  }
  $v = Get-Prop $pending 'verifier'
  if (-not [string]::IsNullOrWhiteSpace($v)) { $params['code_verifier'] = $v }

  $res = Invoke-TokenPost $params
  $obj = ConvertFrom-JsonSafe $res.Body
  $at = Save-TokenResponse $obj
  if ($at) {
    Remove-Item -LiteralPath $script:PendingFile -Force -ErrorAction SilentlyContinue
    Write-Log 'device flow completed'
    return [pscustomobject]@{ Status = 0; Token = $at }
  }

  $err = Get-Prop $obj 'error'
  if ($err -eq 'authorization_pending' -or $err -eq 'slow_down') {
    $newInterval = if ($err -eq 'slow_down') { $interval + 5 } else { $interval }
    $updated = [ordered]@{
      device_code = (Get-Prop $pending 'device_code')
      verifier    = (Get-Prop $pending 'verifier')
      url         = (Get-Prop $pending 'url')
      user_code   = (Get-Prop $pending 'user_code')
      expires_at  = [int64](Get-Prop $pending 'expires_at')
      interval    = $newInterval
      polled_at   = (Get-UnixNow)
    }
    Write-AtomicUtf8 $script:PendingFile ($updated | ConvertTo-Json -Compress)
    Write-Log "device flow: $err"
    return [pscustomobject]@{ Status = 2; Token = $null }
  }

  Remove-Item -LiteralPath $script:PendingFile -Force -ErrorAction SilentlyContinue
  return [pscustomobject]@{ Status = 1; Token = $null }
}

function Show-DevicePrompt {
  $pending = ConvertFrom-JsonSafe ([System.IO.File]::ReadAllText($script:PendingFile, [System.Text.Encoding]::UTF8))
  Write-Stderr ("Sign in to the AI Gateway: open {0} and confirm code {1}" -f (Get-Prop $pending 'url'), (Get-Prop $pending 'user_code'))
}

function Invoke-DeviceToken {
  $at = Invoke-Refresh
  if ($at) { return $at }
  $poll = Invoke-DevicePoll
  if ($poll.Status -eq 0) { return $poll.Token }
  if ($poll.Status -ne 2) { Start-DeviceFlow }
  Show-DevicePrompt
  Write-Stderr 'Then send your message again.'
  exit 1
}

# --- Claude Code config from the token ---
function Get-TokenConfigId {
  $tok = Read-TokensCache
  $at = Get-Prop $tok 'access_token'
  if ([string]::IsNullOrWhiteSpace($at)) { return $null }
  try {
    $claims = Get-JwtClaims $at
    $defaults = Get-Prop $claims 'defaults'
    return (Get-Prop $defaults 'config_id')
  } catch {
    return $null
  }
}

function Sync-ClaudeSettings {
  $file = $env:AIGW_CLAUDE_SETTINGS
  if ([string]::IsNullOrWhiteSpace($file)) { return }
  if ($file.StartsWith('~/') -or $file.StartsWith('~\')) {
    $file = Join-Path $HOME $file.Substring(2)
  }
  $cfg = Get-TokenConfigId
  if ([string]::IsNullOrWhiteSpace($cfg)) { return }
  if ($cfg -notmatch '^[A-Za-z0-9_-]+$') {
    Write-Log 'ignoring config id with unexpected characters'
    return
  }
  try {
    if (-not (Test-Path -LiteralPath $file)) {
      [System.IO.File]::WriteAllText($file, '{}', $Utf8NoBom)
    }
    $settings = ConvertFrom-JsonSafe ([System.IO.File]::ReadAllText($file, [System.Text.Encoding]::UTF8))
    if ($null -eq $settings) { Write-Log "can't parse $file"; return }

    if ($null -eq (Get-Prop $settings 'env')) {
      $settings | Add-Member -NotePropertyName 'env' -NotePropertyValue ([pscustomobject]@{})
    }
    $headers = [string](Get-Prop $settings.env 'ANTHROPIC_CUSTOM_HEADERS')
    $otherLines = @($headers -split "`r?`n" | Where-Object { $_ -ne '' -and $_ -notmatch '^(?i)x-portkey-config:' })
    $newLines = @("x-portkey-config: $cfg") + $otherLines
    $newHeaders = ($newLines -join "`n")

    if ($newHeaders -eq $headers) { return }

    if ($null -eq (Get-Prop $settings.env 'ANTHROPIC_CUSTOM_HEADERS')) {
      $settings.env | Add-Member -NotePropertyName 'ANTHROPIC_CUSTOM_HEADERS' -NotePropertyValue $newHeaders
    } else {
      $settings.env.ANTHROPIC_CUSTOM_HEADERS = $newHeaders
    }
    Write-AtomicUtf8 $file ($settings | ConvertTo-Json -Depth 10)
    Write-Log "set x-portkey-config: $cfg in $file"
    $settle = if ($env:AIGW_SETTINGS_SETTLE) { [int]$env:AIGW_SETTINGS_SETTLE } else { 3 }
    Start-Sleep -Seconds $settle
  } catch {
    Write-Log "can't update $file"
  }
}

# --- Commands ---
function Invoke-CmdToken([switch]$Quiet) {
  if ((Test-Path -LiteralPath $script:ServedFile) -and (Test-Path -LiteralPath $script:TokensFile)) {
    $elapsed = $script:Now - (Get-FileMtimeUnix $script:ServedFile)
    if ($elapsed -lt $script:RetryWindow) {
      Write-Log "re-run ${elapsed}s after handing out a token: assuming it was rejected"
      $tok = Read-TokensCache
      if ($null -ne $tok) {
        $cacheObj = [ordered]@{
          access_token  = (Get-Prop $tok 'access_token')
          refresh_token = (Get-Prop $tok 'refresh_token')
          exp           = 0
        }
        Write-AtomicUtf8 $script:TokensFile ($cacheObj | ConvertTo-Json -Compress)
      }
    }
  }

  $at = Get-CachedAccessToken
  if ($at) {
    Write-Log 'cached'
  } else {
    switch ($script:AuthMode) {
      'client-credentials' { $at = Invoke-ClientCredentials }
      'device'             { $at = Invoke-DeviceToken }
      default              { Fail "unknown AIGW_AUTH_MODE '$($script:AuthMode)'" }
    }
  }

  [System.IO.File]::WriteAllText($script:ServedFile, '', $Utf8NoBom)
  Sync-ClaudeSettings
  if (-not $Quiet) {
    [Console]::Out.Write($at)
  }
}

function Invoke-CmdLogin {
  if ($script:AuthMode -ne 'device') { Fail 'login is only for AIGW_AUTH_MODE=device' }
  if ((Get-CachedAccessToken) -or (Invoke-Refresh)) {
    Write-Stderr 'Already signed in.'
    Sync-ClaudeSettings
    return
  }
  $poll = Invoke-DevicePoll
  if ($poll.Status -eq 0) {
    Write-Stderr 'Signed in.'
    Sync-ClaudeSettings
    return
  }
  if ($poll.Status -ne 2) { Start-DeviceFlow }
  Show-DevicePrompt
  while ($true) {
    if (-not (Test-Path -LiteralPath $script:PendingFile)) { break }
    $pending = ConvertFrom-JsonSafe ([System.IO.File]::ReadAllText($script:PendingFile, [System.Text.Encoding]::UTF8))
    if ($null -eq $pending -or ([int64](Get-Prop $pending 'expires_at') -le (Get-UnixNow))) { break }
    $script:Now = Get-UnixNow
    $poll = Invoke-DevicePoll
    if ($poll.Status -eq 0) {
      Write-Stderr 'Signed in.'
      Sync-ClaudeSettings
      return
    }
    if ($poll.Status -eq 1) { Fail 'sign-in was denied or expired' }
  }
  Fail 'sign-in timed out'
}

function Invoke-CmdLogout {
  $tok = Read-TokensCache
  $rt = Get-Prop $tok 'refresh_token'
  if (-not [string]::IsNullOrWhiteSpace($rt)) {
    $endpoint = Get-DiscoveryEndpoint 'revocation_endpoint' -Optional
    if ($endpoint) {
      $res = Invoke-HttpRequest -Method 'POST' -Uri $endpoint -FormBody @{
        client_id       = $script:ClientId
        token           = $rt
        token_type_hint = 'refresh_token'
      }
      if (-not $res.NetworkError -and $res.StatusCode -ge 200 -and $res.StatusCode -lt 300) {
        Write-Stderr 'Revoked the refresh token.'
      }
    }
  }
  Remove-Item -LiteralPath $script:TokensFile, $script:PendingFile, $script:ServedFile -Force -ErrorAction SilentlyContinue
  Write-Log 'logged out'
  Write-Stderr 'Deleted the local token cache.'
}

function Invoke-CmdStatus {
  $tok = Read-TokensCache
  if ($null -eq $tok) {
    [Console]::Out.WriteLine('No cached token.')
    return
  }
  $claims = Get-JwtClaims (Get-Prop $tok 'access_token')
  $exp = Get-Prop $claims 'exp'
  $expiresIn = if ($null -ne $exp) { [int64]$exp - $script:Now } else { $null }
  $statusObj = [ordered]@{
    iss               = Get-Prop $claims 'iss'
    sub               = Get-Prop $claims 'sub'
    email_id          = Get-Prop $claims 'email_id'
    email             = Get-Prop $claims 'email'
    scopes            = Get-Prop $claims 'scopes'
    scope             = Get-Prop $claims 'scope'
    scp               = Get-Prop $claims 'scp'
    portkey_oid       = Get-Prop $claims 'portkey_oid'
    portkey_workspace = Get-Prop $claims 'portkey_workspace'
    defaults          = Get-Prop $claims 'defaults'
    expires_in        = $expiresIn
  }
  $rtObj = [ordered]@{
    refresh_token = if (-not [string]::IsNullOrWhiteSpace((Get-Prop $tok 'refresh_token'))) { 'cached' } else { 'none' }
  }
  [Console]::Out.WriteLine(($statusObj | ConvertTo-Json -Depth 5))
  [Console]::Out.WriteLine(($rtObj | ConvertTo-Json))
}

function Invoke-CmdConfig {
  if (-not (Get-CachedAccessToken)) {
    Invoke-CmdToken -Quiet
  }
  $cfg = Get-TokenConfigId
  if ($cfg) { [Console]::Out.WriteLine($cfg) }
}

switch ($Command) {
  'token'  { Invoke-CmdToken }
  'login'  { Invoke-CmdLogin }
  'logout' { Invoke-CmdLogout }
  'status' { Invoke-CmdStatus }
  'config' { Invoke-CmdConfig }
  default  { Write-Stderr 'usage: aigw-token [token|login|logout|status|config]'; exit 2 }
}
