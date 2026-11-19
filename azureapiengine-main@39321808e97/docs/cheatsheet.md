# AzureApiEngine – Cheat Sheet

Kurze Beispiele für die wichtigsten PowerShell‑Workflows mit AzureApiEngine.  
Die Beispiele basieren auf dem aktuellen Stand:

- globaler Paging‑Modus über `PagingMode` (Auto / Manual),
- per Request überschreibbares Paging (`-PagingMode`),
- Value‑Flattening über `ValueFlattening` (Flatten / NoFlatten),
- neue Retry‑Policy mit `AzureApiRetryPolicyConfig`,
- Identity‑Koordination über `IdentityCoordinator`,
- Cancellation‑Unterstützung in relevanten Cmdlets,
- sowohl `Add-AzureApiRequest` (asynchron) als auch `Invoke-AzureApiRequest` (synchroner Single‑Request‑Pfad).

---

## 1. Engine erstellen

### 1.1 Einfaches Standard‑Setup

```powershell
# Engine mit Default-Profil (Concurrency, PagingMode=Auto, Graph-Batching an, value-Flattening aus)
$engine = New-AzureApiEngine
```

Profil `Default` hat u. a.:

- `Concurrency` = 8 (Cmdlet setzt standardmäßig 16, wenn nicht überschrieben),
- `MaxQueueSize` = 50 000,
- `DefaultResultBodyType` = `Object`,
- `ValueFlattening` = `NoFlatten`,
- `PagingMode` = `Auto` (NextLinks werden automatisch verfolgt),
- `EnableGraphBatch` = `true`,
- `GraphMicroBatchWindowMs` = 15,
- standardisierte Retry‑Policy (`DefaultMaxAttempts`, StatusCodeRules für 429/502/503/504).

### 1.2 Profil + Retry‑Anpassung + Raw‑JSON

```powershell
# HighThroughput-Profil, max. 3 Versuche, min. 1s Delay global, Response-Bodies als Raw-JSON
$engine = New-AzureApiEngine `
  -Profile HighThroughput `
  -RetryCount 3 `
  -RetryDelaySeconds 1 `
  -ResultBodyType Json   # Response-Bodies als Raw-JSON (string)
```

- `RetryCount` und `RetryDelaySeconds` setzen `AzureApiRetryPolicyConfig.DefaultMaxAttempts` und `DefaultMinDelaySeconds`.
- Profil `HighThroughput` erhöht Concurrency und ist standardmäßig eher auf JSON‑Bodies ausgelegt.

### 1.3 Engine mit Storage‑Table‑Config

```powershell
# Beispiel-Konfiguration für Storage-Table (in JSON-Form)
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
  -DefaultServicePrincipalName "GraphReader" `
  -EnableTenantDiscoveryFallback
```

- Die Storage‑Table enthält ServicePrincipal‑Einträge mit Tenant‑Infos, ClientId, Zertifikats‑Thumbprint, ScopeKind.
- Beim Erzeugen der Engine wird der `ServicePrincipalCatalog` im Hintergrund geladen.
- `DefaultServicePrincipalName` oder `DefaultServicePrincipalClientId` steuern die standardmäßige SP‑Auswahl in `IdentityCoordinator`.

### 1.4 Engine mit Identity‑Config (StorageTable + TenantRegistrations)

```powershell
# IdentityConfig JSON (AzureApiIdentityConfig)
$identityJson = @"
{
  "storageTable": {
    "configTenantId":"00000000-0000-0000-0000-000000000000",
    "clientId":"11111111-1111-1111-1111-111111111111",
    "certThumb":"0123456789ABCDEF0123456789ABCDEF01234567",
    "storageAccountName":"myconfigstorage",
    "tableName":"ServicePrincipals"
  },
  "defaultServicePrincipalName": "GraphReader",
  "enableTenantDiscoveryFallback": true,
  "tenantRegistrations": [
    {
      "tenantId": "contoso.onmicrosoft.com",
      "clientId": "22222222-2222-2222-2222-222222222222",
      "credentialType": "Secret",
      "credential": "my-super-secret",
      "apiResourceScope": "Graph"
    }
  ]
}
"@

