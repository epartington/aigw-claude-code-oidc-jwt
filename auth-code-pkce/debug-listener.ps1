# Diagnostic script: tests loopback listener binding on Windows (TcpListener vs HttpListener)
param([int]$Port = 8126)

Write-Host "PowerShell: $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"
Write-Host "Testing port $Port on 127.0.0.1..."
Write-Host ""

Write-Host "=== Test 1: TcpListener via New-Object (current aigw-token-pkce.ps1 syntax) ==="
try {
  $l1 = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback, $Port)
  $l1.Start()
  Write-Host "Bound LocalEndpoint: $($l1.LocalEndpoint)"
  netstat -ano | findstr ":$Port "
  $l1.Stop()
} catch {
  Write-Host "FAILED: $($_.Exception.Message)"
}
Write-Host ""

Write-Host "=== Test 2: TcpListener via ::new() + loopback connect probe ==="
try {
  $l2 = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
  $l2.Start()
  Write-Host "Bound LocalEndpoint: $($l2.LocalEndpoint)"
  netstat -ano | findstr ":$Port "
  $tc = New-Object System.Net.Sockets.TcpClient
  $tc.Connect('127.0.0.1', $Port)
  Write-Host "Loopback TcpClient.Connect: Connected=$($tc.Connected), Listener.Pending=$($l2.Pending())"
  $tc.Close()
  $l2.Stop()
} catch {
  Write-Host "FAILED: $($_.Exception.Message)"
}
Write-Host ""

Write-Host "=== Test 3: HttpListener on http://127.0.0.1:$Port/ ==="
try {
  $h = New-Object System.Net.HttpListener
  $h.Prefixes.Add("http://127.0.0.1:${Port}/")
  $h.Start()
  Write-Host "HttpListener IsListening: $($h.IsListening)"
  netstat -ano | findstr ":$Port "
  $h.Stop()
} catch {
  Write-Host "FAILED: $($_.Exception.Message)"
}
