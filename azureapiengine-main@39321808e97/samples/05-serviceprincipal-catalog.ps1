<#
.SYNOPSIS
  Nutzung des Service-Principal-Katalogs aus der Storage Table.

.SCENARIO
  - Engine mit StorageTableConfig erstellen
  - ServicePrincipal-Katalog laden
  - unterschiedliche Filter:
      - alle Einträge
      - nach TenantId / TenantDomain
      - nach ClientId
      - nach DisplayName/Pattern
      - nach ScopeKind
#>

Import-Module .\AzureApiEngine.psd1 -Force

$cfgJson = @"
{
  "configTenantId":"00000000-0000-0000-0000-000000000000",
  "clientId":"11111111-1111-1111-1111-111111111111",
  "certThumb":"0123456789ABCDEF0123456789ABCDEF01234567",
  "storageAccountName":"myconfigstorage",
  "tableName":"ServicePrincipals"
}
"@

$cfg = $cfgJson | ConvertFrom-Json

$engine = New-AzureApiEngine `
  -StorageTableConfig $cfg `
  -DefaultServicePrincipalName "GraphReader"

Set-AzureApiLogging -Engine $engine -EnableConsole -Level Information | Out-Null

# Region: Katalog abfragen
# ----------------------------------------------------------
"ALLE Einträge:"
Get-AzureApiServicePrincipal -Engine $engine |
  Select-Object TenantDefaultDomain, DisplayName, ScopeKind, ClientId |
  Format-Table -AutoSize

"Graph-Einträge für einen Tenant (Domain):"
Get-AzureApiServicePrincipal -Engine $engine `
  -TenantDomain "contoso.com" `
  -ScopeKind Graph |
  Format-Table TenantDefaultDomain, DisplayName, ScopeKind, ClientId

"Eintrag mit bestimmter ClientId:"
Get-AzureApiServicePrincipal -Engine $engine `
  -ClientId "11111111-1111-1111-1111-111111111111" |
  Format-Table TenantDefaultDomain, DisplayName, ScopeKind

"Einträge mit DisplayName-Pattern '*Writer*':"
Get-AzureApiServicePrincipal -Engine $engine `
  -DisplayName "*Writer*" |
  Format-Table TenantDefaultDomain, DisplayName, ScopeKind

# Kein Stop/Remove nötig, Engine wurde nur zur Katalog-Query erzeugt.