$identityConfigPath = "$PSScriptRoot\identityConfig.json"
$identityJson | Set-Content -Encoding UTF8 $identityConfigPath

# Engine mit IdentityConfig aus Datei
$engine = New-AzureApiEngine -IdentityConfig $identityConfigPath
```

- `IdentityConfig` kombiniert:

  - Storage‑Table‑Konfiguration,
  - globalen Default‑ServicePrincipal (Name / ClientId),
  - explizite Tenant‑Registrierungen (Secrets / Zertifikate) für bestimmte Scopes (`Graph`, `Arm`, `KeyVault`, `Storage`).

- Werte in der IdentityConfig können durch Cmdlet‑Parameter (`-StorageTableConfig`, `-DefaultServicePrincipalName`, `-DefaultServicePrincipalClientId`, `-EnableTenantDiscoveryFallback`) überschrieben werden.

### 1.5 Globale Value‑Flattening‑Einstellung

```powershell
# value-Flattening aktivieren (Default ist NoFlatten)
$engine = New-AzureApiEngine -ValueFlattening Flatten

# value-Flattening global deaktivieren
$engine = New-AzureApiEngine -ValueFlattening NoFlatten
```

Pro Request kann dies bei Bedarf überschrieben werden (siehe Abschnitt 6.4).

### 1.6 Globale Paging‑Einstellung

```powershell
# Automatisches Paging (Default) – NextLinks werden automatisch verfolgt
$engine = New-AzureApiEngine -PagingMode Auto

# Manuelles Paging – NextLinks werden nicht automatisch verfolgt
$engine = New-AzureApiEngine -PagingMode Manual
```

Auf Request‑Ebene (Cmdlets) kann dies mit `-PagingMode Auto|Manual` überschrieben werden.

---

## 2. Logging konfigurieren

```powershell
# Console-Logging und Queue-Logging auf "Information"
$obs = Set-AzureApiLogging -Engine $engine `
  -EnableConsole `
  -EnablePsLogger `
  -Level Information

# Log-Ereignisse in PowerShell untersuchen
$obs.Events.GetConsumingEnumerable() |
  Select-Object Timestamp, Level, Kind, TenantId, Message
```

Logging deaktivieren:

```powershell
Set-AzureApiLogging -Engine $engine -Level None
```

Mögliche Loglevel:

- `Trace` – sehr detaillierte Diagnose.
- `Debug` – ausführliche technische Logs.
- `Information` – normale Infos.
- `Warning` – ungewöhnliche, potenziell problematische Situation.
- `Error` – Fehler, nach denen die Engine weiterlaufen kann.
- `Critical` – schwerwiegende Fehler.
- `None` – keine Logs.

---

## 3. Tenant registrieren (Service Principal)

### 3.1 Client‑Secret

```powershell
Register-AzureApiTenant -Engine $engine `
  -TenantId "contoso.com" `
  -ClientId "11111111-1111-1111-1111-111111111111" `
  -ClientSecret "super-secret" `
  -ApiResourceScopeName Graph
```

### 3.2 Zertifikat

```powershell
Register-AzureApiTenant -Engine $engine `
  -TenantId "contoso" `                        # Name -> Domain -> Tenant via Resolver
  -ClientId "22222222-2222-2222-2222-222222222222" `
  -CertificateThumbprint "89ABCDEF0123456789ABCDEF0123456789ABCDEF" `
  -ApiResourceScopeName Arm
```

### 3.3 Registrierung aus Storage‑Table‑Katalog

Wenn die Engine mit einer `StorageTableConfig` oder einer IdentityConfig mit `storageTable` erstellt wurde, kann `Register-AzureApiTenant` automatisch einen Service Principal aus der Storage Table auswählen und registrieren:

