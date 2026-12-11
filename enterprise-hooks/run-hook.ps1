# Wrapper: runs aigw-hook.ps1 with your token helper and settings path.
# Usage: run-hook.cmd [precheck|stop-failure|sync]
$D = Split-Path -Parent $MyInvocation.MyCommand.Path
$env:AIGW_TOKEN_HELPER = "$env:LOCALAPPDATA\aigw-token-pkce\bin\tok.cmd"
$env:AIGW_CLAUDE_SETTINGS = "$env:USERPROFILE\.claude\settings.json"
$env:AIGW_JWT_HEADER = 'x-portkey-api-key'
& (Join-Path $D 'aigw-hook.ps1') @args
exit $LASTEXITCODE
