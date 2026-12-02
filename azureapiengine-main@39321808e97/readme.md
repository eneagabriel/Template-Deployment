# AzureApiEngine – Überblick und Getting Started

Die **AzureApiEngine** ist eine hochperformante, asynchrone Engine für parallele Azure‑API‑Requests:

- Microsoft Graph  
- Azure Resource Manager (ARM)  
- Azure Key Vault  
- Azure Storage (Tables)

Sie stellt PowerShell‑Cmdlets und eine C#‑API bereit und übernimmt:

- parallele Verarbeitung und Priorisierung von Requests,
- Token‑Handling (Service Principals + Benutzer‑Tokens),
- automatische Retries, Throttling und CircuitBreaker,
- Graph‑Batching und Auto‑Paging (über einen globalen `PagingMode` und per‑Request‑Overrides),
- Logging und Metriken.

Die Engine unterstützt sowohl asynchrone Workflows mit `Add-AzureApiRequest` und `Wait-AzureApiResult` / `Get-AzureApiResult` als auch einen synchronen Single‑Request‑Pfad über `Invoke-AzureApiRequest`.

> Ausführliche Architekturdetails (inkl. Diagrammen) findest du in  
> [`docs/architecture.md`](./docs/architecture.md).  
> Ein kompaktes Cmdlet‑Cheatsheet gibt es in  
> [`docs/cheatsheet.md`](./docs/cheatsheet.md).

---

## Inhalt

