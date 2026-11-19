# AzureApiEngine – Architektur & Flows

Diese Datei beschreibt die Architektur der **AzureApiEngine** im Detail und zeigt mehrere **ASCII‑Diagramme**, die den Aufbau und die wichtigsten Flows visualisieren:

- Gesamtarchitektur
- Worker‑/Queue‑Modell
- Identity‑Layer (Tenantauflösung, Token‑Handling, Service‑Principal‑Katalog)
- Request‑Pipeline (Routing → CircuitBreaker → BatchExecution → Execution → ResultMetrics → Deserialization → Paging → Flattening)
- Retry/Throttling/CircuitBreaker‑Zusammenspiel
- Cancellation‑Strategie (EngineToken, StopAsync, Cmdlet‑Cancel)
- Unterschiede zwischen `Add-AzureApiRequest` (asynchron) und `Invoke-AzureApiRequest` (synchron)

Die Diagramme sind bewusst „groß“ und textuell gehalten, ohne Codeausschnitte, um einen klaren Überblick zu geben.

---

## 1. High‑Level‑Architektur

### 1.1 Gesamtbild

Das folgende Diagramm zeigt die Engine in ihrem Kontext: von PowerShell / C#‑Host über die Engine hin zu Infrastruktur, Identity‑Schicht und den Ziel‑APIs.

```text
     +---------------------------------------------------------------+
     |                     Host / Anwendungen                        |
     |---------------------------------------------------------------|
     |   PowerShell:                                                 |
     |     - New-AzureApiEngine                                      |
     |     - Set-AzureApiLogging                                     |
     |     - Register-AzureApiTenant                                 |
     |     - Connect-AzureApiEngine                                  |
     |     - Add-AzureApiRequest                                     |
     |     - Invoke-AzureApiRequest                                  |
     |     - Get-AzureApiResult / Wait-AzureApiResult                |
     |     - Get-AzureApiServicePrincipal                            |
     |     - Get-AzureApiEngineStatus                                |
     |     - Stop-/Remove-AzureApiEngine                             |
     |     - Resolve-AzureTenantId                                   |
     |                                                               |
     |   C#:                                                         |
     |     - AzureApiEngineOptions.ForProfile(...)                   |
     |     - new AzureApiEngine(..., new MultiTenantMsalProvider())  |
     |     - engine.EnqueueRoot(...), RequestHandle                  |
     |     - engine.ReadResultsAsync(...), handle.WaitForCompletion  |
     |     - engine.CreateIdentityService()                          |
     +-------------------------------+-------------------------------+
                                     |
                                     v
+--------------------------------------------------------------------------+
|                              AzureApiEngine                              |
|--------------------------------------------------------------------------|
|  Options (AzureApiEngineOptions)                                         |
|  - Concurrency, MaxQueueSize                                             |
|  - DefaultResultBodyType (Json / Object)                                 |
|  - ValueFlattening (Flatten / NoFlatten)                                 |
|  - PagingMode (Auto / Manual)                                            |
|  - RetryPolicyConfig (MaxAttempts, MinDelay, StatusCodeRules, DelayFunc) |
|  - EnableGraphBatch, GraphMicroBatchWindowMs                             |
|  - StorageTableConfig                                                    |
|  - DefaultServicePrincipalName/ClientId                                  |
|  - EnableTenantDiscoveryFallback                                         |
|                                                                          |
|  Identity & Tokens                                                       |
|  - TenantIdentityResolver                                                |
|  - CertificateCache                                                      |
|  - ServicePrincipalCatalog? (aus StorageTableConfig)                     |
|  - IdentityCoordinator                                                   |
|  - TokenIsolationStore                                                   |
|  - IMultiTenantMsalProvider (MultiTenantMsalProvider)                    |
|                                                                          |
|  Pipeline & Execution                                                    |
|  - RequestPipeline (Routing, CircuitBreaker, BatchExecution, Execution,  |
|                    ResultMetrics, Deserialization, Paging, Flattening)   |
|  - AdaptiveScheduler pro Tenant                                          |
|  - CircuitBreaker pro Tenant+ApiType                                     |
|  - AzureApiRetryPolicy / AzureApiThrottlePolicy                          |
|                                                                          |
|  Infrastruktur & Worker                                                  |
|  - AzureApiEngineInfrastructure                                          |
|    - HttpHandler / HttpClient                                            |
|    - IAzureApiRoutingPolicy (DefaultAzureApiRoutingPolicy)               |
|    - IAzureApiHttpExecutor (DefaultAzureApiHttpExecutor)                 |
|    - IAzureApiRequestSource (PriorityRequestQueue)                       |
|    - IAzureApiBatchBuilder (DefaultAzureApiBatchBuilder)                 |
|  - Worker-Tasks (StartAsync/StopAsync, EngineToken)                      |
|  - Request-Queue (PriorityRequestQueue)                                  |
|  - ResultChannel + ParentTracker                                         |
+--------------------------------------------------------------------------+
                                     |
                                     v
+--------------------------------------------------------------------------+
|                               Azure-APIs                                 |
|--------------------------------------------------------------------------|
|  Microsoft Graph  |  Azure Resource Manager  |  Key Vault   |  Storage   |
|  https://graph... |  https://management...   |  https://... |  https://  |
+--------------------------------------------------------------------------+
```

