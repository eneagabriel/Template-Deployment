<#
.SYNOPSIS
  Zugriff auf Key Vault und Storage (Blob/File/Table-ähnliche Endpunkte).

.SCENARIO
  - Engine mit Default-Profil
  - Tenant/Apps für KeyVault und Storage registrieren
  - KeyVault-GET (z.B. Secrets)
  - Storage-GET (z.B. Table-API)
#>

Import-Module .\AzureApiEngine.psd1 -Force

$engine = New-AzureApiEngine

Set-AzureApiLogging -Engine $engine -EnableConsole -Level Information | Out-Null

# KeyVault-Service Principal
Register-AzureApiTenant -Engine $engine `
  -TenantId "contoso.com" `
  -ClientId "55555555-5555-5555-5555-555555555555" `
  -ClientSecret "kv-secret" `
  -ApiResourceScopeName KeyVault | Out-Null

# Storage-Service Principal
Register-AzureApiTenant -Engine $engine `
  -TenantId "contoso.com" `
  -ClientId "66666666-6666-6666-6666-666666666666" `
  -ClientSecret "storage-secret" `
  -ApiResourceScopeName Storage | Out-Null

Start-AzureApiEngine -Engine $engine

$tenant = "contoso.com"

# Region: KeyVault
# ----------------------------------------------------------
$vaultName = "mykv"
$kvUrl     = "https://$vaultName.vault.azure.net/secrets?api-version=7.3"

$kvHandle = Add-AzureApiRequest -Engine $engine `
  -TenantId $tenant `
  -Url $kvUrl `
  -PassThru

$kvResults = Wait-AzureApiResult -Handle $kvHandle
"KeyVault: {0} Ergebnisse" -f $kvResults.Count

# Region: Storage (Table-API-Beispiel)
# ----------------------------------------------------------
$storageAccount = "mystorage"
$tableName      = "MyTable"
$storageUrl     = "https://$storageAccount.table.core.windows.net/$tableName()"

$storageHandle = Add-AzureApiRequest -Engine $engine `
  -TenantId $tenant `
  -Url $storageUrl `
  -Headers @{ "x-ms-version" = "2020-08-04" } `
  -PassThru

$storageResults = Wait-AzureApiResult -Handle $storageHandle
"Storage: {0} Ergebnisse" -f $storageResults.Count

# Region: Cleanup
# ----------------------------------------------------------
Stop-AzureApiEngine  -Engine $engine -TimeoutSeconds 60
Remove-AzureApiEngine -Engine $engine