<#
.SYNOPSIS
  aigw-token-pkce.ps1: print a short-lived IdP JWT for the Prisma AIRS AI Gateway (Claude Code apiKeyHelper for Windows).

.DESCRIPTION
  Native Windows PowerShell (5.1 and 7+) OAuth 2.0 Authorization Code + PKCE (S256) helper with a temporary
  127.0.0.1 loopback callback listener. Zero external dependencies.

  Usage:
    aigw-token-pkce.cmd headers   print JSON headers for Claude Code customHeadersHelper ({"x-portkey-api-key":"<jwt>"})
    aigw-token-pkce.cmd desktop   print JSON for Claude Desktop inferenceCredentialHelper ({"token":"<jwt>","headers":{...}})
    aigw-token-pkce.cmd [token]   print a raw access token on stdout (cached, refreshed, or browser sign-in)
    aigw-token-pkce.cmd login     run interactive browser sign-in if not already cached/refreshable
    aigw-token-pkce.cmd logout    revoke refresh token at IdP (if advertised) and delete local cache
    aigw-token-pkce.cmd status    show cached token claims and expiry (never prints the token itself)

  Options:
    --config <path>               full path to a JSON config file (default: adjacent config.json or AIGW_CONFIG)

  Configuration:
    Reads optional config.json next to this script (or --config / AIGW_CONFIG).
    Environment variables always take precedence over config.json.
    Honors CLAUDE_HELPER_CONTEXT: skips interactive browser login for non-interactive contexts
    (mid-session-refresh, scheduled-task, setup-test, background).

  Environment / config.json keys:
    OIDC_ISSUER               issuer URL; endpoints come from $OIDC_ISSUER/.well-known/openid-configuration
    OIDC_CLIENT_ID            public OIDC application client ID
    OIDC_SCOPE                scopes to request (default: "openid profile offline_access")
    AIGW_JWT_HEADER           JSON header key for `headers` mode (default: "x-portkey-api-key")
    AIGW_PORTKEY_PROVIDER     optional x-portkey-provider header (omit if Block Inline Configurations is ON)
    AIGW_PORTKEY_CONFIG       optional x-portkey-config header (omit if Block Inline Configurations is ON)
    AIGW_CALLBACK_PORTS       comma-separated loopback ports to try (default: "8126,8127,8128")
    AIGW_CALLBACK_PATH        callback path (default: "/callback")
    AIGW_LOGIN_TIMEOUT        seconds to wait for browser sign-in (default: 120; capped at 25 in `headers` mode)
    AIGW_HTTP_TIMEOUT         seconds per IdP HTTP call (default: 15)
    AIGW_REFRESH_MARGIN       renew when fewer than this many seconds remain (default: 60)
    AIGW_RETRY_WINDOW         re-run within this many seconds of serving -> force refresh (default: 5)
    AIGW_TOKEN_CACHE          cache dir (default: %LOCALAPPDATA%\aigw-token-pkce)
    AIGW_TOKEN_LOG            optional one-line-per-run log file (never logs tokens)
    AIGW_NO_BROWSER           1 = print URL to stderr instead of auto-opening browser
#>
param(
  [Parameter(ValueFromRemainingArguments = $true)]
  [string[]]$CliArgs = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Parse CLI arguments (supports optional --config <path> in any position; strips outer quotes from .cmd args)
$Command = 'token'
$script:CliConfigArg = ''
for ($i = 0; $i -lt $CliArgs.Count; $i++) {
  $a = $CliArgs[$i].Trim('"')
  if ($a -eq '--config' -and ($i + 1) -lt $CliArgs.Count) {
    $script:CliConfigArg = $CliArgs[$i + 1].Trim('"')
    $i++
  } elseif ($a.StartsWith('--config=')) {
    $script:CliConfigArg = $a.Substring(9).Trim('"')
  } elseif (-not $a.StartsWith('-')) {
    $Command = $a
  } else {
    [Console]::Error.WriteLine('usage: aigw-token-pkce [headers|desktop|token|login|logout|status] [--config <path>]')
    exit 2
  }
}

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
      [System.IO.File]::AppendAllText($script:LogFile, "$ts pkce $Message`n", $Utf8NoBom)
    } catch { }
  }
}