---

## 2. Worker‑ und Queue‑Modell

### 2.1 Prioritäts‑Queue und Worker

Die Engine nutzt eine prioritätsbasierte Queue (`PriorityRequestQueue`) plus mehrere Worker‑Tasks. Kleinere Prioritätswerte bedeuten höhere Priorität.

```text
               EnqueueRoot(...)             EnqueueChild(...)
          +--------------------------+--------------------------+
          |                          |                          |
          v                          v                          v
+---------------------------------------------------------------------------+
|                         PriorityRequestQueue                              |
|---------------------------------------------------------------------------|
|  - SortedDictionary<int Priority, Queue<AzureApiRequest>>                 |
|  - Channel<bool> _signalChannel (Kapazität = MaxQueueSize)                |
|                                                                           |
|  Enqueue(request):                                                        |
|    1. _signalChannel.Writer.WriteAsync(true) (blockiert bei voller Queue) |
|    2. Request.Priority bestimmen                                          |
|    3. Request in passende Queue einfügen                                  |
|    4. _count++                                                            |
|                                                                           |
|  WaitToReadAsync(ct):                                                     |
|    - wartet auf neue Elemente im _signalChannel                           |
|                                                                           |
|  TryDequeue():                                                            |
|    1. kleinste Priority mit nicht-leerer Queue suchen                     |
|    2. Request dequeue                                                     |
|    3. _count--                                                            |
|    4. _signalChannel.Reader.TryRead(out _) (Platz freigeben)              |
+---------------------------------------------------------------------------+
                           ^                    ^
                           |                    |
                           |                    |
                 +---------+--------+ +---------+--------+
                 |     Worker-0     | |     Worker-1     |
                 |------------------| |------------------|
                 | loop:            | | loop:            |
                 |  WaitToReadAsync | |  WaitToReadAsync |
                 |  TryDequeue      | |  TryDequeue      |
                 |  Scheduler.Enter | |  Scheduler.Enter |
                 |  ExecutePipeline | |  ExecutePipeline |
                 +------------------+ +------------------+
                           ...               ...
```

Jeder Worker läuft in einem eigenen Task (`StartAsync` erzeugt `Concurrency` Worker) und nutzt den **EngineToken** (`AzureApiEngine.EngineToken`) als Cancel‑Signal.

### 2.2 Adaptive Scheduler pro Tenant

Der Scheduler steuert die Parallelität und ein adaptives Delay pro Tenant.

```text
 +-------------------------------------+
 | AdaptiveScheduler                   |
 +-------------------------------------+
 | - SemaphoreSlim _throttle           |
 | - double _currentDelay (Sekunden)   |
 +-------------------------------------+
 | EnterAsync(ct):                     |
 |   1. delay = _currentDelay          |
 |   2. Task.Delay(delay, ct)          |
 |   3. _throttle.WaitAsync(30s, ct)   |
 |                                     |
 | Exit():                             |
 |   - _throttle.Release()             |
 |                                     |
 | OnSuccess():                        |
 |   - _currentDelay = max(0.05,       |
 |                  _currentDelay*0.9) |
 |                                     |
 | OnThrottle():                       |
 |   - _currentDelay = min(5.0,        |
 |                  _currentDelay*1.5) |
 |                                     |
 | CurrentDelay (read-only)            |
 +-------------------------------------+
```

- **OnSuccess**: Delay wird reduziert (bis zu 50 ms Minimaldelay).
- **OnThrottle**: Delay wird erhöht (bis max. 5 s).

Damit kann die Engine pro Tenant auf Throttling reagieren, ohne globale Pausen erzwingen zu müssen.

---

## 3. Identity‑Layer im Detail

Der Identity‑Layer koordiniert Tenantauflösung, Service Principals und Token‑Akquise.

### 3.1 Komponentenübersicht

```text
+-----------------------------------------------------------+
|                   IdentityCoordinator                     |
|-----------------------------------------------------------|
|  Eingaben:                                                |
|    - tenantInput (GUID, Domain, Name, URL)                |
|    - scope (Resource/Scope String, z.B. https://graph...) |
|    - scopeKind (Graph/Arm/KeyVault/Storage/Default)       |
|    - perRequestSpName / perRequestSpClientId              |
|    - CancellationToken (mit EngineToken verknüpft)        |
|                                                           |
|  Abhängigkeiten:                                          |
|    - AzureApiEngine (EngineToken)                         |
|    - TenantIdentityResolver                               |
|    - CertificateCache                                     |
|    - ServicePrincipalCatalog?                             |
|    - IMultiTenantMsalProvider                             |
|    - TokenIsolationStore                                  |
|    - IAzureApiObserver?                                   |
|    - DefaultServicePrincipalName/ClientId                 |
|    - EnableTenantDiscoveryFallback                        |
+-------------+-----------------------------+---------------+
              |                             |
              v                             v
 +-------------------------+   +---------------------------+
 |  TenantIdentityResolver |   | ServicePrincipalCatalog?  |
 +-------------------------+   +---------------------------+
 |   Guid ↔ Domain Cache   |   | aus Storage Table geladen |
 +-------------------------+   +---------------------------+
              |                             |
              v                             v
     +-------------------+     +---------------------------+
     | CertificateCache  |     | IMultiTenantMsalProvider  |
     +-------------------+     | (MultiTenantMsalProvider) |
                               +---------------------------+
                               |   Confidential-Clients    |
                               |      Public-Clients       |
                               +---------------------------+
                                             |
                                             v
                                     +-----------------+
                                     |  TokenIsolation |
                                     |     Store       |
                                     +-----------------+
                                     | TenantKey+Scope |
                                     | -> TokenEntry   |
                                     +-----------------+
```

