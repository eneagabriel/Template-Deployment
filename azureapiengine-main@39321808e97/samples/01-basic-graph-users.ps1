<#
.SYNOPSIS
  Einfache Nutzung der AzureApiEngine mit Graph-GET, Auto-Paging und Objekt-Body.

.SCENARIO
  - Engine mit Defaults erstellen
  - Tenant per Client-Secret registrieren
  - Engine starten
  - /users via Add-AzureApiRequest (Handle-Modus) abfragen
  - Auf Completion warten, Ergebnisse inspizieren
#>

# Region: Setup
# ----------------------------------------------------------
Import-Module .\AzureApiEngine.psd1 -Force

# Engine erstellen (Default-Profil, Objekte, Auto-Paging)
$engine = New-AzureApiEngine

# Logging für Demo aktivieren
Set-AzureApiLogging -Engine $engine -EnableConsole -Level Information | Out-Null

# Service Principal für Graph registrieren (Client-Secret)
Register-AzureApiTenant -Engine $engine `
  -TenantId "contoso.com" `
  -ClientId "11111111-1111-1111-1111-111111111111" `
  -ClientSecret "super-secret" `
  -ApiResourceScopeName Graph | Out-Null

# Worker starten
Start-AzureApiEngine -Engine $engine

# Region: Request
# ----------------------------------------------------------
# Graph-Request auf /users mit Auto-Paging (Engine-Default) und Handle
$handle = Add-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users" `
  -PassThru

# Auf alle Ergebnisse (inkl. Folge-Requests durch @odata.nextLink) warten
$results = Wait-AzureApiResult -Handle $handle

# Region: Ausgabe
# ----------------------------------------------------------
"Anzahl Result-Objekte: {0}" -f $results.Count
$results |
  Select-Object TenantId, StatusCode, Method, Url, Error, HasMoreInParent |
  Format-Table -AutoSize

"Beispiel Body (erste Seite, erste Zeile):"
$firstBody = $results |
  Where-Object { $_.Success } |
  Select-Object -First 1 -ExpandProperty Body

$firstBody |
  Select-Object id, displayName, mail |
  Format-List

# Region: Cleanup
# ----------------------------------------------------------
Stop-AzureApiEngine  -Engine $engine -TimeoutSeconds 60
Remove-AzureApiEngine -Engine $engine