1. [Installation und Voraussetzungen](#1-installation-und-voraussetzungen)  
2. [Schnellstart – PowerShell](#2-schnellstart--powershell)  
3. [Schnellstart – C#](#3-schnellstart--c)  
4. [Identity- und Token-Handling – Kurzüberblick](#4-identity--und-token-handling--kurzüberblick)  
5. [Service-Principal-Katalog (Storage Table)](#5-service-principal-katalog-storage-table)  
6. [PowerShell-Cmdlets – Übersicht](#6-powershell-cmdlets--übersicht)  
7. [Weiterführende Dokumentation](#7-weiterführende-dokumentation)

---

## 1. Installation und Voraussetzungen

- .NET 6.0 oder höher  
- PowerShell 7 (für Cmdlets empfohlen)  
- Zugriff auf Azure AD / Entra ID und die gewünschten APIs (Graph/ARM/KeyVault/Storage)

### 1.1 Verwendung als PowerShell‑Modul

Typischerweise wird die Engine als Modul geladen (z. B. via `Import-Module` oder durch Installation aus einer internen Quelle).

```powershell
# Beispiel: Lokales Modul importieren
Import-Module .\AzureApiEngine.psd1 -Force
```

### 1.2 Verwendung in C#‑Projekten

In C# wird das Paket als Library referenziert (z. B. via NuGet oder Projekt‑Referenz).

```csharp
using AzureApiEngine;

var options = AzureApiEngineOptions.ForProfile(AzureApiEngineProfile.Default);
var msal    = new MultiTenantMsalProvider();
var engine  = new AzureApiEngine(options, msal);
```

Die ausführliche C#‑Nutzung (inkl. Identity‑Fassade) wird unten und in `docs/architecture.md` beschrieben.

---

## 2. Schnellstart – PowerShell

Die Engine kennt zwei grundlegende Request‑Wege:

- **asynchron über die Engine** mit `Add-AzureApiRequest` und `Wait-AzureApiResult` bzw. `Get-AzureApiResult`  
  (Id‑basiert: `ParentRequestId` als String oder `RequestHandle`‑Objekt)
- **synchron** für einzelne Requests über `Invoke-AzureApiRequest`

### 2.1 Engine erstellen

```powershell
# Engine mit Default-Profil (Concurrency, PagingMode=Auto, Graph-Batching an, value-Flattening aus)
$engine = New-AzureApiEngine
```

Optional mit Storage‑Table‑Konfiguration und IdentityConfig (siehe Cheatsheet):

```powershell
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

Wichtige globale Optionen von `New-AzureApiEngine`:

- `-Profile`: vorkonfigurierte Profile (`Default`, `HighThroughput`, `LowLatency`).
- `-Concurrency`: Anzahl paralleler Worker‑Tasks.
- `-MaxQueueSize`: maximale Queue‑Tiefe.
- `-ResultBodyType`: globale Ausgabeform (`Json` / `Object`).
- `-ValueFlattening`: globales Flattening (`Flatten` / `NoFlatten`).
- `-PagingMode`: globaler Paging‑Modus (`Auto` / `Manual`).
- `-DisableBatch`: Graph‑Batching global deaktivieren.
- `-FullErrorSummary`: vollständiges Fehler‑Parsing aktivieren.
- `-DetailedStatus`: detaillierte Statusinformationen (Scheduler, CircuitBreaker).

### 2.2 Logging konfigurieren

```powershell
# Console-Logging + Queue-Logging auf "Information"
$obs = Set-AzureApiLogging -Engine $engine `
  -EnableConsole `
  -EnablePsLogger `
  -Level Information

# Logs ansehen
$obs.Events.GetConsumingEnumerable() |
  Select-Object Timestamp, Level, Kind, TenantId, Message
```

- `-EnableConsole`: schreibt farbig in die Konsole.
- `-EnablePsLogger`: stellt eine Queue (`QueueAzureApiObserver`) bereit, die aus PowerShell konsumiert werden kann.
- `-EnableFile`: Datei‑Logging mit Rolling (Pfad über `-LogFilePath`).

Logging deaktivieren:

```powershell
Set-AzureApiLogging -Engine $engine -Level None
```

### 2.3 Tenant registrieren (Service Principal)

```powershell
Register-AzureApiTenant -Engine $engine `
  -TenantId "contoso.com" `
  -ClientId "11111111-1111-1111-1111-111111111111" `
  -ClientSecret "super-secret" `
  -ApiResourceScopeName Graph
```

- Registriert eine Confidential‑Client‑App (Client Credentials) für Microsoft Graph im internen MSAL‑Provider.
- `ApiResourceScopeName` kann `Default`, `Graph`, `Arm`, `KeyVault` oder `Storage` sein.
- Alternativ kann eine Zertifikatsauthentifizierung (`-CertificateThumbprint`) oder eine Registrierung aus dem Storage‑Table‑Katalog (`-ServicePrincipalDisplayName` / `-ClientId` mit FromCatalog‑ParameterSets) verwendet werden.

### 2.4 Interaktiver Login

```powershell
Connect-AzureApiEngine -Engine $engine `
  -TenantId "contoso.com" `
  -LoginHint "admin@contoso.com" `
  -Scopes "Directory.Read.All"

# Neuer Tenant-Kontext ohne Übernahme eines zuvor verwendeten Kontos:
Connect-AzureApiEngine -Engine $engine `
  -TenantId "fabrikam.com" `
  -ForceAccountSelection `
  -Scopes "Directory.Read.All"
```

- Erwirbt ein Benutzer‑Access‑Token via MSAL PublicClient (interaktiver Flow).
- Token wird im `TokenIsolationStore` für `(TenantId, Scope)` gespeichert.
- Spätere Requests nutzen dieses Token, soweit möglich.
- Ohne `-TenantId` wird `organizations` verwendet; der Benutzer wählt den Tenant im Login‑Dialog selbst.
- Mit `-LoginHint` wird das Konto im MSAL-Cache ausgewählt bzw. im Systembrowser vorausgewählt.
  Das Rückgabeobjekt enthält das tatsächlich ausgewählte Konto in `Account`.
- Mit `-ForceAccountSelection` wird kein erstes gecachtes Konto still ausgewählt. MSAL öffnet
  `Prompt.SelectAccount`, damit insbesondere beim Wechsel zu einem anderen Tenant ein passendes
  Konto gewählt werden kann. `-ForceAccountSelection` darf nicht mit `-LoginHint` kombiniert werden.

### 2.5 Request ausführen – asynchroner Pfad mit `Add-AzureApiRequest`

```powershell
# Engine-Worker starten (einmalig)
Start-AzureApiEngine -Engine $engine

# Request enqueuen und RequestHandle erhalten
$handle = Add-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users" `
  -PassThru

# Auf alle Ergebnisse (inkl. Paging und Retries) warten
$results = Wait-AzureApiResult -Handle $handle

$results | Select-Object TenantId, StatusCode, Method, Url, Error
```

Eigenschaften:

- `Add-AzureApiRequest` erzeugt immer einen **Root‑Request**.
- Ohne `-PassThru`:

  - Rückgabe: `ParentRequestId` (string),
  - Ergebnisse landen in der globalen Result‑Queue (`Get-AzureApiResult`).

- Mit `-PassThru`:

  - Rückgabe: `RequestHandle`,
  - standardmäßig werden Ergebnisse nur über den Handle bereitgestellt (keine globale Result‑Queue),
  - mit `-UseGlobalResults` können Ergebnisse zusätzlich in der globalen Result‑Queue verfügbar gemacht werden.

### 2.6 Asynchrone Requests mit globaler Result‑Queue

```powershell
# Root-Request enqueuen, ParentRequestId (string) erhalten
$parentId = Add-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users"

# Ein einzelnes Ergebnis aus der globalen Result-Queue lesen (non-blocking)
$result = Get-AzureApiResult -Engine $engine

# Alle aktuell verfügbaren Ergebnisse lesen
$allResults = Get-AzureApiResult -Engine $engine -All
```

- In diesem Modus werden alle Ergebnisse in der globalen Result‑Queue der Engine abgelegt.
- `ParentRequestId` kann zusammen mit `HasMoreInParent` genutzt werden, um zu sehen, wann eine Request‑Gruppe vollständig ist.

### 2.7 Synchroner Single‑Request‑Pfad mit `Invoke-AzureApiRequest`

`Invoke-AzureApiRequest` führt einen einzelnen Request synchron aus und gibt `AzureApiResult`‑Objekte direkt zurück. Dabei werden Paging und Retries genauso wie im asynchronen Pfad verarbeitet, Ergebnisse landen aber **nicht** in der globalen Result‑Queue.

```powershell
# Einfacher synchroner GET-Request gegen Graph
Invoke-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users"
```

Beispiele:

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

# Request mit eigener RetryPolicyConfig (PolicyConfig-ParameterSet)
$policy = [AzureApiEngine.AzureApiRetryPolicyConfig]::new()
$policy.DefaultMaxAttempts = 3
Invoke-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users" `
  -RetryPolicyConfig $policy

# Body als Raw-JSON und ohne Auto-Paging
Invoke-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/auditLogs/signIns" `
  -ResultBodyType Json `
  -PagingMode Manual

# Timeout für den gesamten synchronen Request anpassen
Invoke-AzureApiRequest -Engine $engine `
  -TenantId "contoso.com" `
  -Url "https://graph.microsoft.com/v1.0/users" `
  -TimeoutSeconds 60
```

Eigenschaften:

- Ergebnisse werden ausschließlich über einen internen `RequestHandle` gesammelt und nach Completion direkt vom Cmdlet ausgegeben.
- Die globale Result‑Queue wird nicht genutzt; bestehende Workflows mit `Add-AzureApiRequest` + `Get-AzureApiResult` bleiben unbeeinflusst.
- `TimeoutSeconds` (Standard: 300) begrenzt die Gesamtdauer (inkl. Paging und Retries). Bei Timeout oder Benutzerabbruch wird ein terminierender Fehler mit Kategorie `OperationTimeout` geworfen.

---

## 3. Schnellstart – C#

> Die folgenden Beispiele zeigen den direkten C#‑Zugriff auf die Engine.  
> Sie richten sich an Entwickler, die die Engine ohne PowerShell nutzen wollen.

### 3.1 Engine in C# erstellen und verwenden

```csharp
using System;
using System.Threading;
using System.Threading.Tasks;
using AzureApiEngine;

public class Demo
{
    public async Task RunAsync()
    {
        var options = AzureApiEngineOptions.ForProfile(AzureApiEngineProfile.Default);
        var msal    = new MultiTenantMsalProvider();
        var engine  = new AzureApiEngine(options, msal);

        // Worker starten
        await engine.StartAsync(CancellationToken.None);

        // Tenant registrieren (optional, wenn kein StorageTable/IdentityConfig genutzt wird)
        msal.RegisterTenantWithClientSecret(
            tenantId: "contoso.com",
            clientId: "11111111-1111-1111-1111-111111111111",
            clientSecret: "super-secret",
            scopeKind: ApiResourceScope.Graph);

        // Request über Convenience-Overload enqueuen (Root-Request)
        var handle = engine.EnqueueRoot(
            tenantId: "contoso.com",
            url: "https://graph.microsoft.com/v1.0/users",
            method: "GET");

        // Auf Completion warten (inkl. Paging und Retries)
        var results = await handle.WaitForCompletionAsync();
        foreach (var r in results)
        {
            Console.WriteLine($"{r.TenantId} {r.StatusCode} {r.Url}");
        }

        await engine.StopAsync(TimeSpan.FromSeconds(60));
        await engine.DisposeAsync();
    }
}
```

### 3.2 Paging und Optionen in C#

Wenn du feingranulare Kontrolle brauchst, kannst du `AzureApiRequestOptions` direkt verwenden:

```csharp
var reqOptions = new AzureApiRequestOptions
{
    TenantId   = "contoso.com",
    Url        = "https://graph.microsoft.com/v1.0/users",
    Method     = "GET",
    UseBatch   = true,
    PagingMode = PagingMode.Auto           // per Request Auto-Paging erzwingen
};

var handle  = engine.EnqueueRoot(reqOptions);
var results = await handle.WaitForCompletionAsync();

foreach (var r in results)
{
    Console.WriteLine($"{r.StatusCode} {r.Url} HasMoreInParent={r.HasMoreInParent}");
}
```

- `PagingMode` auf Request‑Ebene überschreibt den globalen Modus.
- `ResultBodyType`, `ValueFlattening`, `RetryPolicyConfig`, `ServicePrincipalName/ClientId` können ebenfalls per Request gesetzt werden.

### 3.3 Identity‑Fassade in C#

Die Engine stellt eine API‑Fassade bereit, um Identität/Tenants zu verwalten:

```csharp
using System;
using System.Threading.Tasks;
using AzureApiEngine;

public class IdentityDemo
{
    public async Task DemoAsync(AzureApiEngine.AzureApiEngine engine)
    {
        // Identity-Fassade erzeugen
        IAzureApiIdentityService identity = engine.CreateIdentityService();

        // Tenant-Auflösung (GUID, Domain, Name) inkl. optionaler Discovery
        Guid? tid = await identity.TryResolveTenantIdAsync("contoso.com");
        Console.WriteLine($"TenantId: {tid}");

        // Normalisierte Tenant-Identität (Guid?, Domain, Input)
        var info = identity.ResolveTenant("contoso");
        Console.WriteLine($"Tenant: {info}");

        // Service-Principal-Katalog nutzen (wenn StorageTableConfig gesetzt ist)
        if (identity.HasServicePrincipalCatalog)
        {
            var all = await identity.GetAllServicePrincipalsAsync();
            foreach (var sp in all)
            {
                Console.WriteLine($"{sp.TenantDefaultDomain} | {sp.DisplayName} | {sp.ScopeKind}");
            }

            // Nach ClientId filtern
            var byClientId = await identity.GetServicePrincipalsByClientIdAsync(
                new Guid("11111111-1111-1111-1111-111111111111"));

            // Nach DisplayName-Pattern filtern
            var writers = await identity.GetServicePrincipalsByDisplayNameLikeAsync("*Writer*");
        }
    }
}
```

---

## 4. Identity‑ und Token‑Handling – Kurzüberblick

Die vollständige Beschreibung findest du in `docs/architecture.md`. Hier nur die wichtigsten Punkte:

- **TenantInput** (GUID, Domain, Name, URL) wird über `TenantIdentityResolver` in eine `TenantIdentity` normalisiert:

  - `TenantId` (Guid?),
  - `TenantDomain` (string?),
  - `Input` (Originalstring).

- `TenantIdentityResolver` verwendet intern `TenantInputNormalizer`, um aus nicht‑Guid‑Input eine Domain abzuleiten (inkl. URI‑Host und `.onmicrosoft.com`‑Heuristik).

- Zwischen **Tenant‑GUID** und **Domänen** wird ein Mapping gepflegt:

  - `Guid → bevorzugte Domain` (z. B. `contoso.com`),
  - `Domain → Guid`.

- Quellen für dieses Mapping:

  - Storage‑Table‑Katalog (`ServicePrincipalCatalog`),
  - erfolgreiche Token‑Akquisitionen (`Register-AzureApiTenant`, `Connect-AzureApiEngine`, `IdentityCoordinator`),
  - IdentityConfig (Defaults).

- **TokenIsolationStore**:

  - Cache pro `(TenantKey, Scope)` mit per‑Entry‑Semaphore,
  - unterscheidet zwischen Tokens, die über MSAL (Confidential/Public) geholt wurden, und Tokens, die manuell gesetzt wurden (z. B. interaktive Benutzer‑Tokens über `Connect-AzureApiEngine`).

- **IdentityCoordinator**:

  - orchestriert alle Identity‑Entscheidungen (Tenantkennung, ServicePrincipal‑Auswahl, Token‑Akquise, optional Tenant‑Discovery‑Fallback),
  - hängt alle Identity‑Operationen an den Engine‑Lebenszyklus (`Engine.EngineToken`) und respektiert zusätzlich das CancellationToken des Aufrufers (z. B. aus Cmdlets),
  - lernt frühzeitig Tenant‑GUID und Domänen aus Tokens und Storage‑Table.

---

## 5. Service‑Principal‑Katalog (Storage Table)

Wenn die Engine mit einer `StorageTableConfig` oder IdentityConfig mit `storageTable` erstellt wurde, lädt sie im Hintergrund einen `ServicePrincipalCatalog`.

Nutzen:

- zentrale Verwaltung von Service Principals pro Tenant (inkl. Tenant‑Domänen),
- Verwaltung mehrerer Scopes pro Tenant (`Graph`, `Arm`, `KeyVault`, `Storage`, `Default`),
- Pre‑Seeding von `TenantId ↔ Domänen`‑Mappings für eine zuverlässige Tenantauflösung.

**PowerShell‑Zugriff**: via `Get-AzureApiServicePrincipal`.  
**C#‑Zugriff**: via `IAzureApiIdentityService`.

Beispiel PowerShell:

```powershell
# Alle Service Principals
Get-AzureApiServicePrincipal -Engine $engine

# Nur Graph-Service Principals für einen Tenant
Get-AzureApiServicePrincipal -Engine $engine `
  -TenantDomain "contoso.com" `
  -ScopeKind Graph
```

Beispiel C#:

```csharp
var identity = engine.CreateIdentityService();

if (identity.HasServicePrincipalCatalog)
{
    var graphSps = await identity.GetServicePrincipalsByScopeKindAsync(ApiResourceScope.Graph);
    // ...
}
```

---

## 6. PowerShell‑Cmdlets – Übersicht

Die wichtigsten Cmdlets (Details und Beispiele in `docs/cheatsheet.md`):

### 6.1 Engine‑Lifecycle

- `New-AzureApiEngine` – Engine erstellen.
- `Start-AzureApiEngine` – Worker starten.
- `Stop-AzureApiEngine` – Engine kooperativ stoppen (Cmdlet‑Cancel wird unterstützt).
- `Remove-AzureApiEngine` – Engine disposen, Ressourcen freigeben.
- `Get-AzureApiEngineStatus` – Status/Metadaten (Queue, Requests, Tokens, CircuitBreaker).

### 6.2 Logging

- `Set-AzureApiLogging` – Logging‑Ziele und Loglevel konfigurieren.

### 6.3 Identity

- `Register-AzureApiTenant` – App‑Registrierung (Secret/Certificate/FromCatalog) für einen Tenant (Cmdlet‑Cancel unterstützt die Test‑Tokenakquise).
- `Connect-AzureApiEngine` – interaktiver Benutzer‑Login (ähnlich `Connect-MgGraph`).
- `Get-AzureApiServicePrincipal` – Storage‑Table‑basierten Service‑Principal‑Katalog abfragen (Katalog‑Laden ist cancelbar).
- `Resolve-AzureTenantId` – GUID/Domain/Name/URL → Tenant‑GUID via Cache oder Discovery.

### 6.4 Requests

- `Add-AzureApiRequest` – Request enqueuen (Root‑Request); Rückgabe:

  - ohne `-PassThru`: `ParentRequestId` (string),
  - mit `-PassThru`: `RequestHandle`‑Objekt (inkl. `-UseGlobalResults`‑Option).

- `Get-AzureApiResult` – aus der globalen Result‑Queue lesen (ein Ergebnis oder alle aktuell verfügbaren).
- `Wait-AzureApiResult` – auf Completion eines `RequestHandle` warten und alle Ergebnisse zurückgeben.
- `Invoke-AzureApiRequest` – einen einzelnen Request synchron ausführen (Root + Paging + Retries) und alle zugehörigen `AzureApiResult`‑Objekte direkt zurückgeben, ohne die globale Result‑Queue zu verwenden.

---

## 7. Weiterführende Dokumentation

- **Architektur, Identity‑Flow, Retry/Throttling, Pipeline**  
  (inkl. ASCII‑Diagramme):  
  [`docs/architecture.md`](./docs/architecture.md)

- **Cheat Sheet**  
  (PowerShell‑Workflows, Einzeiler, Beispiele):  
  [`docs/cheatsheet.md`](./docs/cheatsheet.md)