- `TenantIdentityResolver` kennt bekannte Mappings `Guid ↔ Domain` und normalisiert Input (via `TenantInputNormalizer`).
- `CertificateCache` lädt Zertifikate (CurrentUser\My) anhand des Thumbprints und cached sie.
- `ServicePrincipalCatalog` lädt Service‑Principal‑Infos aus einer Azure Table Storage‑Tabelle.
- `MultiTenantMsalProvider` verwaltet MSAL‑Clients pro Tenant und ScopeKind.
- `TokenIsolationStore` cached Tokens pro `(TenantKey, Scope)` atomar.

### 3.2 Identity‑Flow für `GetTokenAsync`

Der IdentityCoordinator orchestriert die Auswahl des Tokenpfads:

```text
Input: tenantInput, scope, scopeKind, perRequestSpName/ClientId, ct

 0. effectiveCt = LinkedToken(engine.EngineToken, ct)
    (Cancellation reagiert auf EngineStop + Aufrufer)

 1. Tenant normalisieren:
    TenantIdentity identity = TenantResolver.Resolve(tenantInput)
    => identity.TenantId? (Guid), identity.TenantDomain?, identity.Input

 2. CacheKey bestimmen:
    cacheKeyTenant =
        identity.TenantId?.ToString("D")
        or identity.TenantDomain
        or null (wenn weder Guid noch Domain bekannt)

 3. TokenIsolationStore: FastPath
    if cacheKeyTenant != null AND TokenStore.HasValidToken(cacheKeyTenant, scope):
        return TokenStore.GetTokenAsync(cacheKeyTenant, scope, dummyAcquire, effectiveCt).Token

 4. MSAL: bereits registrierte App?
    if cacheKeyTenant != null AND Msal.CanAcquire(cacheKeyTenant, scopeKind):
        entry = Msal.AcquireAsync(cacheKeyTenant, scope, scopeKind, effectiveCt)
        RegisterTenantMappingFromToken(entry, identity)
        effectiveKey = entry.TenantId ?? cacheKeyTenant
        if effectiveKey != null:
            TokenStore.SetToken(effectiveKey, scope, entry)
        return entry.Token

 5. ServicePrincipalCatalog (Storage Table)
    if ServicePrincipalCatalog != null:
        await catalog.EnsureLoadedAsync(effectiveCt)
        spEntry = catalog.TrySelectServicePrincipal(
                     tenant: identity,
                     scopeKind: scopeKind,
                     servicePrincipalName: perRequestSpName ?? defaultSpName,
                     servicePrincipalClientId: perRequestSpClientId ?? defaultSpClientId)

        if spEntry != null:
           cert = CertificateCache.GetCertificate(spEntry.CertificateThumbprint)

           msalTenantKey =
               spEntry.TenantId != Guid.Empty
                   ? spEntry.TenantId.ToString("D")
                   : identity.TenantDomain ?? identity.Input

           Msal.RegisterTenantWithCertificate(
               msalTenantKey,
               spEntry.ClientId.ToString("D"),
               cert,
               spEntry.ScopeKind)

           entry = Msal.AcquireAsync(msalTenantKey, scope, spEntry.ScopeKind, effectiveCt)
           effectiveTenantKey = entry.TenantId ?? msalTenantKey
           RegisterTenantMappingFromToken(entry, identity, spEntry.TenantDefaultDomain)
           if effectiveTenantKey != null:
               TokenStore.SetToken(effectiveTenantKey, scope, entry)
           return entry.Token

 6. Optionaler Tenant-Discovery-Fallback
    if EnableTenantDiscoveryFallback
       AND identity.TenantId == null
       AND identity.TenantDomain != null:
        discoveredGuid = TenantDiscoveryHelper.TryResolveTenantIdFromDomainAsync(
                             identity.TenantDomain, timeout: 15s, effectiveCt)
        if discoveredGuid != null:
            newIdentity = TenantIdentity(discoveredGuid, identity.TenantDomain, identity.Input)
            TenantResolver.RegisterMapping(discoveredGuid, identity.TenantDomain)
            identity, cacheKeyTenant, hadCacheKeyTenant werden aktualisiert
            -> zurück zu 3/4/5 mit newIdentity
        else:
            warn: discovery failed

 7. Kein Tokenpfad gefunden → Exception + Warn-Log mit Diagnosedetails
```

Der IdentityCoordinator loggt dabei, ob:

- ein CacheKeyTenant verfügbar war,
- MSAL‑Registrierungen existierten,
- ein passender Service Principal aus dem Katalog gefunden wurde,
- Discovery aktiviert/versucht/erfolgreich war.

### 3.3 Tenant‑Discovery & Input‑Normalisierung

