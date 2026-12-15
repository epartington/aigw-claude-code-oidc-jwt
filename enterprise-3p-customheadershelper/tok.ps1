# Wrapper: runs aigw-token-pkce.ps1 with your IdP settings. Usage: tok.cmd [login|status|logout|token]
# Safe for read-only MDM installs (C:\Program Files\aigw\bin): cache/logs stay in per-user %LOCALAPPDATA%.
$D = Split-Path -Parent $MyInvocation.MyCommand.Path
# OIDC_ISSUER examples:
#   Okta:     https://<your-okta-domain>/oauth2/default
#   Entra ID: https://login.microsoftonline.com/<tenant-id>/v2.0
#   PingOne:  https://auth.pingone.com/<environment-id>/as
#   Idira:    https://<your-tenant>.id.cyberark.cloud/<app-id>/
$env:OIDC_ISSUER = 'https://<your-idp-issuer>'
$env:OIDC_CLIENT_ID = '<public-app-client-id>'
# OIDC_SCOPE examples:
#   Okta:     openid profile offline_access
#   Entra ID: openid profile offline_access api://<entra-app-client-id>/completions.write
#   PingOne:  openid profile completions.write
#   Idira:    openid profile completions.write
$env:OIDC_SCOPE = 'openid profile offline_access'
if (-not $env:AIGW_TOKEN_CACHE) {
  $env:AIGW_TOKEN_CACHE = Join-Path $env:LOCALAPPDATA 'aigw-token-pkce'
}
# Optional one-line-per-run log (never logs tokens):
# $env:AIGW_TOKEN_LOG = Join-Path $env:AIGW_TOKEN_CACHE 'helper.log'
& (Join-Path $D 'aigw-token-pkce.ps1') @args
exit $LASTEXITCODE