```powershell
# Auswahl über ClientId (Filter im Katalog)
Register-AzureApiTenant -Engine $engine `
  -TenantId "contoso.com" `
  -ClientId "33333333-3333-3333-3333-333333333333" `
  -ApiResourceScopeName Graph

# Auswahl über DisplayName (RowKey in der Storage Table)
Register-AzureApiTenant -Engine $engine `
  -TenantId "contoso.com" `
  -ServicePrincipalDisplayName "GraphReader" `
  -ApiResourceScopeName Graph
```

Hinweise:

- `TenantId` akzeptiert GUID, Domain (`contoso.com`, `contoso.onmicrosoft.com`) oder Namen (`contoso`).
- Die Engine nutzt `TenantIdentityResolver` und `ServicePrincipalCatalog`, um:

  - passende Service Principals zu finden (inkl. ScopeKind),
  - ein konsistentes Mapping `TenantGuid ↔ Domänen (Initial/Default/Verified/UPN)` aufzubauen.

- `Register-AzureApiTenant` testet jede Registrierung durch eine Tokenakquise (ClientCredentials) – Cmdlet‑Cancel (`Ctrl+C`, Stop in Pipeline) bricht diese Tokenakquise ab.

---

## 4. Interaktiver Login (Benutzertoken)

```powershell
Connect-AzureApiEngine -Engine $engine `
  -TenantId "contoso.com" `
  -Scopes "Directory.Read.All"
```

- Bei fehlender `-TenantId` wird `organizations` verwendet, der Benutzer wählt den Tenant im Login‑Dialog.
- Tokens werden im `TokenIsolationStore` gecached (für `(EffectiveTenantId, Scope)`).
- Die Engine lernt beim Login:

  - die effektive Tenant‑GUID (aus dem Token),
  - bevorzugte Domänen aus:

    - dem normalisierten Input,
    - der eingegebenen Domain (falls Domain in `-TenantId`),
    - der Domain aus dem UPN (`UserPrincipalName`),

  - und legt, falls noch kein Mapping existiert, ein `Guid→Domain`‑Mapping an.

---

## 5. Engine starten / stoppen

```powershell
Start-AzureApiEngine -Engine $engine

# später
Stop-AzureApiEngine  -Engine $engine -TimeoutSeconds 60
Remove-AzureApiEngine -Engine $engine  # Dispose & Ressourcen freigeben
```

- `Start-AzureApiEngine` erzeugt Worker‑Tasks, die Requests aus der `PriorityRequestQueue` verarbeiten.
- `Stop-AzureApiEngine`:

  - schließt die Request‑Quelle (keine neuen Requests),
  - cancelt engine‑weite Waits/Delays (`EngineToken`),
  - wartet bis zum Timeout auf Worker,
  - lässt Result‑Queue offen.

- Das Cmdlet `Stop-AzureApiEngine` unterstützt Cancel: bei Abbruch wird der Stopvorgang beendet.
- `Remove-AzureApiEngine` ruft `Dispose()` auf:

  - ruft intern `DisposeAsync`,
  - stoppt die Engine (falls noch nicht geschehen),
  - gibt Scheduler, ServicePrincipalCatalog, CertificateCache, HttpClient, etc. frei.

---

## 6. Requests ausführen (asynchron: `Add-*`, synchron: `Invoke-*`)

### 6.1 Einfacher Request (Handle‑basiert, asynchron)

```powershell
# Engine-Worker starten (falls noch nicht geschehen)
Start-AzureApiEngine -Engine $engine

# Request enqueuen und RequestHandle bekommen
$handle = Add-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users" `
  -PassThru

# Auf Completion warten (inkl. Paging und Retries)
$results = Wait-AzureApiResult -Handle $handle