Für Eingaben wie `"contoso"`, `"contoso.com"`, `"https://contoso.com"`, `"GUID"` gibt es:

```text
TenantInputNormalizer:
 - TryParseGuid(input) → Guid?
 - GetTenantDomain(input) → Domain (z.B. contoso.com)

TenantDiscoveryHelper:
 - TryResolveTenantIdFromDomainAsync(domain, timeout, ct) → Guid?
```

Diese werden verwendet:

- im PowerShell‑Cmdlet `Resolve-AzureTenantId`,
- im C#‑Service `IAzureApiIdentityService.TryResolveTenantIdAsync`,
- im `IdentityCoordinator`, wenn `EnableTenantDiscoveryFallback=true`.

---

## 4. Request‑Pipeline – ausführlich

### 4.1 Korrigierte Pipeline‑Zeichnung

Die Pipeline besteht aus festen Schritten. Ein Request durchläuft sie wie folgt:

```text
                        WorkerLoopAsync

                               |
                               v
                        +------+------+
                        |   Routing   |
                        |    Step     |
                        +------+------+
                               |
                               v
                        +------+------+
                        | Circuit     |
                        | BreakerStep |
                        +------+------+
                               |
             +-----------------+-----------------+
             |                                   |
             v                                   v
   +---------------------+             +--------------------+
   | BatchExecutionStep  |             |   ExecutionStep    |
   |  (Graph batching)   |             | (Single HTTP path) |
   +---------------------+             +--------------------+
             |                                   |
             | Batch-Item-Results                |
             | (Raw AzureApiResult)              |
             |                                   |
             |   für jeden Batch-Item:           |
             |   RequestContext.Result gesetzt   |
             +-----------------------------------+
                               |
                               v
                    +----------+-----------+
                    |   ResultMetricsStep  |
                    +----------+-----------+
                               |
                               v
                    +----------+-----------+
                    |   Deserialization    |
                    |        Step          |
                    +----------+-----------+
                               |
                               v
                    +----------+-----------+
                    |      PagingStep      |
                    |   (Auto-NextLink /   |
                    |    Child Enqueue)    |
                    +----------+-----------+
                               |
                               v
                    +----------+-----------+
                    |   FlatteningStep     |
                    | (value-Array         |
                    | optional flattening) |
                    +----------+-----------+
                               |
                               v
                        +------+------+
                        | PushResult  |
                        |  (Engine)   |
                        +-------------+
```

PushResult:
 - schreibt Result in ParentTracker (PendingCount, Completion, streaming)
 - setzt HasMoreInParent
 - schreibt Result ggf. in globale Result-Queue (wenn ParentTracker.SkipGlobalResultQueue == false)
 - aktualisiert globale Metriken (Total, Successful, Failed, Retries, Throttles, Errors, Latenz)


Wesentliche Punkte:

- Der **ExecutionStep** erzeugt **maximal einen** Roh‑Result für einen Request Attempt. Wenn ein Retry geplant wird, bleibt `context.Result=null`, und die Result‑Phase wird im aktuellen Pipeline‑Durchlauf nicht ausgeführt; der Retry‑Request durchläuft die Pipeline später erneut.
- Der **BatchExecutionStep** erzeugt **mehrere** Roh‑Resultate (pro Batch‑Item) und schickt sie einzeln durch die **Result‑Phase** (`ResultMetrics → Deserialization → Paging → Flattening`), wobei jedes finale Result via `PushResultFromPipeline` in ParentTracker + globale Queue geschrieben wird.
- Der **CircuitBreakerStep** kann die Pipeline frühzeitig abkürzen, indem er ein synthetisches Fehlerresult in `context.Result` setzt; die Result‑Phase (Metriken/Deserialization/Paging/Flattening) wird dann auf diesem Result ausgeführt.

### 4.2 RoutingStep

- Verantwortlich für:

  - `ApiType`: `"Graph"`, `"Arm"`, `"KeyVault"`, `"Storage"`.
  - `Scope`: z. B. `https://graph.microsoft.com/.default`.
  - `GraphVersion`: `"v1.0"` oder `"beta"` (nur bei Graph).
  - `IsGraph` / `IsArm`.
  - `PagingKind`: `GraphOData`, `ArmNextLink`, `KeyVaultNextLink`, `StorageContinuation`, `None`.
  - `ScopeKind`: `ApiResourceScope.Graph/Arm/KeyVault/Storage/Default`.

- Steuert damit auch, welchen Scope der `DefaultAzureApiHttpExecutor` für `IdentityCoordinator.GetTokenAsync` verwendet.

### 4.3 CircuitBreakerStep

- Fragt den `CircuitBreaker` für `(TenantId, ApiType)`:

  - Wenn `AllowRequest()` `false` liefert (`Open` und `OpenUntil` noch nicht erreicht):

    - es wird ein synthetisches `AzureApiResult` mit `Success=false`, `StatusCode=0` und einer Fehlernachricht erzeugt,
    - `context.Result` wird gesetzt,
    - die restliche Pipeline (Batch/Execution) wird nicht mehr aufgerufen.

  - Wenn `AllowRequest()` `true` liefert, läuft die Pipeline normal weiter.

