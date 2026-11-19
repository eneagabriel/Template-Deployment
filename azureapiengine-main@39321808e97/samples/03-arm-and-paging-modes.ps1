<#
.SYNOPSIS
  Zeigt ARM-Requests mit verschiedenen Paging-Modi (Auto vs. Manual).

.SCENARIO
  - Engine mit ARM-Standardprofil erstellen
  - Tenant/App für ARM registrieren
  - ARM-Request auf /subscriptions/.../resources
  - Einmal mit Auto-Paging, einmal mit Manual-Paging
#>

Import-Module .\AzureApiEngine.psd1 -Force

$engine = New-AzureApiEngine -PagingMode Auto -ResultBodyType Object

Set-AzureApiLogging -Engine $engine -EnableConsole -Level Information | Out-Null

# ARM-App registrieren (Client-Secret)
Register-AzureApiTenant -Engine $engine `
  -TenantId "contoso.com" `
  -ClientId "44444444-4444-4444-4444-444444444444" `
  -ClientSecret "arm-secret" `
  -ApiResourceScopeName Arm | Out-Null

Start-AzureApiEngine -Engine $engine

$tenant    = "contoso.com"
$subsId    = "00000000-0000-0000-0000-000000000000"
$armUrl    = "https://management.azure.com/subscriptions/$subsId/resources?`$top=50&api-version=2021-04-01"

# Region: Request mit Auto-Paging
# ----------------------------------------------------------
$handleAuto = Add-AzureApiRequest -Engine $engine `
  -TenantId $tenant `
  -Url $armUrl `
  -PagingMode Auto `
  -PassThru

$resultAuto = Wait-AzureApiResult -Handle $handleAuto
"Auto-Paging: {0} Ergebnisse" -f $resultAuto.Count

# Region: Request mit Manual-Paging
# ----------------------------------------------------------
$handleManual = Add-AzureApiRequest -Engine $engine `
  -TenantId $tenant `
  -Url $armUrl `
  -PagingMode Manual `
  -PassThru

$resultManual = Wait-AzureApiResult -Handle $handleManual
"Manual-Paging: {0} Ergebnisse" -f $resultManual.Count

"Beispiel-Body (Manual, erste Seite, erste Ressource):"
$resultManual |
  Where-Object { $_.Success } |
  Select-Object -First 1 -ExpandProperty Body |
  Select-Object -First 1 |
  Format-List

# Region: Cleanup
# ----------------------------------------------------------
Stop-AzureApiEngine  -Engine $engine -TimeoutSeconds 60
Remove-AzureApiEngine -Engine $engine