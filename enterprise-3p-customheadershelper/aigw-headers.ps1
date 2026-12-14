<#
.SYNOPSIS
  aigw-headers.ps1: Claude Code customHeadersHelper for Prisma AIRS AI Gateway JWT auth (Windows).

.DESCRIPTION
  Requires Claude Code v2.1.341 or later.
  Zero external dependencies (Windows PowerShell 5.1 / 7+).

  Runs AIGW_TOKEN_HELPER (e.g. %LOCALAPPDATA%\aigw-token-pkce\bin\tok.cmd) and prints a JSON object
  of HTTP headers on stdout, e.g.:
    {"x-portkey-api-key":"<idp-jwt>"}

  Environment variables:
    AIGW_TOKEN_HELPER       path to configured tok.cmd / aigw-token-pkce.cmd / aigw-token.cmd (required)
    AIGW_JWT_HEADER         header name for the IdP JWT (default: x-portkey-api-key)
    AIGW_PORTKEY_PROVIDER   optional x-portkey-provider value (omit if Block Inline Configurations is ON)
    AIGW_PORTKEY_CONFIG     optional x-portkey-config value (omit if Block Inline Configurations is ON)
    AIGW_HELPER_TIMEOUT     seconds before timing out the token helper (default: 28; Claude Code limit is 30)
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$TokenHelper = if ($env:AIGW_TOKEN_HELPER) { $env:AIGW_TOKEN_HELPER.Trim() } else { '' }
if ([string]::IsNullOrWhiteSpace($TokenHelper)) {
  [Console]::Error.WriteLine('aigw-headers: set AIGW_TOKEN_HELPER (path to tok.cmd / aigw-token-pkce.cmd)')
  exit 1
}

$JwtHeader = if ($env:AIGW_JWT_HEADER) { $env:AIGW_JWT_HEADER.Trim() } else { 'x-portkey-api-key' }
$lowHeader = $JwtHeader.ToLowerInvariant()
if ($lowHeader -in @('authorization', 'host', 'x-api-key') -or
    $lowHeader.StartsWith('if-') -or $lowHeader.StartsWith('anthropic-')) {
  [Console]::Error.WriteLine("aigw-headers: header '$JwtHeader' is forbidden by customHeadersHelper")
  exit 1
}

$TimeoutSec = if ($env:AIGW_HELPER_TIMEOUT) { [int]$env:AIGW_HELPER_TIMEOUT } else { 28 }
$LoginCap = [Math]::Max(5, $TimeoutSec - 3)
$curLoginTimeout = $LoginCap
if ($env:AIGW_LOGIN_TIMEOUT) {
  try { $curLoginTimeout = [int]$env:AIGW_LOGIN_TIMEOUT } catch { $curLoginTimeout = $LoginCap }
}
$effectiveLoginTimeout = [Math]::Min($curLoginTimeout, $LoginCap)

$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = 'cmd.exe'
$psi.Arguments = "/d /s /c `"`"$TokenHelper`"`""
$psi.UseShellExecute = $false
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.CreateNoWindow = $true
$psi.EnvironmentVariables['AIGW_LOGIN_TIMEOUT'] = [string]$effectiveLoginTimeout

try {
  $proc = [System.Diagnostics.Process]::Start($psi)
  $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
  $stderrTask = $proc.StandardError.ReadToEndAsync()
  if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
    try { $proc.Kill() } catch { }
    [Console]::Error.WriteLine("aigw-headers: token helper timed out after ${TimeoutSec}s (run '$TokenHelper login' in a terminal first)")
    exit 1
  }
  $stdout = $stdoutTask.GetAwaiter().GetResult()
  $stderr = $stderrTask.GetAwaiter().GetResult()
} catch {
  [Console]::Error.WriteLine("aigw-headers: failed to run token helper '$TokenHelper': $($_.Exception.Message)")
  exit 1
}

$tok = $stdout.Trim()
if ($proc.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($tok)) {
  $errMsg = if ($stderr.Trim()) { $stderr.Trim() } else { "token helper exited with code $($proc.ExitCode)" }
  [Console]::Error.WriteLine("aigw-headers: $errMsg")
  exit 1
}

$headers = [ordered]@{}
$headers[$JwtHeader] = $tok

if ($env:AIGW_PORTKEY_PROVIDER -and -not [string]::IsNullOrWhiteSpace($env:AIGW_PORTKEY_PROVIDER)) {
  $headers['x-portkey-provider'] = $env:AIGW_PORTKEY_PROVIDER.Trim()
}
if ($env:AIGW_PORTKEY_CONFIG -and -not [string]::IsNullOrWhiteSpace($env:AIGW_PORTKEY_CONFIG)) {
  $headers['x-portkey-config'] = $env:AIGW_PORTKEY_CONFIG.Trim()
}

[Console]::Out.WriteLine(($headers | ConvertTo-Json -Compress))
exit 0