- Die Breaker‑Metrik wird später in `ResultMetricsStep` nur von **echten HTTP‑Fehlern** beeinflusst (`StatusCode >= 400`, `Cancelled == false`). Synthetische Fehler (StatusCode=0) werden nicht direkt zum Öffnen des Breakers verwendet.

### 4.4 BatchExecutionStep

- Identifiziert batchfähige Graph‑Requests:

  - `Options.EnableGraphBatch == true`,
  - `RouteInfo.IsGraph == true`, `ApiType="Graph"`,
  - `Request.UseBatch == true`,
  - HTTP‑Methode in `{GET, POST, PUT, PATCH, DELETE}`.

- Nutzt `IAzureApiBatchBuilder` (`DefaultAzureApiBatchBuilder`), um passende Requests zu einem Batch zu gruppieren:

  - gleicher Tenant,
  - gleiche Priorität,
  - gleicher ApiType / Graph‑Version,
  - Micro‑Batch‑Fenster (`GraphMicroBatchWindowMs`): kurze Inaktivitätsphase, in der weitere passende Requests eingesammelt werden, bevor ein Batch abgeschlossen wird.

- Wenn der Batch nur ein Element enthält, wird `next()` aufgerufen → Single‑Execution via `ExecutionStep`.

- Wenn mehrere Requests in einem Batch landen:

  - `ExecuteBatchAsyncInternal` wird aufgerufen:

    - baut JSON‑Body `{ "requests": [...] }`,
    - ruft `HttpExecutor.SendBatchAsync(tenantId, scope, scopeKind, version, batchJson, httpToken)` auf,
    - wertet `responses[]` aus,
    - erstellt pro Item ein Roh‑`AzureApiResult` (Body=Raw‑JSON).

  - Für jedes Roh‑Result werden:

    - ein eigener `RequestContext` mit `Request`‑Metadaten (TenantId, Url, Optionen) und `Result` gesetzt,
    - anschließend die **Result‑Phase** ab Index 4 ausgeführt (`ResultMetricsStep`, `DeserializationStep`, `PagingStep`, `FlatteningStep`),
    - und das finale Result via `PushResultFromPipeline` in ParentTracker + globale Queue geschrieben.

### 4.5 ExecutionStep (Single‑Pfad)

- Führt einen einzelnen HTTP‑Attempt aus und entscheidet, ob ein Retry eingeplant wird:

  - ruft `AzureApiEngine.ExecuteSingleAttemptAsync(...)`:

    - `RoutingPolicy` bestimmt Scope/ScopeKind,
    - `IdentityCoordinator.GetTokenAsync` liefert Access Token,
    - `DefaultAzureApiHttpExecutor.SendAsync` sendet den Request,
    - bei Abbruch (`OperationCanceledException` durch EngineToken/HTTP‑Token) wird ein spezielles „Cancelled“‑Result erzeugt.

  - fängt Exceptions (`HttpRequestException`, `TaskCanceledException`, allgemeine Exceptions) ab:

    - bei transienten Exceptions wird davon ausgegangen, dass ein Retry möglich sein kann (entsprechend der Retry‑Policy),
    - es wird ein neutrales `AzureApiResult` mit `StatusCode=0` und Fehlertext erstellt.

  - ruft `AzureApiEngine.PlanSingleRetryIfNeededAsync(...)`:

    - prüft gegen `RetryDecisionService` (`AzureApiRetryPolicyConfig` + Request‑Overrides),
    - berechnet ggf. Delay (`RetryPolicy`) für Statuscode oder Exception,
    - plant Retries asynchron (Delay + neuer Request mit gleicher `RequestId` und erhöhtem `InternalAttempt`),
    - respektiert EngineStop/Dispose (`_stoppedFlag`, `_disposedFlag`).

- Ergebnis:

  - Wenn `isFinal` `false` ist:

    - wurde ein Retry eingeplant,
    - `context.Result` bleibt `null`,
    - die Result‑Phase (Metriken/Deserialization/Paging/Flattening) wird in diesem Durchlauf nicht ausgeführt.

  - Wenn `isFinal` `true` ist:

    - `context.Result` wird auf das finale Result gesetzt,
    - `next()` (Result‑Phase) wird ausgeführt.

### 4.6 ResultMetricsStep

- Bewertet das finale Result (pro Request) hinsichtlich:

  - CircuitBreaker: nur echte HTTP‑Fehler (`StatusCode >= 400`, nicht `Cancelled`).
  - AdaptiveScheduler: `OnSuccess` bei Erfolgen, `OnThrottle` im Retrypfad.
  - globale Zähler:

    - `Total`, `Successful`, `Failed`,
    - `Retries`, `Throttles`, `Errors`,
    - Latenz‑Buckets (`Under100Ms`, `Under500Ms`, `Under2s`, `Over2s`).

### 4.7 DeserializationStep

- Parst für jedes Result den Body, falls er ein nicht‑leerer JSON‑String ist:

  - Fehlerzusammenfassung:

    - für `Success == false` und `StatusCode >= 400`:

      - Light‑Variante: `code: message` mit komprimiertem Text (max. 120 Zeichen, Whitespace normalisiert),
      - Full‑Variante: volle Kombination `code: message`.

  - NextLink‑Extraktion:

    - `@odata.nextLink` (Graph),
    - `nextLink` (ARM/KeyVault),
    - zusätzliche Header‑basierte Continuation für StorageTables wird durch andere Teile des Codes gehandhabt.

  - Body‑Deserialisierung:

    - `ResultBodyType.Object` → `JsonHelper.FromJson` (`PSObject` / Arrays / primitive Typen),
    - `ResultBodyType.Json` → Body bleibt Raw‑JSON‑String.

