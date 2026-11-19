<#
.SYNOPSIS
  Demonstriert parallele Nutzung von Service Principals und interaktiven Benutzer-Logins.

.SCENARIO
  - Engine erstellen
  - Service Principal für Graph registrieren (App Token)
  - Interaktiver Login für Benutzer (Delegated Token)
  - Requests für verschiedene Tenants mit unterschiedlichen Authentifizierungswegen
#>

Import-Module .\AzureApiEngine.psd1 -Force

$engine = New-AzureApiEngine

Set-AzureApiLogging -Engine $engine -EnableConsole -Level Information | Out-Null

# Registriere einen Service Principal für Graph (z.B. Tenant A)
Register-AzureApiTenant -Engine $engine `
  -TenantId "contoso.com" `
  -ClientId "11111111-1111-1111-1111-111111111111" `
  -ClientSecret "super-secret" `
  -ApiResourceScopeName Graph | Out-Null

# Interaktiver Benutzer-Login (z.B. Tenant B - kann identisch oder anders sein)
Connect-AzureApiEngine -Engine $engine `
  -TenantId "fabrikam.com" `
  -Scopes "User.Read.All" | Out-Null

Start-AzureApiEngine -Engine $engine

# Region: Request mit Service Principal (Tenant contoso.com)
# ----------------------------------------------------------
$handleSp = Add-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users" `
  -PassThru

# Region: Request mit Benutzer-Token (Tenant fabrikam.com)
# ----------------------------------------------------------
$handleUser = Add-AzureApiRequest -Engine $engine `
  -TenantId "fabrikam.com" `
  -Url "https://graph.microsoft.com/v1.0/me" `
  -PassThru

$resultsSp   = Wait-AzureApiResult -Handle $handleSp
$resultsUser = Wait-AzureApiResult -Handle $handleUser

"ServicePrincipal-Request:"
$resultsSp |
  Select-Object TenantId, StatusCode, Url, Error |
  Format-Table -AutoSize

"Interaktiver Benutzer-Request:"
$resultsUser |
  Select-Object TenantId, StatusCode, Url, Error |
  Format-Table -AutoSize

# Region: Cleanup
# ----------------------------------------------------------
Stop-AzureApiEngine  -Engine $engine -TimeoutSeconds 60
Remove-AzureApiEngine -Engine $engine