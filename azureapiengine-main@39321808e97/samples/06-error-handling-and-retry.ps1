<#
.SYNOPSIS
  Demonstriert Retry-Verhalten und Fehlerauswertung.

.SCENARIO
  - Engine mit Default-Profil
  - Tenant/App für Graph registrieren
  - bewusst fehlerhafte Requests (z.B. falsche URL, 404/400/403)
  - zeigen:
      - Error-Property im Result
      - Retry-Verhalten über Statuscodes
      - CircuitBreaker nur auf HTTP-Fehlercodes
#>

Import-Module .\AzureApiEngine.psd1 -Force

$engine = New-AzureApiEngine -ResultBodyType Object

Set-AzureApiLogging -Engine $engine -EnableConsole -Level Debug | Out-Null

Register-AzureApiTenant -Engine $engine `
  -TenantId "contoso.com" `
  -ClientId "11111111-1111-1111-1111-111111111111" `
  -ClientSecret "super-secret" `
  -ApiResourceScopeName Graph | Out-Null

Start-AzureApiEngine -Engine $engine

$tenant = "contoso.com"

# Region: Nicht existierender Graph-Endpunkt
# ----------------------------------------------------------
$invalidUrl = "https://graph.microsoft.com/v1.0/nonExistingEndpoint"

$handleInvalid = Add-AzureApiRequest -Engine $engine `
  -TenantId $tenant `
  -Url $invalidUrl `
  -PassThru

$invalidResults = Wait-AzureApiResult -Handle $handleInvalid

"Fehler-Result:"
$invalidResults |
  Select-Object StatusCode, Success, Error, Url |
  Format-Table -AutoSize

# Region: 429/Throttling (nur Demo-Struktur, tatsächliches 429 hängt vom Tenant/Last ab)
# ----------------------------------------------------------
# Beispiel: Retry-Overrides, falls 429/5xx auftreten
$handleRetry = Add-AzureApiRequest -Engine $engine `
  -TenantId $tenant `
  -Url "https://graph.microsoft.com/v1.0/users?`$top=999" `
  -RetryCount 5 `
  -RetryDelaySeconds 2 `
  -PassThru

$retryResults = Wait-AzureApiResult -Handle $handleRetry

"Retry-Result:"
$retryResults |
  Select-Object StatusCode, Success, Error, Url, Duration |
  Format-Table -AutoSize

# Region: Cleanup
# ----------------------------------------------------------
Stop-AzureApiEngine  -Engine $engine -TimeoutSeconds 60
Remove-AzureApiEngine -Engine $engine