$results | Select-Object TenantId, StatusCode, Method, Url, Error
```

- Ohne `-PassThru` gibt `Add-AzureApiRequest` die `ParentRequestId` (string) zurück, Ergebnisse landen in der globalen Result‑Queue.
- Mit `-PassThru` gibt es ein `RequestHandle`‑Objekt; standardmäßig werden Ergebnisse **nur** im ParentTracker/Handle gehalten (keine globale Result‑Queue).
- Mit `-UseGlobalResults` zusätzlich:

```powershell
$handle = Add-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users" `
  -PassThru `
  -UseGlobalResults
```

→ Ergebnisse sind sowohl über den Handle als auch über `Get-AzureApiResult` sichtbar.

### 6.2 Request mit Body, Header, Retry‑Override und Priorität (asynchron)

```powershell
$body = [pscustomobject]@{
  displayName  = "Demo Group"
  mailNickname = "demo"
}

$handle = Add-AzureApiRequest -Engine $engine `
  -TenantId "contoso" `
  -Url "https://graph.microsoft.com/v1.0/groups" `
  -Method POST `
  -Body $body `
  -Headers @{ "ConsistencyLevel" = "eventual" } `
  -RetryCount 3 `
  -RetryDelaySeconds 2 `
  -Priority -5 `
  -PassThru

$results = Wait-AzureApiResult -Handle $handle
```

- `RetryCount` / `RetryDelaySeconds` überschreiben die globale Retry‑Policy nur für diesen Request (`DefaultConfig`‑ParameterSets).
- `Priority` beeinflusst die Reihenfolge in der `PriorityRequestQueue` (kleinerer Wert = höhere Priorität).

### 6.3 Request mit ServicePrincipal‑Override (asynchron)

```powershell
# nutzt Storage-Table-Eintrag "GraphWriter" statt globalem Default (falls vorhanden)
$handle = Add-AzureApiRequest -Engine $engine `
  -TenantId "contoso" `
  -Url "https://graph.microsoft.com/v1.0/users" `
  -ServicePrincipalName "GraphWriter" `
  -PassThru
```

- Alternativ kann `-ServicePrincipalClientId` verwendet werden.
- Diese per‑Request Overrides haben Vorrang vor Engine‑Defaults (`DefaultServicePrincipalName/ClientId`).

### 6.4 Value‑Flattening pro Request steuern (asynchron)

```powershell
# value-Flattening explizit einschalten (überschreibt Engine-Default)
$handle = Add-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users" `
  -ValueFlattening Flatten `
  -PassThru

# value-Flattening explizit ausschalten
$handle = Add-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users" `
  -ValueFlattening NoFlatten `
  -PassThru
```

### 6.5 Paging‑Modus pro Request steuern (asynchron)

```powershell
# Auto-Paging explizit aktivieren (Request folgt NextLinks, unabhängig vom Engine-Default)
$handle = Add-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users" `
  -PagingMode Auto `
  -PassThru

# Auto-Paging explizit deaktivieren (Request folgt keinen NextLinks)
$handle = Add-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users" `
  -PagingMode Manual `
  -PassThru
```

- `PagingMode Auto` bedeutet: wenn der Body einen NextLink enthält (`@odata.nextLink` / `nextLink`), enqueued die Engine automatisch Folge‑Requests.
- `PagingMode Manual` bedeutet: keine automatischen Folge‑Requests; NextLink kann manuell verarbeitet werden.

### 6.6 Synchroner Pfad: `Invoke-AzureApiRequest`

Für Workflows im Stil von `Invoke-RestMethod` (ein Request, synchron warten, direkt `AzureApiResult`‑Objekte zurückbekommen), gibt es `Invoke-AzureApiRequest`.

```powershell
# Einfacher synchroner GET gegen Graph
Invoke-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users"
```

Die Ausgabe sind `AzureApiResult`‑Objekte (eins oder mehrere, z. B. bei Auto‑Paging):

- `TenantId`, `StatusCode`, `Url`, `Method`, `Error`, `Body`, `HasMoreInParent`, `Cancelled`.

