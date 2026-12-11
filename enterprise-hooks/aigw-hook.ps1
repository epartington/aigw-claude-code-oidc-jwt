<#
.SYNOPSIS
  aigw-hook.ps1: File/Hook mode JWT refresher for Claude Code Enterprise per-seat + AI Gateway (Windows).

.DESCRIPTION
  Keeps Claude Code's native `claude login` (Authorization: Bearer) untouched for Anthropic Enterprise
  passthrough while keeping a short-lived IdP JWT fresh in settings.json's `env.ANTHROPIC_CUSTOM_HEADERS`
  (`x-portkey-api-key`) via Claude Code hooks—no local proxy process required.

  Zero external dependencies (Windows PowerShell 5.1 / 7+).

  Usage:
    aigw-hook.cmd precheck       Claude Code UserPromptSubmit hook: renew expiring JWT (or block prompt if signed out)
    aigw-hook.cmd stop-failure   Claude Code StopFailure hook: refresh JWT after a turn fails on gateway auth
    aigw-hook.cmd sync           One-shot refresh of x-portkey-api-key in settings.json

  Environment variables:
    AIGW_TOKEN_HELPER            path to token helper (e.g. %LOCALAPPDATA%\aigw-token-pkce\bin\tok.cmd) (required)
    AIGW_CLAUDE_SETTINGS         path to Claude Code settings.json (default: %USERPROFILE%\.claude\settings.json)
    AIGW_JWT_HEADER              header name inside ANTHROPIC_CUSTOM_HEADERS (default: x-portkey-api-key)
    AIGW_REFRESH_MARGIN          renew when fewer than N seconds remain on the JWT (default: 60)
    AIGW_SETTINGS_SETTLE         seconds to wait after updating settings.json in precheck (default: 3)
    AIGW_SENTINEL                value written when no valid JWT can be obtained (default: expired)
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0)]
  [string]$Command = 'sync'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$TokenHelper = if ($env:AIGW_TOKEN_HELPER) { $env:AIGW_TOKEN_HELPER.Trim() } else { '' }
if ([string]::IsNullOrWhiteSpace($TokenHelper)) {
  [Console]::Error.WriteLine('aigw-hook: set AIGW_TOKEN_HELPER (path to tok.cmd / aigw-token-pkce.cmd)')
  exit 1
}

$defaultSettings = Join-Path $HOME '.claude\settings.json'
$SettingsPath = if ($env:AIGW_CLAUDE_SETTINGS) { $env:AIGW_CLAUDE_SETTINGS.Trim() } else { $defaultSettings }
if ($SettingsPath.StartsWith('~/') -or $SettingsPath.StartsWith('~\')) {
  $SettingsPath = Join-Path $HOME $SettingsPath.Substring(2)
}
$JwtHeader = if ($env:AIGW_JWT_HEADER) { $env:AIGW_JWT_HEADER.Trim() } else { 'x-portkey-api-key' }
$RefreshMargin = if ($env:AIGW_REFRESH_MARGIN) { [int]$env:AIGW_REFRESH_MARGIN } else { 60 }
$SettleSeconds = if ($env:AIGW_SETTINGS_SETTLE) { [int]$env:AIGW_SETTINGS_SETTLE } else { 3 }
$Sentinel = if ($env:AIGW_SENTINEL) { $env:AIGW_SENTINEL } else { 'expired' }

function Get-UnixNow {
  return [int64][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
}

function Get-Prop($Obj, [string]$Name) {
  if ($null -eq $Obj) { return $null }
  $p = $Obj.PSObject.Properties[$Name]
  if ($null -eq $p) { return $null }
  return $p.Value
}

function Get-JwtExp([string]$Jwt) {
  try {
    $parts = $Jwt.Split('.')
    if ($parts.Length -lt 2) { return [int64]0 }
    $p = $parts[1].Replace('-', '+').Replace('_', '/')
    while (($p.Length % 4) -ne 0) { $p += '=' }
    $claims = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($p)) | ConvertFrom-Json
    $exp = Get-Prop $claims 'exp'
    if ($null -ne $exp) { return [int64]$exp }
  } catch { }
  return [int64]0
}

function Read-Settings {
  if (-not (Test-Path -LiteralPath $SettingsPath)) { return [pscustomobject]@{} }
  try {
    $raw = [System.IO.File]::ReadAllText($SettingsPath, [System.Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($raw)) { return [pscustomobject]@{} }
    return ($raw | ConvertFrom-Json)
  } catch {
    return [pscustomobject]@{}
  }
}

function Get-CurrentHeaderJwt($Settings) {
  $envObj = Get-Prop $Settings 'env'
  if ($null -eq $envObj) { return '' }
  $headers = [string](Get-Prop $envObj 'ANTHROPIC_CUSTOM_HEADERS')
  if ([string]::IsNullOrWhiteSpace($headers)) { return '' }
  $prefix = "$($JwtHeader.ToLowerInvariant()):"
  foreach ($line in ($headers -split "`r?`n")) {
    if ($line.Trim().ToLowerInvariant().StartsWith($prefix)) {
      $idx = $line.IndexOf(':')
      return $line.Substring($idx + 1).Trim()
    }
  }
  return ''
}

function Set-HeaderValue([string]$Value) {
  $settings = Read-Settings
  $envObj = Get-Prop $settings 'env'
  if ($null -eq $envObj) {
    $envObj = [pscustomobject]@{}
    $settings | Add-Member -NotePropertyName 'env' -NotePropertyValue $envObj
  }
  $existing = [string](Get-Prop $envObj 'ANTHROPIC_CUSTOM_HEADERS')
  $prefix = "$($JwtHeader.ToLowerInvariant()):"
  $otherLines = @($existing -split "`r?`n" | Where-Object {
    -not [string]::IsNullOrWhiteSpace($_) -and -not $_.Trim().ToLowerInvariant().StartsWith($prefix)
  })
  $newHeaders = (@("${JwtHeader}: $Value") + $otherLines) -join "`n"
  if ($newHeaders -eq $existing) { return $false }

  if ($null -eq (Get-Prop $envObj 'ANTHROPIC_CUSTOM_HEADERS')) {
    $envObj | Add-Member -NotePropertyName 'ANTHROPIC_CUSTOM_HEADERS' -NotePropertyValue $newHeaders
  } else {
    $envObj.ANTHROPIC_CUSTOM_HEADERS = $newHeaders
  }

  $parent = Split-Path -Parent $SettingsPath
  if ($parent -and -not (Test-Path -LiteralPath $parent)) {
    New-Item -ItemType Directory -Path $parent -Force | Out-Null
  }
  $tmp = "$SettingsPath.aigw.tmp.$PID"
  [System.IO.File]::WriteAllText($tmp, (($settings | ConvertTo-Json -Depth 10) + "`n"), $Utf8NoBom)
  Move-Item -LiteralPath $tmp -Destination $SettingsPath -Force
  return $true
}

function Invoke-TokenHelper {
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
      $errMsg = if ($stderr.Trim()) { $stderr.Trim() } else { "token helper exited with code $($proc.ExitCode)" }
      return [pscustomobject]@{ Token = ''; Error = $errMsg }
    }
    return [pscustomobject]@{ Token = $tok; Error = '' }
  } catch {
    return [pscustomobject]@{ Token = ''; Error = $_.Exception.Message }
  }
}