- Result behält einen konsistenten „Analysezustand“ (NextLink, Error, Body) für den Paging‑ und Flattening‑Schritt.

### 4.8 PagingStep

- Führt Auto‑Paging aus, wenn:

  - effektiver Paging‑Modus (`AzureApiRequest.PagingMode ?? Options.PagingMode`) `Auto` ist,
  - `result.NextLink` gesetzt ist.

- Der Nachfolge‑Request erbt u. a.:

  - `TenantId`,
  - `UseBatch` des Ursprungsrequests (d. h. `-NoBatch` wird auch für Paging‑Folge‑Requests respektiert),
  - Header,
  - Retry‑Overrides,
  - Identity‑Overrides (`ServicePrincipalName`/`ClientId`),
  - PagingMode‑Override.

- Die Child‑Requests teilen sich dieselbe `ParentRequestId`, werden aber als eigene logische Requests (eigene `RequestId`) behandelt.

### 4.9 FlatteningStep

- Wendet value‑Flattening an:

  - nur im `Object`‑Body‑Modus,
  - nur wenn `ValueFlattening` (per Request oder global) `Flatten` ist.

- Wenn der Body ein `PSObject` mit einer `value`‑Property ist, deren Wert ein `object[]` ist, wird:

  - `result.Body = arr` gesetzt,
  - damit werden `value`‑Arrays direkt als Array präsentiert (Konvention vieler Graph‑Clients).

---

## 5. Retry, Throttling, CircuitBreaker & Cancellation

### 5.1 Retry‑Entscheidungen

- Werden von `RetryDecisionService` getroffen, der:

  - `AzureApiRetryPolicyConfig` (DefaultMaxAttempts, DefaultMinDelaySeconds, StatusCodeRules, DelayProvider) auswertet,
  - Request‑Overrides (`RetryCountOverride`, `RetryDelaySecondsOverride`, per‑Request `RetryPolicyConfig`) berücksichtigt,
  - zwischen Statuscode‑basierten und Exception‑basierten Retries unterscheidet.

- `AzureApiRetryPolicy` berechnet Delays unter Berücksichtigung von:

  - DelayProvider (wenn gesetzt),
  - `Retry-After`‑Header,
  - exponentiellem Backoff + Jitter,
  - minimalen Delays (Request‑Overrides, Rule‑MinDelay, globale Defaults).

### 5.2 Throttling & CircuitBreaker

- `AzureApiThrottlePolicy` beobachtet Delays und klassifiziert „starke Throttles“:

  - z. B. ≥ 5 Throttles mit Delay ≥ Schwelle innerhalb eines Zeitfensters,
  - erhöht die Fehlerzählung des CircuitBreakers und loggt Warnungen.

- Der CircuitBreaker reagiert ausschließlich auf:

  - echte HTTP‑Fehler (StatusCode ≥ 400),
  - starke Throttling‑Ereignisse (indirekt über `ThrottlePolicy` / `OnFailure`).

Synthetische „Fehler“ (StatusCode=0, z. B. CircuitBreaker‑OPEN‑Result oder Engine‑lokale Abbrüche) beeinflussen den Breaker nicht direkt.

### 5.3 Cancellation‑Strategie

- Die Engine verwendet einen zentralen `CancellationTokenSource _engineCts`:

  - `EngineToken = _engineCts.Token` markiert die Lebensdauer der Engine selbst.
  - `StopAsync` cancelt `_engineCts` und setzt `_stoppedFlag`.
  - `DisposeAsync` ruft `StopAsync` (falls nötig) und gibt Ressourcen frei.

- `StopAsync(timeout, ct)`:

  - markiert die Request‑Quelle als abgeschlossen (`PriorityRequestQueue.Complete()`),
  - cancelt `EngineToken`,
  - erstellt `_stopTimeoutCts` verknüpft mit `ct` und `timeout`,
  - wartet bis zur Timeout‑Grenze auf Worker (`Task.WhenAll(_workers).WaitAsync(_stopTimeoutCts.Token)`),
  - schließt anschließend verbleibende `ParentTracker` (`ForceComplete`) und leert den TokenStore.

- Engine‑interne Pfade:

  - Worker: `WorkerLoopAsync` läuft mit `EngineToken` und ggf. Timeout‑Token.
  - Scheduler: `EnterAsync`/`WaitToReadAsync` etc. mit `EngineToken`.
  - HTTP/Identity (`DefaultAzureApiHttpExecutor` + `IdentityCoordinator`):

    - bilden stets `LinkedToken(EngineToken, AufruferToken)` und verwenden diesen `effectiveCt`,
    - Tokens und HTTP‑Requests brechen beim EngineStop ab.

  - Retries:

    - `ScheduleSingleRetryAsync` / `EnqueueRetryAsChild`:

      - Delays laufen mit `LinkedToken(EngineToken, StopTimeoutToken)`,
      - nach Delay wird geprüft, ob `_stoppedFlag` oder `_disposedFlag` gesetzt sind; wenn ja, wird kein Retry mehr enqueued.