Weitere Beispiele:

```powershell
# POST mit Body (Hashtable), globale Engine-Retrys, Body als Objekte
Invoke-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/groups" `
  -Method POST `
  -Body @{
    displayName  = "Demo Group"
    mailNickname = "demo"
  }

# Request mit eigener RetryPolicyConfig (PolicyConfig-Set)
$policy = [AzureApiEngine.AzureApiRetryPolicyConfig]::new()
$policy.DefaultMaxAttempts = 3
Invoke-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users" `
  -RetryPolicyConfig $policy

# Body nur als Raw-JSON und ohne Auto-Paging
Invoke-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/auditLogs/signIns" `
  -ResultBodyType Json `
  -PagingMode Manual

# Timeout für den synchronen Request (inkl. Paging & Retries) anpassen
Invoke-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users" `
  -TimeoutSeconds 60
```

Wichtige Eigenschaften von `Invoke-AzureApiRequest`:

- nutzt intern `Engine.EnqueueRoot(opts, skipGlobalResultQueue: true, ...)`:

  - Ergebnisse landen **nicht** in der globalen Result‑Queue,
  - sie werden ausschließlich über den `RequestHandle` gesammelt und nach Completion vom Cmdlet ausgegeben.

- `TimeoutSeconds` ist standardmäßig 300 Sekunden:

  - bei Timeout oder Cmdlet‑Cancel wird eine terminierende Fehlermeldung mit Kategorie `OperationTimeout` erzeugt,
  - laufende HTTP‑Requests, Paging‑Requests und Retries werden sauber abgebrochen.

- alle per‑Request‑Optionen (`PagingMode`, `ResultBodyType`, `ServicePrincipalName/ClientId`, `ValueFlattening`, Retry‑Overrides/PolicyConfig) funktionieren analog zu `Add-AzureApiRequest`.

Synchron vs. asynchron:

- **asynchron**: `Add-AzureApiRequest` + `Wait-AzureApiResult` / `Get-AzureApiResult`:

  - Engine‑Worker führen Requests aus,
  - Skript kann weiterarbeiten, während Requests laufen.

- **synchron**: `Invoke-AzureApiRequest`:

  - Cmdlet blockiert, bis die gesamte Request‑Gruppe (Root + Paging + Retries) abgeschlossen ist oder ein Timeout/Cancel eintritt,
  - globale Result‑Queue wird dabei nicht verwendet.

---

## 7. Globale Result‑Queue nutzen

`Add-AzureApiRequest` ohne `-PassThru` liefert eine `ParentRequestId`; alle Ergebnisse gehen in die globale Result‑Queue:

```powershell
$parentId = Add-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users"

# Einzelnes Result (non-blocking)
$result = Get-AzureApiResult -Engine $engine

