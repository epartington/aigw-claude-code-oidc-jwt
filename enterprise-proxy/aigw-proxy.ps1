<#
.SYNOPSIS
  aigw-proxy.ps1: local loopback proxy for Claude Code Enterprise per-seat + AI Gateway JWT auth (Windows).

.DESCRIPTION
  Keeps Claude Code's native `claude login` (Authorization: Bearer) untouched for Anthropic Enterprise
  passthrough while injecting a short-lived IdP JWT into `x-portkey-api-key` (via your existing
  aigw-token-pkce.cmd / aigw-token.cmd / tok.cmd helper). Also works for 3P inference.

  Zero external dependencies (Windows PowerShell 5.1 / 7+ with System.Net.HttpListener). Supports SSE streaming.

  Environment variables:
    AIGW_UPSTREAM_URL     AI Gateway base URL, e.g. https://<gateway-host> (required)
    AIGW_TOKEN_HELPER     path to token helper (e.g. C:\ProgramData\aigw-token-pkce\tok.cmd) (required)
    AIGW_PROXY_PORT       127.0.0.1 port to listen on (default: 8787)
    AIGW_JWT_HEADER       header carrying the IdP JWT (default: x-portkey-api-key)
    AIGW_REFRESH_MARGIN   refresh cached JWT when fewer than N seconds remain (default: 60)
    AIGW_PROXY_SECRET     optional shared secret required in x-aigw-proxy-secret header
    AIGW_UPSTREAM_TIMEOUT timeout in seconds for upstream requests (default: 300)
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch { }

$UpstreamUrl = if ($env:AIGW_UPSTREAM_URL) { $env:AIGW_UPSTREAM_URL.Trim().TrimEnd('/') } else { '' }
if ([string]::IsNullOrWhiteSpace($UpstreamUrl)) {
  [Console]::Error.WriteLine('aigw-proxy: set AIGW_UPSTREAM_URL (e.g. https://<gateway-host>)')
  exit 1
}

$TokenHelper = if ($env:AIGW_TOKEN_HELPER) { $env:AIGW_TOKEN_HELPER.Trim() } else { '' }
if ([string]::IsNullOrWhiteSpace($TokenHelper)) {
  [Console]::Error.WriteLine('aigw-proxy: set AIGW_TOKEN_HELPER (path to tok.cmd / aigw-token-pkce.cmd)')
  exit 1
}

$ProxyPort = if ($env:AIGW_PROXY_PORT) { [int]$env:AIGW_PROXY_PORT } else { 8787 }
$JwtHeader = if ($env:AIGW_JWT_HEADER) { $env:AIGW_JWT_HEADER.Trim() } else { 'x-portkey-api-key' }
$RefreshMargin = if ($env:AIGW_REFRESH_MARGIN) { [int]$env:AIGW_REFRESH_MARGIN } else { 60 }
$ProxySecret = if ($env:AIGW_PROXY_SECRET) { $env:AIGW_PROXY_SECRET.Trim() } else { '' }
$UpstreamTimeoutMs = (if ($env:AIGW_UPSTREAM_TIMEOUT) { [int]$env:AIGW_UPSTREAM_TIMEOUT } else { 300 }) * 1000

$script:CachedJwt = ''
$script:CachedExp = [int64]0

function Get-UnixNow {
  return [int64][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
}

function Get-JwtExp([string]$Jwt) {
  try {
    $parts = $Jwt.Split('.')
    if ($parts.Length -lt 2) { return [int64]0 }
    $p = $parts[1].Replace('-', '+').Replace('_', '/')
    while (($p.Length % 4) -ne 0) { $p += '=' }
    $claims = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($p)) | ConvertFrom-Json
    $expProp = $claims.PSObject.Properties['exp']
    if ($null -ne $expProp -and $null -ne $expProp.Value) { return [int64]$expProp.Value }
  } catch { }
  return [int64]0
}

