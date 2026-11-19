<#
.SYNOPSIS
  Demonstriert Graph-Batching, Prioritäten und globale Result-Queue.

.SCENARIO
  - Engine mit Graph-Batching (Default) erstellen
  - Tenant via Client-Secret registrieren
  - mehrere GET-Requests auf /users und /groups mit verschiedenen Prioritäten enqueuen
  - globale Result-Queue mit Get-AzureApiResult auslesen
#>

Import-Module .\AzureApiEngine.psd1 -Force

# Engine mit HighThroughput-Profil und Json-Body (zur besseren Demo)
$engine = New-AzureApiEngine -Profile HighThroughput -ResultBodyType Json

Set-AzureApiLogging -Engine $engine -EnableConsole -Level Information | Out-Null

Register-AzureApiTenant -Engine $engine `
  -TenantId "contoso.com" `
  -ClientId "11111111-1111-1111-1111-111111111111" `
  -ClientSecret "super-secret" `
  -ApiResourceScopeName Graph | Out-Null

Start-AzureApiEngine -Engine $engine

# Region: Requests enqueuen
# ----------------------------------------------------------
$tenant = "contoso.com"

# Hohe Priorität (kleinerer Wert)
$parentUsers = Add-AzureApiRequest -Engine $engine `
  -TenantId $tenant `
  -Url "https://graph.microsoft.com/v1.0/users?`$top=50" `
  -Priority -5        # sehr hohe Priorität

# Standard-Priorität
$parentGroups = Add-AzureApiRequest -Engine $engine `
  -TenantId $tenant `
  -Url "https://graph.microsoft.com/v1.0/groups?`$top=50" `
  -Priority 0

# Niedrige Priorität
$parentMe = Add-AzureApiRequest -Engine $engine `
  -TenantId $tenant `
  -Url "https://graph.microsoft.com/v1.0/organization" `
  -Priority 5

"Enqueued ParentIds:"
$parentUsers, $parentGroups, $parentMe

# Region: Ergebnisverbrauch (globale Result-Queue)
# ----------------------------------------------------------
"Lesen der globalen Result-Queue (nicht-blockierend)..."

$allResults = @()
while ($true) {
  $batch = Get-AzureApiResult -Engine $engine -All
  if (-not $batch) { break }
  $allResults += $batch
  Start-Sleep -Milliseconds 200
}

"Anzahl gelesener Result-Objekte: {0}" -f $allResults.Count

$allResults |
  Sort-Object TenantId, Url |
  Select-Object ParentRequestId, StatusCode, Url, HasMoreInParent |
  Format-Table -AutoSize

# Region: Cleanup
# ----------------------------------------------------------
Stop-AzureApiEngine  -Engine $engine -TimeoutSeconds 60
Remove-AzureApiEngine -Engine $engine