function Invoke-CmdPrecheck {
  $settings = Read-Settings
  $cur = Get-CurrentHeaderJwt $settings
  $now = Get-UnixNow
  if (-not [string]::IsNullOrWhiteSpace($cur) -and $cur -ne $Sentinel -and ((Get-JwtExp $cur) - $now) -gt $RefreshMargin) {
    exit 0
  }

  $res = Invoke-TokenHelper
  if ([string]::IsNullOrWhiteSpace($res.Token)) {
    Set-HeaderValue $Sentinel | Out-Null
    $block = @{
      decision = 'block'
      reason   = "AI Gateway sign-in required ($($res.Error)). Run your token helper login (e.g. tok.cmd login) and resend your prompt."
    }
    [Console]::Out.WriteLine(($block | ConvertTo-Json -Compress))
    exit 0
  }

  $changed = Set-HeaderValue $res.Token
  if ($changed -and $SettleSeconds -gt 0) {
    Start-Sleep -Seconds $SettleSeconds
  }
  exit 0
}

function Invoke-CmdStopFailure {
  $res = Invoke-TokenHelper
  if (-not [string]::IsNullOrWhiteSpace($res.Token)) {
    Set-HeaderValue $res.Token | Out-Null
    $msg = @{ systemMessage = 'AI Gateway JWT was refreshed in settings.json. Please retry your last prompt.' }
    [Console]::Out.WriteLine(($msg | ConvertTo-Json -Compress))
  } else {
    Set-HeaderValue $Sentinel | Out-Null
    $msg = @{ systemMessage = "AI Gateway JWT refresh failed ($($res.Error)). Run tok.cmd login and retry." }
    [Console]::Out.WriteLine(($msg | ConvertTo-Json -Compress))
  }
  exit 0
}

function Invoke-CmdSync {
  $res = Invoke-TokenHelper
  if ([string]::IsNullOrWhiteSpace($res.Token)) {
    Set-HeaderValue $Sentinel | Out-Null
    [Console]::Error.WriteLine("aigw-hook: $($res.Error)")
    exit 1
  }
  Set-HeaderValue $res.Token | Out-Null
  [Console]::Error.WriteLine("Updated $JwtHeader in $SettingsPath")
}

switch ($Command) {
  'precheck'     { Invoke-CmdPrecheck }
  'stop-failure' { Invoke-CmdStopFailure }
  'sync'         { Invoke-CmdSync }
  default        { [Console]::Error.WriteLine('usage: aigw-hook [precheck|stop-failure|sync]'); exit 2 }
}