function Get-IdpJwt([switch]$ForceRefresh) {
  $now = Get-UnixNow
  if (-not $ForceRefresh -and -not [string]::IsNullOrWhiteSpace($script:CachedJwt) -and (($script:CachedExp - $now) -gt $RefreshMargin)) {
    return [pscustomobject]@{ Token = $script:CachedJwt; Error = '' }
  }

  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = 'cmd.exe'
  $psi.Arguments = "/d /s /c `"`"$TokenHelper`"`""
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.CreateNoWindow = $true

  try {
    $proc = [System.Diagnostics.Process]::Start($psi)
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit(130000) | Out-Null
    $tok = $stdout.Trim()
    if ($proc.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($tok)) {
      $script:CachedJwt = ''
      $script:CachedExp = [int64]0
      $errMsg = if ($stderr.Trim()) { $stderr.Trim() } else { "token helper exited with code $($proc.ExitCode)" }
      return [pscustomobject]@{ Token = ''; Error = $errMsg }
    }
    $exp = Get-JwtExp $tok
    if ($exp -le 0) { $exp = $now + 300 }
    $script:CachedJwt = $tok
    $script:CachedExp = $exp
    return [pscustomobject]@{ Token = $tok; Error = '' }
  } catch {
    $script:CachedJwt = ''
    $script:CachedExp = [int64]0
    return [pscustomobject]@{ Token = ''; Error = $_.Exception.Message }
  }
}

function Test-GatewayJwtError([int]$StatusCode, [byte[]]$BodyBytes) {
  if ($StatusCode -ne 401) { return $false }
  $text = [System.Text.Encoding]::UTF8.GetString($BodyBytes).ToLowerInvariant()
  foreach ($needle in @('invalid api key', 'jwt', 'no matching key', 'portkey', 'error code: 03')) {
    if ($text.Contains($needle)) { return $true }
  }
  return $false
}

function Send-498($Response, [string]$Message) {
  # HTTP 498 makes Claude Code fail fast in 1 attempt instead of entering its
  # ~4-minute Anthropic OAuth refresh loop on a gateway 401.
  $obj = @{
    type  = 'error'
    error = @{
      type    = 'gateway_auth_error'
      message = $Message
    }
  }
  $bytes = [System.Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Compress))
  $Response.StatusCode = 498
  $Response.StatusDescription = 'Gateway Token Required'
  $Response.ContentType = 'application/json'
  $Response.ContentLength64 = $bytes.Length
  $Response.OutputStream.Write($bytes, 0, $bytes.Length)
  $Response.OutputStream.Close()
  $Response.Close()
}

$SkipHeaders = @(
  'host', 'connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization',
  'te', 'trailers', 'transfer-encoding', 'upgrade', 'content-length', 'expect', 'x-aigw-proxy-secret'
)

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://127.0.0.1:${ProxyPort}/")
$listener.Start()
[Console]::Error.WriteLine("aigw-proxy listening on http://127.0.0.1:${ProxyPort} -> $UpstreamUrl (injecting $JwtHeader)")

