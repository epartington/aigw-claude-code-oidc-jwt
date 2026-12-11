# Wrapper: starts aigw-proxy.ps1 pointing at your AI Gateway and token helper.
$D = Split-Path -Parent $MyInvocation.MyCommand.Path
$env:AIGW_UPSTREAM_URL = 'https://<gateway-host>'
# Point to your configured tok.cmd (e.g. %LOCALAPPDATA%\aigw-token-pkce\bin\tok.cmd or C:\ProgramData\aigw-token-pkce\tok.cmd)
$env:AIGW_TOKEN_HELPER = "$env:LOCALAPPDATA\aigw-token-pkce\bin\tok.cmd"
$env:AIGW_PROXY_PORT = '8787'
$env:AIGW_JWT_HEADER = 'x-portkey-api-key'
& (Join-Path $D 'aigw-proxy.ps1') @args
exit $LASTEXITCODE