function Fail([string]$Message) {
  Write-Stderr "aigw-token-pkce: $Message"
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

function New-RandomBase64Url([int]$NumBytes) {
  $buf = New-Object byte[] $NumBytes
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  try { $rng.GetBytes($buf) } finally { $rng.Dispose() }
  return (ConvertTo-Base64Url $buf)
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

function ConvertTo-QueryString([hashtable]$Params) {
  $pairs = New-Object System.Collections.Generic.List[string]
  foreach ($k in $Params.Keys) {
    $v = $Params[$k]
    if ($null -ne $v -and $v -ne '') {
      $pairs.Add(([System.Uri]::EscapeDataString([string]$k) + '=' + [System.Uri]::EscapeDataString([string]$v)))
    }
  }
  return ($pairs -join '&')
}

function ConvertFrom-QueryString([string]$Query) {
  $map = @{}
  if ([string]::IsNullOrWhiteSpace($Query)) { return $map }
  foreach ($part in $Query.TrimStart('?').Split('&')) {
    if (-not $part) { continue }
    $eq = $part.IndexOf('=')
    if ($eq -lt 0) {
      $k = [System.Uri]::UnescapeDataString($part.Replace('+', ' '))
      $map[$k] = ''
    } else {
      $k = [System.Uri]::UnescapeDataString($part.Substring(0, $eq).Replace('+', ' '))
      $v = [System.Uri]::UnescapeDataString($part.Substring($eq + 1).Replace('+', ' '))
      $map[$k] = $v
    }
  }
  return $map
}

function Escape-Html([string]$Text) {
  if ($null -eq $Text) { return '' }
  return $Text.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;').Replace('"', '&quot;')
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
  $req.UserAgent = 'aigw-token-pkce'

  if ($null -ne $FormBody) {
    $payload = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-QueryString $FormBody))
    $req.ContentType = 'application/x-www-form-urlencoded'
    $req.ContentLength = $payload.Length
    try {
      $stream = $req.GetRequestStream()
      try { $stream.Write($payload, 0, $payload.Length) } finally { $stream.Dispose() }
    } catch {
      return [pscustomobject]@{ StatusCode = 0; Body = ''; NetworkError = $true; ErrorMessage = $_.Exception.Message }
    }
  }

  try {
    $resp = $req.GetResponse()
    try {
      $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
      try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
      return [pscustomobject]@{ StatusCode = [int]$resp.StatusCode; Body = $body; NetworkError = $false; ErrorMessage = '' }
    } finally { $resp.Dispose() }
  } catch [System.Net.WebException] {
    $webResp = $_.Exception.Response
    if ($null -eq $webResp) {
      return [pscustomobject]@{ StatusCode = 0; Body = ''; NetworkError = $true; ErrorMessage = $_.Exception.Message }
    }
    try {
      $reader = New-Object System.IO.StreamReader($webResp.GetResponseStream(), [System.Text.Encoding]::UTF8)
      try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
      return [pscustomobject]@{ StatusCode = [int]$webResp.StatusCode; Body = $body; NetworkError = $false; ErrorMessage = '' }
    } finally { $webResp.Dispose() }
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

# --- Configuration (env vars override --config / AIGW_CONFIG / adjacent config.json; initialize LogFile first for StrictMode safety) ---
$script:ConfigObj = $null
$cfgPath = if ($script:CliConfigArg) {
  $script:CliConfigArg.Trim()
} elseif ($env:AIGW_CONFIG) {
  $env:AIGW_CONFIG.Trim()
} else {
  Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'config.json'
}
if (Test-Path -LiteralPath $cfgPath) {
  try {
    $script:ConfigObj = ConvertFrom-JsonSafe ([System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8))
  } catch { $script:ConfigObj = $null }
}

function Get-Cfg([string]$Name, [string]$Default = '') {
  $envVal = [System.Environment]::GetEnvironmentVariable($Name)
  if (-not [string]::IsNullOrEmpty($envVal)) { return $envVal }
  $cfgVal = Get-Prop $script:ConfigObj $Name
  if ($null -ne $cfgVal -and [string]$cfgVal -ne '') { return [string]$cfgVal }
  return $Default
}

$script:LogFile = Get-Cfg 'AIGW_TOKEN_LOG' ''
$script:Issuer = (Get-Cfg 'OIDC_ISSUER' '').Trim()
if ([string]::IsNullOrWhiteSpace($script:Issuer)) { Fail 'set OIDC_ISSUER (in config.json or environment)' }

$script:ClientId = (Get-Cfg 'OIDC_CLIENT_ID' '').Trim()
if ([string]::IsNullOrWhiteSpace($script:ClientId)) { Fail 'set OIDC_CLIENT_ID (in config.json or environment)' }

$script:Scope = (Get-Cfg 'OIDC_SCOPE' 'openid profile offline_access').Trim()
$script:JwtHeader = (Get-Cfg 'AIGW_JWT_HEADER' 'x-portkey-api-key').Trim()
if ([string]::IsNullOrWhiteSpace($script:JwtHeader)) { $script:JwtHeader = 'x-portkey-api-key' }
$script:PortkeyProvider = (Get-Cfg 'AIGW_PORTKEY_PROVIDER' '').Trim()
$script:PortkeyConfig = (Get-Cfg 'AIGW_PORTKEY_CONFIG' '').Trim()

$portsRaw = Get-Cfg 'AIGW_CALLBACK_PORTS' '8126,8127,8128'
$script:CallbackPorts = @($portsRaw.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' } | ForEach-Object { [int]$_ })
$script:CallbackPath = (Get-Cfg 'AIGW_CALLBACK_PATH' '/callback').Trim()
$script:LoginTimeout = [int](Get-Cfg 'AIGW_LOGIN_TIMEOUT' '120')
$script:HttpTimeout = [int](Get-Cfg 'AIGW_HTTP_TIMEOUT' '15')
$script:Margin = [int](Get-Cfg 'AIGW_REFRESH_MARGIN' '60')
$script:RetryWindow = [int](Get-Cfg 'AIGW_RETRY_WINDOW' '5')
$script:NoBrowser = ((Get-Cfg 'AIGW_NO_BROWSER' '0') -eq '1')
$script:HelperContext = if ($env:CLAUDE_HELPER_CONTEXT) { $env:CLAUDE_HELPER_CONTEXT.Trim() } else { '' }
$script:AllowInteractive = ($script:HelperContext -eq '' -or $script:HelperContext -eq 'interactive')

$cfgCache = Get-Cfg 'AIGW_TOKEN_CACHE' ''
if ($cfgCache) {
  $script:CacheDir = $cfgCache
} elseif ($env:LOCALAPPDATA) {
  $script:CacheDir = Join-Path $env:LOCALAPPDATA 'aigw-token-pkce'
} else {
  $script:CacheDir = Join-Path $HOME '.cache\aigw-token-pkce'
}

Protect-CacheDirectory $script:CacheDir

$sha = [System.Security.Cryptography.SHA256]::Create()
try {
  $keyBytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("$($script:Issuer)|$($script:ClientId)|pkce"))
  $script:Key = ([BitConverter]::ToString($keyBytes).Replace('-', '').ToLowerInvariant()).Substring(0, 16)
} finally { $sha.Dispose() }

$script:TokensFile = Join-Path $script:CacheDir "$($script:Key).json"
$script:ServedFile = Join-Path $script:CacheDir "$($script:Key).served"
$script:DiscoveryFile = Join-Path $script:CacheDir "$($script:Key).discovery.json"
$script:Now = Get-UnixNow

function Get-DiscoveryEndpoint([string]$Field, [switch]$Optional) {
  $needsFetch = (-not (Test-Path -LiteralPath $script:DiscoveryFile)) -or ((Get-Item -LiteralPath $script:DiscoveryFile).Length -eq 0)
  if (-not $needsFetch -and (($script:Now - (Get-FileMtimeUnix $script:DiscoveryFile)) -gt 86400)) {
    $needsFetch = $true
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
    $exp = (Get-UnixNow) + [int64]$expiresIn
  }

  $existing = Read-TokensCache
  $oldRt = if ($null -ne $existing) { Get-Prop $existing 'refresh_token' } else { $null }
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
  if ($null -eq $exp -or (([int64]$exp - $script:Now) -le $script:Margin)) { return $null }
  return (Get-Prop $tok 'access_token')
}

function Invoke-Refresh {
  $tok = Read-TokensCache
  $rt = Get-Prop $tok 'refresh_token'
  if ([string]::IsNullOrWhiteSpace($rt)) { return $null }

  $endpoint = Get-DiscoveryEndpoint 'token_endpoint'
  $res = Invoke-HttpRequest -Method 'POST' -Uri $endpoint -FormBody @{
    client_id     = $script:ClientId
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

function Send-HttpResponse($Response, [int]$StatusCode, [string]$HtmlBody) {
  $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($HtmlBody)
  $Response.StatusCode = $StatusCode
  $Response.ContentType = 'text/html; charset=utf-8'
  $Response.ContentLength64 = $bodyBytes.Length
  $Response.OutputStream.Write($bodyBytes, 0, $bodyBytes.Length)
  $Response.OutputStream.Close()
  $Response.Close()
}

function Start-LoopbackListener {
  $lastErr = ''
  foreach ($port in $script:CallbackPorts) {
    $listener = New-Object System.Net.HttpListener
    try {
      $listener.Prefixes.Add("http://127.0.0.1:${port}/")
      $listener.Start()
      return [pscustomobject]@{
        Listener    = $listener
        RedirectUri = "http://127.0.0.1:${port}$($script:CallbackPath)"
      }
    } catch {
      $lastErr = $_.Exception.Message
      try { $listener.Close() } catch { }
    }
  }
  Fail "could not bind any callback port in $($script:CallbackPorts -join ','): $lastErr"
}

function Invoke-InteractiveLogin {
  $authEndpoint = Get-DiscoveryEndpoint 'authorization_endpoint'
  $tokenEndpoint = Get-DiscoveryEndpoint 'token_endpoint'

  $verifier = New-RandomBase64Url 32
  $sha256 = [System.Security.Cryptography.SHA256]::Create()
  try {
    $challenge = ConvertTo-Base64Url ($sha256.ComputeHash([System.Text.Encoding]::ASCII.GetBytes($verifier)))
  } finally { $sha256.Dispose() }
  $state = New-RandomBase64Url 24

  $bound = Start-LoopbackListener
  $listener = $bound.Listener
  $redirectUri = $bound.RedirectUri

  $query = ConvertTo-QueryString @{
    response_type         = 'code'
    client_id             = $script:ClientId
    redirect_uri          = $redirectUri
    scope                 = $script:Scope
    state                 = $state
    code_challenge        = $challenge
    code_challenge_method = 'S256'
  }
  $authUrl = "${authEndpoint}?$query"

  $callbackParams = $null
  try {
    if ($script:NoBrowser) {
      Write-Stderr "Sign in to the AI Gateway: open $authUrl"
    } else {
      try {
        Start-Process $authUrl | Out-Null
        Write-Stderr 'Sign in to the AI Gateway in your browser...'
      } catch {
        Write-Stderr "Sign in to the AI Gateway: open $authUrl"
      }
    }
    Write-Log 'pkce login started'

    $deadline = (Get-UnixNow) + $script:LoginTimeout
    while ($null -eq $callbackParams) {
      $async = $listener.BeginGetContext($null, $null)
      while (-not $async.AsyncWaitHandle.WaitOne(200)) {
        if ((Get-UnixNow) -ge $deadline) {
          Fail 'sign-in timed out waiting for browser callback'
        }
      }
      $ctx = $listener.EndGetContext($async)
      try {
        $reqPath = $ctx.Request.Url.AbsolutePath
        if ($reqPath -ne $script:CallbackPath) {
          Send-HttpResponse $ctx.Response 404 '<html><body>Not found</body></html>'
          continue
        }

        $callbackParams = ConvertFrom-QueryString $ctx.Request.Url.Query
        if ($callbackParams.ContainsKey('error')) {
          $desc = if ($callbackParams.ContainsKey('error_description')) { $callbackParams['error_description'] } else { $callbackParams['error'] }
          Send-HttpResponse $ctx.Response 400 "<html><body><h3>Sign-in failed</h3><p>$(Escape-Html $desc)</p></body></html>"
        } else {
          Send-HttpResponse $ctx.Response 200 '<html><body><h3>Sign-in complete</h3><p>You can close this tab and return to Claude Code.</p></body></html>'
        }
      } catch {
        Write-Log "callback connection ignored: $($_.Exception.Message)"
        continue
      }
    }
  } finally {
    try { $listener.Stop() } catch { }
    try { $listener.Close() } catch { }
  }

  if ($callbackParams.ContainsKey('error')) {
    $desc = if ($callbackParams.ContainsKey('error_description')) { $callbackParams['error_description'] } else { $callbackParams['error'] }
    Fail "sign-in failed: $desc"
  }
  $gotState = if ($callbackParams.ContainsKey('state')) { $callbackParams['state'] } else { '' }
  if ($gotState -cne $state) {
    Fail 'OAuth state mismatch; aborting sign-in'
  }
  $code = if ($callbackParams.ContainsKey('code')) { $callbackParams['code'] } else { '' }
  if ([string]::IsNullOrWhiteSpace($code)) {
    Fail 'callback did not include an authorization code'
  }

  $res = Invoke-HttpRequest -Method 'POST' -Uri $tokenEndpoint -FormBody @{
    grant_type    = 'authorization_code'
    client_id     = $script:ClientId
    code          = $code
    redirect_uri  = $redirectUri
    code_verifier = $verifier
  }
  $obj = ConvertFrom-JsonSafe $res.Body
  if ($res.NetworkError -or $null -eq $obj) {
    Fail 'token exchange failed: identity provider not reachable'
  }
  $at = Save-TokenResponse $obj
  if (-not $at) {
    $err = Get-Prop $obj 'error_description'
    if (-not $err) { $err = Get-Prop $obj 'error' }
    if (-not $err) { $err = $res.Body }
    Fail "token exchange failed: $err"
  }
  Write-Log 'pkce login completed'
  return $at
}

# --- Commands ---
function Get-AccessToken {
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
    $at = Invoke-Refresh
    if (-not $at) {
      if (-not $script:AllowInteractive) {
        Fail "silent token refresh failed in CLAUDE_HELPER_CONTEXT=$($script:HelperContext); sign in interactively"
      }
      $at = Invoke-InteractiveLogin
    }
  }

  [System.IO.File]::WriteAllText($script:ServedFile, '', $Utf8NoBom)
  return $at
}

function Invoke-CmdToken {
  [Console]::Out.Write((Get-AccessToken))
}

function Invoke-CmdHeaders {
  $low = $script:JwtHeader.ToLowerInvariant()
  if ($low -in @('authorization', 'host', 'x-api-key') -or
      $low.StartsWith('if-') -or $low.StartsWith('anthropic-')) {
    Fail "header '$($script:JwtHeader)' is forbidden by customHeadersHelper"
  }
  # Keep interactive PKCE login under Claude Code's 30 s customHeadersHelper limit.
  if ($script:LoginTimeout -gt 25) { $script:LoginTimeout = 25 }
  $at = Get-AccessToken
  $headers = [ordered]@{}
  $headers[$script:JwtHeader] = $at
  if (-not [string]::IsNullOrWhiteSpace($script:PortkeyProvider)) {
    $headers['x-portkey-provider'] = $script:PortkeyProvider
  }
  if (-not [string]::IsNullOrWhiteSpace($script:PortkeyConfig)) {
    $headers['x-portkey-config'] = $script:PortkeyConfig
  }
  [Console]::Out.WriteLine(($headers | ConvertTo-Json -Compress))
}

function Invoke-CmdDesktop {
  $at = Get-AccessToken
  $out = [ordered]@{ token = $at }
  $extra = [ordered]@{}
  if (-not [string]::IsNullOrWhiteSpace($script:PortkeyProvider)) {
    $extra['x-portkey-provider'] = $script:PortkeyProvider
  }
  if (-not [string]::IsNullOrWhiteSpace($script:PortkeyConfig)) {
    $extra['x-portkey-config'] = $script:PortkeyConfig
  }
  if ($extra.Count -gt 0) {
    $out['headers'] = $extra
  }
  [Console]::Out.WriteLine(($out | ConvertTo-Json -Compress))
}

function Invoke-CmdLogin {
  if ((Get-CachedAccessToken) -or (Invoke-Refresh)) {
    Write-Stderr 'Already signed in.'
    return
  }
  Invoke-InteractiveLogin | Out-Null
  Write-Stderr 'Signed in.'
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
  Remove-Item -LiteralPath $script:TokensFile, $script:ServedFile -Force -ErrorAction SilentlyContinue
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

switch ($Command) {
  'headers' { Invoke-CmdHeaders }
  'desktop' { Invoke-CmdDesktop }
  'token'   { Invoke-CmdToken }
  'login'   { Invoke-CmdLogin }
  'logout'  { Invoke-CmdLogout }
  'status'  { Invoke-CmdStatus }
  default   { Write-Stderr 'usage: aigw-token-pkce [headers|desktop|token|login|logout|status] [--config <path>]'; exit 2 }
}