- Cmdlets:

  - `Stop-AzureApiEngine`:

    - hat einen eigenen CTS,
    - ruft `Engine.StopAsync(..., _cts.Token)` → Benutzer kann den Stopvorgang abbrechen.

  - `Register-AzureApiTenant`:

    - hat einen eigenen CTS,
    - MSAL‑Aufrufe (`AcquireAsync`) verwenden `_cts.Token`, Cmdlet‑Cancel bricht die Test‑Tokenakquise ab.

  - `Get-AzureApiServicePrincipal`:

    - hat einen eigenen CTS,
    - `ServicePrincipalCatalog.EnsureLoadedAsync(_cts.Token)` ist cancelbar.

  - `Invoke-AzureApiRequest`:

    - hat eigenen CTS (`_cts` im Cmdlet),
    - verknüpft Cmdlet‑Cancel mit dem Timeout‑Token (`TimeoutSeconds`),
    - ruft `handle.WaitForCompletionAsync(timeoutCts.Token)`; Cancel oder Timeout bricht synchronen Ablauf ab und erzeugt einen terminierenden Fehler (OperationTimeout).

---

## 6. `Add-AzureApiRequest` vs. `Invoke-AzureApiRequest`

### 6.1 `Add-AzureApiRequest` – asynchrone Engine‑Workflows

`Add-AzureApiRequest` enqueued einen **Root‑Request** und erlaubt zwei Ausgabeformen:

- **Id‑basiert** (Default):

  - ohne `-PassThru` wird nur die `ParentRequestId` (string) zurückgegeben,
  - Ergebnisse landen in der globalen Result‑Queue (`Get-AzureApiResult`).

- **Handle‑basiert**:

  - mit `-PassThru` wird ein `RequestHandle`‑Objekt zurückgegeben,
  - standardmäßig landen Ergebnisse **nur** im ParentTracker / Handle (keine globale Result‑Queue),
  - mit `-UseGlobalResults` werden Ergebnisse zusätzlich in die globale Result‑Queue geschrieben.

Weitere Eigenschaften:

- Graph‑Batching ist pro Request steuerbar (`-NoBatch` → `UseBatch=false`).
- Retry‑Overrides (`-RetryCount`, `-RetryDelaySeconds`) gelten im `DefaultConfig`‑ParameterSet für diesen Request.
- `-RetryPolicyConfig` erlaubt per‑Request PolicyConfig (`PolicyConfig`‑ParameterSet).
- `-PagingMode` (Auto/Manual) überschreibt den globalen Engine‑PagingModus.
- `-ResultBodyType` (Json / Object), `-ValueFlattening` (Flatten / NoFlatten), `-ServicePrincipalName`/`-ServicePrincipalClientId` wirken pro Request.

### 6.2 `Invoke-AzureApiRequest` – synchroner Single‑Request‑Pfad

`Invoke-AzureApiRequest` ist das „synchrone Pendant“ zur Kombination `Add-AzureApiRequest` + `Wait-AzureApiResult`:

- erstellt intern einen `AzureApiRequestOptions`‑Satz aus den Cmdletparametern,
- enqueued einen Root‑Request mittels `Engine.EnqueueRoot(opts, skipGlobalResultQueue: true, ct: _cts.Token)`:

  - Ergebnisse werden **nicht** in die globale Result‑Queue geschrieben,
  - sie werden ausschließlich über den zugehörigen `RequestHandle`/`ParentTracker` gesammelt.

- ruft anschließend synchron:

  ```csharp
  handle.WaitForCompletionAsync(timeoutCts.Token)
  ```

  und gibt alle zugehörigen `AzureApiResult`‑Instanzen direkt in den Cmdlet‑Output:

  - Root‑Result,
  - alle Paging‑Folge‑Requests (NextLinks),
  - alle Retries gemäß Retry‑Policy.

- `TimeoutSeconds` steuert den maximalen Zeitrahmen für den synchronen Ablauf:

  - bei Überschreitung oder Cmdlet‑Cancel wird eine `OperationCanceledException` abgefangen,
  - das Cmdlet wirft einen terminierenden Fehler mit Kategorie `OperationTimeout`.

Konsequenz:

- `Invoke-AzureApiRequest` beeinflusst **nicht** die globale Result‑Queue:

  - bestehende Workflows mit `Add-AzureApiRequest` + `Get-AzureApiResult` bleiben vollständig getrennt,
  - `Invoke-AzureApiRequest` eignet sich für klassische „Invoke‑RestMethod‑Stil“‑Skripte, die für einzelne Requests blockierend auf Ergebnisse warten möchten.

- Die zugrunde liegende Pipeline‑Logik ist identisch:

  - Routing, CircuitBreaker, Batching, Execution, ResultMetrics, Deserialization, Paging, Flattening,
  - sowie Identity‑Handling und Retry‑Policy gelten sowohl in asynchronen (`Add-*`) als auch synchronen (`Invoke-*`) Pfaden.

---

## 7. Öffentliche C#‑API & Identity‑Fassade

### 7.1 IAzureApiIdentityService