try {
  while ($listener.IsListening) {
    $ctx = $listener.GetContext()
    $req = $ctx.Request
    $resp = $ctx.Response

    try {
      if ($ProxySecret) {
        $got = $req.Headers['x-aigw-proxy-secret']
        if ($got -cne $ProxySecret) {
          Send-498 $resp 'Invalid or missing x-aigw-proxy-secret header.'
          continue
        }
      }

      # Read request body into memory (allows safe retry on gateway 401)
      $bodyMem = New-Object System.IO.MemoryStream
      if ($req.HasEntityBody) {
        $req.InputStream.CopyTo($bodyMem)
      }
      $reqBody = $bodyMem.ToArray()
      $bodyMem.Dispose()

      $jwtRes = Get-IdpJwt
      if ([string]::IsNullOrWhiteSpace($jwtRes.Token)) {
        Send-498 $resp "AI Gateway JWT unavailable ($($jwtRes.Error)). Run your token helper login and retry."
        continue
      }
      $jwt = $jwtRes.Token
      $targetUri = "$UpstreamUrl$($req.RawUrl)"

      for ($attempt = 0; $attempt -lt 2; $attempt++) {
        $upReq = [System.Net.HttpWebRequest]::Create($targetUri)
        $upReq.Method = $req.HttpMethod
        $upReq.Timeout = $UpstreamTimeoutMs
        $upReq.ReadWriteTimeout = $UpstreamTimeoutMs
        $upReq.AllowAutoRedirect = $false
        $upReq.AutomaticDecompression = [System.Net.DecompressionMethods]::None

        foreach ($hk in $req.Headers.AllKeys) {
          $lk = $hk.ToLowerInvariant()
          if ($SkipHeaders -contains $lk -or $lk -eq $JwtHeader.ToLowerInvariant()) { continue }
          $hv = $req.Headers[$hk]
          switch ($lk) {
            'accept'       { $upReq.Accept = $hv }
            'content-type' { $upReq.ContentType = $hv }
            'user-agent'   { $upReq.UserAgent = $hv }
            'referer'      { $upReq.Referer = $hv }
            default        { try { $upReq.Headers.Add($hk, $hv) } catch { } }
          }
        }
        $upReq.Headers[$JwtHeader] = $jwt

        if ($reqBody.Length -gt 0) {
          $upReq.ContentLength = $reqBody.Length
          $upStream = $upReq.GetRequestStream()
          try { $upStream.Write($reqBody, 0, $reqBody.Length) } finally { $upStream.Dispose() }
        }

        $upResp = $null
        try {
          $upResp = $upReq.GetResponse()
        } catch [System.Net.WebException] {
          $upResp = $_.Exception.Response
          if ($null -eq $upResp) {
            Send-498 $resp "AI Gateway upstream error: $($_.Exception.Message)"
            break
          }
        }

        try {
          $statusCode = [int]$upResp.StatusCode
          if ($statusCode -eq 401) {
            $errMem = New-Object System.IO.MemoryStream
            $upResp.GetResponseStream().CopyTo($errMem)
            $errBytes = $errMem.ToArray()
            $errMem.Dispose()

            if (Test-GatewayJwtError $statusCode $errBytes) {
              if ($attempt -eq 0) {
                $refreshed = Get-IdpJwt -ForceRefresh
                if (-not [string]::IsNullOrWhiteSpace($refreshed.Token)) {
                  $jwt = $refreshed.Token
                  continue
                }
                Send-498 $resp "AI Gateway rejected JWT; refresh failed ($($refreshed.Error))."
                break
              }
              Send-498 $resp 'AI Gateway rejected JWT after refresh. Run login and retry.'
              break
            }

            # Non-gateway 401 (e.g. Anthropic seat OAuth): pass through untouched
            $resp.StatusCode = $statusCode
            if ($upResp.ContentType) { $resp.ContentType = $upResp.ContentType }
            $resp.ContentLength64 = $errBytes.Length
            $resp.OutputStream.Write($errBytes, 0, $errBytes.Length)
            $resp.OutputStream.Close()
            $resp.Close()
            [Console]::Error.WriteLine("[aigw-proxy] $($req.HttpMethod) $($req.RawUrl) -> $statusCode")
            break
          }

          $resp.StatusCode = $statusCode
          foreach ($rk in $upResp.Headers.AllKeys) {
            $lrk = $rk.ToLowerInvariant()
            if ($SkipHeaders -contains $lrk -or $lrk -eq 'content-type') { continue }
            try { $resp.Headers.Add($rk, $upResp.Headers[$rk]) } catch { }
          }
          if ($upResp.ContentType) { $resp.ContentType = $upResp.ContentType }

          $isSse = ($upResp.ContentType -and $upResp.ContentType.ToLowerInvariant().Contains('text/event-stream'))
          if ($isSse -or $upResp.ContentLength -lt 0) {
            $resp.SendChunked = $true
          } else {
            $resp.ContentLength64 = $upResp.ContentLength
          }

          $inStream = $upResp.GetResponseStream()
          $buf = New-Object byte[] 8192
          while ($true) {
            $n = $inStream.Read($buf, 0, $buf.Length)
            if ($n -le 0) { break }
            $resp.OutputStream.Write($buf, 0, $n)
            $resp.OutputStream.Flush()
          }
          $resp.OutputStream.Close()
          $resp.Close()
          [Console]::Error.WriteLine("[aigw-proxy] $($req.HttpMethod) $($req.RawUrl) -> $statusCode")
          break
        } finally {
          if ($null -ne $upResp) { $upResp.Dispose() }
        }
      }
    } catch {
      try { Send-498 $resp "Proxy error: $($_.Exception.Message)" } catch { }
    }
  }
} finally {
  try { $listener.Stop() } catch { }
  try { $listener.Close() } catch { }
}