# Alle aktuell verfügbaren Resultate
$all = Get-AzureApiResult -Engine $engine -All
```

- `Get-AzureApiResult` liest aus der globalen Result‑Queue der Engine.
- Jedes `AzureApiResult` enthält:

  - `ParentRequestId`,
  - `RequestId`,
  - `TenantId`,
  - `StatusCode`, `Success`, `Error`,
  - `Body` (Json oder Object),
  - `HasMoreInParent` (zeigt an, ob noch weitere Ergebnisse für denselben Parent ausstehen),
  - `Cancelled` (true, wenn durch Stop/Cancel abgebrochen).

---

## 8. Engine‑Status prüfen

```powershell
$status = Get-AzureApiEngineStatus -Engine $engine
$status | Format-List *
```

Interessante Felder:

```powershell
$status.Queue         # Depth, PendingResults
$status.Requests      # Total, Successful, Failed, Retries, Throttles, Errors
$status.Latency       # Under100Ms, Under500Ms, Under2s, Over2s
$status.Tokens        # EntryCount, CacheHits, Acquisitions
$status.Schedulers    # AvgSeconds, MinSeconds, MaxSeconds (bei DetailedStatus = true)
$status.CircuitBreakers  # Key= "tenantId::ApiType", Value = CircuitBreakerStatus(State, FailureCount, OpenUntil)
```

Beispiel:

```powershell
"Queue depth:      {0}" -f $status.Queue.Depth
"Pending results:  {0}" -f $status.Queue.PendingResults
"Total requests:   {0}" -f $status.Requests.Total
"Successful:       {0}" -f $status.Requests.Successful
"Failed:           {0}" -f $status.Requests.Failed
"Retries:          {0}" -f $status.Requests.Retries
"Throttles:        {0}" -f $status.Requests.Throttles
"Token entries:    {0}" -f $status.Tokens.EntryCount
```

---

## 9. Typische TenantId‑Eingaben

Alle Cmdlets, die `-TenantId` akzeptieren, unterstützen:

- GUID:  
  `aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee`
- Domain:  
  `contoso.com` oder `contoso.onmicrosoft.com`
- Domain Label / Name:  
  `contoso` → intern `contoso.onmicrosoft.com` (über `TenantInputNormalizer`)

Beispiele:

```powershell
# Name
Add-AzureApiRequest -Engine $engine -TenantId "contoso" -Url "https://graph.microsoft.com/v1.0/users"

# Domain
Add-AzureApiRequest -Engine $engine -TenantId "contoso.com" -Url "https://graph.microsoft.com/v1.0/users"

# GUID
Add-AzureApiRequest -Engine $engine -TenantId "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" -Url "https://graph.microsoft.com/v1.0/users"
```

Die Engine normalisiert Inputs über `TenantIdentityResolver` (der `TenantInputNormalizer` nutzt) und lernt aus erfolgreichen Token‑Akquisitionen (Mapping `GUID ↔ Domains`).  

Dadurch:

- können spätere Aufrufe mit unterschiedlichen, aber gültigen Bezeichnern (Name, Domain, GUID, UPN‑Domain) demselben Tenant zugeordnet werden,
- werden Duplikate vermieden; stattdessen werden Mapping‑Einträge erweitert.

---

## 10. Service‑Principal‑Katalog aus Storage Table abfragen

Wenn die Engine mit einer `StorageTableConfig` (direkt oder via IdentityConfig) erstellt wurde, lädt sie im Hintergrund einen `ServicePrincipalCatalog`.  

**In PowerShell**: via `Get-AzureApiServicePrincipal`.  
**In C#**: via `IAzureApiIdentityService`.

### 10.1 Gesamte Tabelle ausgeben

```powershell
# Alle bekannten Service-Principal-Einträge aus der Storage Table
Get-AzureApiServicePrincipal -Engine $engine
# oder explizit
Get-AzureApiServicePrincipal -Engine $engine -All
```

Ausgabe ist vom Typ `ServicePrincipalInfo`:

- `TenantId`
- `TenantInitialDomain`
- `TenantDefaultDomain`
- `TenantVerifiedDomains`
- `DisplayName`
- `ClientId`
- `CertificateThumbprint`
- `ScopeKind` (Default, Graph, Arm, KeyVault, Storage)

### 10.2 Nach Tenant filtern

```powershell
# Alle Service Principals für einen bestimmten Tenant (GUID)
Get-AzureApiServicePrincipal -Engine $engine `
  -TenantId  "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

# Alle Service Principals für einen Tenant über die Default-Domain
Get-AzureApiServicePrincipal -Engine $engine `
  -TenantDomain "contoso.com"

# Alle Service Principals für einen Tenant über eine beliebige verifizierte Domain
Get-AzureApiServicePrincipal -Engine $engine `
  -TenantDomain "corp.contoso.com"

# Nur Graph-Service Principals für einen Tenant
Get-AzureApiServicePrincipal -Engine $engine `
  -TenantId  "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" `
  -ScopeKind Graph
```