Um die Identity‑Funktionen der Engine bequem in anderen C#‑Projekten zu nutzen, gibt es eine Fassade:

- Tenant‑Auflösung (`TryResolveTenantIdAsync`, `ResolveTenant`),
- Service‑Principal‑Katalogabfragen:

  - `GetAllServicePrincipalsAsync`,
  - `GetServicePrincipalsForTenantAsync`,
  - `GetServicePrincipalsByClientIdAsync`,
  - `GetServicePrincipalsByDisplayNameAsync`,
  - `GetServicePrincipalsByDisplayNameLikeAsync`,
  - `GetServicePrincipalsByScopeKindAsync`.

```text
IAzureApiIdentityService identity = engine.CreateIdentityService();

TenantIdentityInfo ResolveTenant(string input):
    - nutzt TenantIdentityResolver.Resolve()
    - gibt Guid?, Domain?, Input zurück

Task<Guid?> TryResolveTenantIdAsync(string input, bool useAnonymousDiscovery, TimeSpan? timeout, CancellationToken ct):
    - GUID → direkt
    - Domain im Cache → Guid
    - sonst optional Discovery über TenantDiscoveryHelper
```

### 7.2 Typische Nutzung aus C#

```text
1. Engine erstellen:
   var options = AzureApiEngineOptions.ForProfile(AzureApiEngineProfile.Default);
   var msal    = new MultiTenantMsalProvider();
   var engine  = new AzureApiEngine(options, msal);

2. Identity-Fassade:
   var identity = engine.CreateIdentityService();

3. Tenant-Auflösung:
   Guid? tenantId = await identity.TryResolveTenantIdAsync("contoso.com");

4. Service Principals abfragen (wenn StorageTableConfig gesetzt):
   if (identity.HasServicePrincipalCatalog)
   {
       var all   = await identity.GetAllServicePrincipalsAsync();
       var graph = await identity.GetServicePrincipalsByScopeKindAsync(ApiResourceScope.Graph);
   }
```

---

## 8. Erweiterbarkeit & Testbarkeit

### 8.1 Austauschbare Komponenten

```text
- IAzureApiRoutingPolicy
- IAzureApiHttpExecutor
- IAzureApiRequestSource
- IAzureApiBatchBuilder
- IMultiTenantMsalProvider
- IAzureApiObserver
```

Diese Schnittstellen erlauben:

- andere Clouds / URL‑Schemen (RoutingPolicy),
- spezielle HTTP‑Umsetzungen (z. B. zusätzliche Signaturen, Proxy‑Regeln),
- alternative Queues (persistente Request‑Pipelines),
- angepasste Batching‑Strategien (inkl. Micro‑Batch‑Fenster),
- Fakes in Unit‑Tests (HTTP, Identity, Logging).

### 8.2 Typische Testszenarien

- Pipeline‑Fluss:

  - Single‑Requests,
  - Batching,
  - Paging (NextLinks) und dessen Deaktivierung,
  - Flattening.

- Retry‑Verhalten:

  - 429/5xx,
  - transient vs. non‑transient Exceptions,
  - DelayProvider‑Funktion.

- Throttling & CircuitBreaker:

  - starker Throttle → Breaker belastet,
  - schwacher Throttle → Breaker bleibt geschlossen.

- Identity‑Flows:

  - direkte TenantRegistrations (Secret/Certificate),
  - Storage‑Table‑basierte Service Principals,
  - Tenant‑Discovery‑Fallback.

- Mapping‑Konsistenz:

  - `Guid ↔ Domain`‑Mappings bei interaktiven Logins, Storage‑Table, Registrierungen.

- Cancellation:

  - EngineStop während laufender Requests/Retries,
  - Cmdlet‑Cancel bei `Register-AzureApiTenant` und `Get-AzureApiServicePrincipal`,
  - Abbruch von interaktiven Logins (`Connect-AzureApiEngine`) via Cmdlet‑Stop,
  - `Invoke-AzureApiRequest`‑Timeout/Cancel.

---

## 9. Zusammenfassung

Die AzureApiEngine ist um drei Achsen strukturiert:

1. **Pipeline & Execution**  
   priorisierte Request‑Queue, Worker, Routing, CircuitBreaker, Batching, Execution, Metriken, Deserialization, Paging, Flattening – mit klarer Trennung von HTTP‑Transport und Ergebnisverarbeitung und identischer Logik für `Add-*` und `Invoke-*`.

2. **Identity & Tokens**  
   Tenantauflösung (GUID/Domain/Name/URL), Token‑Caching, ServicePrincipal‑Katalog, MSAL‑Integration (Confidential + Public Clients), optionaler Tenant‑Discovery‑Fallback, konsistente Domain‑Mappings.

3. **Resilienz, Cancellation & Monitoring**  
   konfigurierbare Retry‑Policy, Throttling‑Bewertung, CircuitBreaker‑Logik, EngineToken‑basierte Cancellation, Cmdlet‑Cancel‑Integration und detailreiches Logging/Metriken über einen Observer.

Die Dokumentation in `docs/cheatsheet.md` ergänzt dies um konkrete PowerShell‑Workflows und Einzeiler auf Basis der aktuellen Cmdlet‑Oberfläche – einschließlich des synchronen `Invoke-AzureApiRequest`‑Cmdlets.