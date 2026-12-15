# Wrapper: runs aigw-headers.ps1 with your configured token helper.
# Point Claude Code's "customHeadersHelper" setting at run-headers.cmd (or run-headers.ps1).
$D = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $env:AIGW_TOKEN_HELPER) { $env:AIGW_TOKEN_HELPER = Join-Path $D 'tok.cmd' }
$env:AIGW_JWT_HEADER = 'x-portkey-api-key'
# Optional (only if Block Inline Configurations is OFF in Strata Cloud Manager):
# $env:AIGW_PORTKEY_PROVIDER = 'anthropic'          # or '@<provider_name>' for 3P catalog
& (Join-Path $D 'aigw-headers.ps1') @args
exit $LASTEXITCODE