### 10.3 Nach ClientId oder DisplayName‑Pattern filtern

`DisplayName` wird immer als Pattern interpretiert (exakte Namen oder Wildcards).

```powershell
# Alle Einträge mit einer bestimmten ClientId
Get-AzureApiServicePrincipal -Engine $engine `
  -ClientId "11111111-1111-1111-1111-111111111111"

# Einträge mit ClientId für einen bestimmten Tenant
Get-AzureApiServicePrincipal -Engine $engine `
  -ClientId "11111111-1111-1111-1111-111111111111" `
  -TenantId "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

# DisplayName exakte Übereinstimmung (falls keine Wildcards, werden exakte Treffer bevorzugt)
Get-AzureApiServicePrincipal -Engine $engine `
  -DisplayName "GraphReader"

# DisplayName als Wildcard-Pattern (z.B. alle "Writer"-SPs)
Get-AzureApiServicePrincipal -Engine $engine `
  -DisplayName "*Writer*"

# DisplayName + ScopeKind einschränken
Get-AzureApiServicePrincipal -Engine $engine `
  -DisplayName "GraphReader" `
  -ScopeKind Graph
```

### 10.4 Nach ScopeKind filtern

```powershell
# Alle Graph-Service Principals (über alle Tenants)
Get-AzureApiServicePrincipal -Engine $engine `
  -ScopeKind Graph

# Alle ARM-Service Principals eines Tenants
Get-AzureApiServicePrincipal -Engine $engine `
  -ScopeKind Arm `
  -TenantDomain "contoso.com"
```

Fehlerszenarien:

- Engine ohne `StorageTableConfig`:

  - Cmdlet bricht mit klarer Fehlermeldung ab: kein Storage‑basierter Katalog verfügbar.

- Katalog konnte nicht geladen werden (z. B. Zertifikat/Netzwerkfehler):

  - Cmdlet bricht mit Fehlermeldung ab, die auf Konfiguration/Credentials/Netzwerk hinweist.
  - Laden ist cancelbar (`Ctrl+C`, Pipeline‑Stop).

- Katalog ist leer oder Filter liefern keine Treffer:

  - keine Ausnahme, lediglich keine Ausgabe.  
    Mit `-Verbose` werden Hinweise ausgegeben (z. B. ob die Tabelle leer ist oder der Filter keine Ergebnisse liefert).

---

## 11. Schnellübersicht – häufige Einzeiler

```powershell
# Engine erstellen (Default-Profil)
$engine = New-AzureApiEngine

# Logging aktivieren (Console)
Set-AzureApiLogging -Engine $engine -EnableConsole -Level Information

# Service Principal registrieren (Secret)
Register-AzureApiTenant -Engine $engine `
  -TenantId "contoso.com" `
  -ClientId "11111111-1111-1111-1111-111111111111" `
  -ClientSecret "secret" `
  -ApiResourceScopeName Graph

# Service Principal registrieren (FromCatalog, DisplayName)
Register-AzureApiTenant -Engine $engine `
  -TenantId "contoso.com" `
  -ServicePrincipalDisplayName "GraphReader" `
  -ApiResourceScopeName Graph

# Engine starten
Start-AzureApiEngine -Engine $engine

# Request enqueuen und auf Ergebnisse warten (Handle-basiert, asynchron)
$handle  = Add-AzureApiRequest -Engine $engine -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users" -PassThru
$results = Wait-AzureApiResult -Handle $handle

# Synchroner Single-Request ohne globale Result-Queue
Invoke-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users" `
  -TimeoutSeconds 60

# Service-Principal-Katalog ansehen (wenn StorageTableConfig/IdentityConfig konfiguriert ist)
Get-AzureApiServicePrincipal -Engine $engine |
  Format-Table TenantDefaultDomain, DisplayName, ScopeKind

# Engine stoppen und freigeben
Stop-AzureApiEngine   -Engine $engine
Remove-AzureApiEngine -Engine $engine