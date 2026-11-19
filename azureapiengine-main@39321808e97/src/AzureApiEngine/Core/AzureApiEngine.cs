using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Linq;
using System.Net.Http;
using System.Threading;
using System.Threading.Channels;
using System.Threading.Tasks;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Hochperformante Engine für parallele Azure-API-Requests
/// (Microsoft Graph / Azure Resource Manager / KeyVault / Storage).
/// </summary>
/// <remarks>
/// <para>
/// Die Engine ist zweiphasig aufgebaut:
/// </para>
/// <list type="number">
///   <item><description>
///     <b>Execution-Phase (HTTP)</b> - Routing, CircuitBreaker, Single- oder Batch-Ausführung
///     und Retry-Entscheidungen. Diese Phase erzeugt genau ein <see cref="AzureApiResult"/>
///     pro logischem Request, bei dem <see cref="AzureApiResult.Body"/> ein JSON-String
///     (oder <c>null</c>) ist.
///   </description></item>
///   <item><description>
///     <b>Result-Phase</b> - ResultMetrics, Deserialisierung, Paging und Value-Flattening.
///     Diese Phase ist komplett unabhängig davon, ob der HTTP-Teil als Einzelrequest oder
///     als Batch ausgeführt wurde. Sie sieht immer ein <see cref="AzureApiResult"/> mit
///     Raw-JSON im Body und wendet konsistent:
///     <see cref="ResultMetricsStep"/>, <see cref="DeserializationStep"/>,
///     <see cref="PagingStep"/> und <see cref="FlatteningStep"/> an, bevor
///     das Ergebnis via <see cref="PushResult"/> in ParentTracker + globale ResultQueue
///     gelangt.
///   </description></item>
/// </list>
/// <para>
/// Batching ist ausschließlich eine HTTP-Transportoptimierung. Sämtliche
/// Retry-Entscheidungen, Metriken, Paging- und Flattening-Logik werden
/// strikt pro Request getroffen.
/// </para>
/// </remarks>
public sealed class AzureApiEngine : IAsyncDisposable, IDisposable
{
    /// <summary>
    /// Konfiguration dieser Engine-Instanz.
    /// </summary>
    public AzureApiEngineOptions Options { get; }

    /// <summary>
    /// Multi-Tenant-MSAL-Provider für Token-Akquisitionen.
    /// </summary>
    public IMultiTenantMsalProvider Msal { get; }

    /// <summary>
    /// Optionaler Observer für Logging/Monitoring.
    /// </summary>
    public IAzureApiObserver? Observer { get; private set; }

    private readonly AzureApiRetryPolicy    _retryPolicy;
    private readonly AzureApiThrottlePolicy _throttlePolicy;
    private readonly RetryDecisionService   _retryDecision;

    private readonly TokenIsolationStore _tokenStore;

    /// <summary>
    /// Interner Zugriff auf den TokenStore (für Infrastruktur/Executor).
    /// </summary>
    internal TokenIsolationStore TokenStore => _tokenStore;

    private readonly AzureApiEngineInfrastructure _infra;

    private IAzureApiRoutingPolicy  RoutingPolicy  => _infra.RoutingPolicy;
    private IAzureApiHttpExecutor   HttpExecutor   => _infra.HttpExecutor;
    private IAzureApiRequestSource  RequestSource  => _infra.RequestSource;
    internal IAzureApiBatchBuilder  BatchBuilder   => _infra.BatchBuilder;

    private readonly Channel<AzureApiResult> _resultChannel;
    private readonly List<Task>              _workers;

    private readonly ConcurrentDictionary<string, ParentTracker>     _parents     = new();
    private readonly ConcurrentDictionary<string, CircuitBreaker>    _breakers    = new();
    private readonly ConcurrentDictionary<string, AdaptiveScheduler> _schedulers  = new();

    private long _totalRequests;
    private long _successfulRequests;
    private long _failedRequests;
    private long _totalRetries;
    private long _throttleCount;

    private long _errorCount;
    private long _latencyUnder100ms;
    private long _latencyUnder500ms;
    private long _latencyUnder2s;
    private long _latencyOver2s;

    private int _started;
    private int _stopped;
    private int _disposed;

    private readonly List<IRequestPipelineStep> _pipelineSteps = new();

    /// <summary>
    /// Interner <see cref="CancellationTokenSource"/> für Worker-Tasks und engine-bezogene
    /// Warteoperationen (Scheduler, Retry-Delays, Queue-Reads).
    /// Wird beim Stop/Dispose ausgelöst und dient als zentrale Lebensdauer der Engine.
    /// </summary>
    private readonly CancellationTokenSource _engineCts = new();

    /// <summary>
    /// <see cref="CancellationTokenSource"/>, die beim Stop mit dem gewünschten Timeout verknüpft wird
    /// und als Obergrenze für laufende Worker/HTTP-Aufrufe dient.
    /// </summary>
    private CancellationTokenSource? _stopTimeoutCts;

    /// <summary>
    /// Flag, ob <see cref="StopAsync"/> bereits aufgerufen wurde (0 = nein, 1 = ja).
    /// Wird in Retry-Helfern benutzt, um zu entscheiden, ob fehlgeschlagene
    /// Retries noch re-enqueued werden dürfen.
    /// </summary>
    private int _stoppedFlag => _stopped;

    /// <summary>
    /// Flag, ob <see cref="DisposeAsync"/> bereits ausgeführt wurde (0 = nein, 1 = ja).
    /// </summary>
    private int _disposedFlag => _disposed;

    /// <summary>
    /// Zentrales CancellationToken für die Engine-Lebensdauer.
    /// Alle internen Operationen (Worker, HTTP, Tokenakquise, Delays) müssen
    /// dieses Token direkt oder indirekt berücksichtigen.
    /// </summary>
    internal CancellationToken EngineToken => _engineCts.Token;

    // ---------------------------------------------------------------------
    // Identity-bezogene Felder
    // ---------------------------------------------------------------------

    /// <summary>
    /// Resolver für Tenant-Input (GUID, Domain, Tenantname).
    /// </summary>
    internal TenantIdentityResolver TenantResolver { get; }

    /// <summary>
    /// Cache für Zertifikate (Thumbprint → Zertifikat).
    /// </summary>
    internal CertificateCache CertificateCache { get; }

    /// <summary>
    /// Optionaler Service-Principal-Katalog aus Storage Table.
    /// </summary>
    internal ServicePrincipalCatalog? ServicePrincipalCatalog { get; }

    /// <summary>
    /// Koordiniert Tenantauflösung, ServicePrincipal-Auswahl und Tokenakquise.
    /// </summary>
    internal IdentityCoordinator IdentityCoordinator { get; }

    // ---------------------------------------------------------------------
    // Konstruktor
    // ---------------------------------------------------------------------

    /// <summary>
    /// Erstellt eine neue <see cref="AzureApiEngine"/>-Instanz mit den angegebenen Optionen und Komponenten.
    /// </summary>
    /// <param name="options">Konfigurationsoptionen für diese Engine-Instanz.</param>
    /// <param name="msalProvider">Multi-Tenant-MSAL-Provider zur Tokenakquise.</param>
    /// <param name="observer">Optionaler Observer für Logging/Monitoring.</param>
    /// <param name="handler">Optionaler HTTP-Handler für den internen HttpClient.</param>
    /// <param name="routing">Optionale Routing-Policy (ansonsten Default).</param>
    /// <param name="httpExecutor">Optionaler HTTP-Executor (ansonsten Default).</param>
    public AzureApiEngine(
        AzureApiEngineOptions    options,
        IMultiTenantMsalProvider msalProvider,
        IAzureApiObserver?       observer      = null,
        HttpMessageHandler?      handler       = null,
        IAzureApiRoutingPolicy?  routing       = null,
        IAzureApiHttpExecutor?   httpExecutor  = null)
    {
        Options  = options ?? throw new ArgumentNullException(nameof(options));
        Msal     = msalProvider ?? throw new ArgumentNullException(nameof(msalProvider));
        Observer = observer;

        Options.Validate();

        _tokenStore = new TokenIsolationStore(observer);

        if (Msal is MultiTenantMsalProvider mtp)
        {
            mtp.SetObserver(observer);
        }

        _retryPolicy = new AzureApiRetryPolicy(Options, Observer);

        _throttlePolicy = new AzureApiThrottlePolicy(
            Options,
            Observer,
            (tenantId, apiType) => GetBreaker(tenantId, apiType));

        _retryDecision = new RetryDecisionService(
            Options,
            _retryPolicy);

        // Identity-Schicht initialisieren
        TenantResolver   = new TenantIdentityResolver();
        CertificateCache = new CertificateCache();

        if (Options.StorageTableConfig is not null)
        {
            ServicePrincipalCatalog = new ServicePrincipalCatalog(
                Options.StorageTableConfig,
                TenantResolver,
                CertificateCache,
                Msal,
                Observer);
        }

        IdentityCoordinator = new IdentityCoordinator(
            this,
            TenantResolver,
            CertificateCache,
            ServicePrincipalCatalog,
            Msal,
            _tokenStore,
            Observer,
            Options.DefaultServicePrincipalName,
            Options.DefaultServicePrincipalClientId,
            Options.EnableTenantDiscoveryFallback);

        _infra = new AzureApiEngineInfrastructure(
            Options,
            this,
            handler,
            routing,
            httpExecutor,
            requestSource: null,
            batchBuilder: null);

        _resultChannel = Channel.CreateUnbounded<AzureApiResult>(new UnboundedChannelOptions
        {
            SingleWriter = false,
            SingleReader = false
        });

        _workers = new List<Task>(Options.Concurrency);

        InitializeDefaultPipeline();
    }

    // ---------------------------------------------------------------------
    // Observer-Management
    // ---------------------------------------------------------------------

    /// <summary>
    /// Hängt einen Observer an und aktualisiert den TokenStore- und MSAL-Provider-Observer.
    /// </summary>
    /// <param name="observer">Neuer Observer für Engine, TokenStore und MSAL-Provider.</param>
    public void AttachObserver(IAzureApiObserver observer)
    {
        Observer = observer ?? throw new ArgumentNullException(nameof(observer));
        _tokenStore.SetObserver(observer);

        if (Msal is MultiTenantMsalProvider mtp)
            mtp.SetObserver(observer);
    }

    /// <summary>
    /// Entfernt den aktuellen Observer von der Engine und vom MSAL-Provider.
    /// </summary>
    public void DetachObserver()
    {
        Observer = null;
        _tokenStore.SetObserver(null);

        if (Msal is MultiTenantMsalProvider mtp)
            mtp.SetObserver(null);
    }

    // ---------------------------------------------------------------------
    // Pipeline-Initialisierung
    // ---------------------------------------------------------------------

    /// <summary>
    /// Initialisiert die Pipeline (Routing, CircuitBreaker, Batch, Execution, Metrics, Deserialization, Paging, Flattening)
    /// oder verwendet eine benutzerdefinierte Pipeline aus <see cref="AzureApiEngineOptions.PipelineBuilder"/>.
    /// <para>
    /// Die Standardreihenfolge ist:
    /// </para>
    /// <code>
    /// 0: RoutingStep
    /// 1: CircuitBreakerStep
    /// 2: BatchExecutionStep
    /// 3: ExecutionStep (Single-HTTP oder kein HTTP im Batch-Kontext)
    /// 4: ResultMetricsStep
    /// 5: DeserializationStep
    /// 6: PagingStep
    /// 7: FlatteningStep
    /// </code>
    /// </summary>
    private void InitializeDefaultPipeline()
    {
        _pipelineSteps.Clear();

        if (Options.PipelineBuilder is not null)
        {
            var custom = Options.PipelineBuilder(this, RoutingPolicy, RequestSource);
            if (custom is null || custom.Count == 0)
                throw new InvalidOperationException(
                    "AzureApiEngineOptions.PipelineBuilder returned no steps. Provide at least one pipeline step.");

            _pipelineSteps.AddRange(custom);
        }
        else
        {
            _pipelineSteps.Add(new RoutingStep());
            _pipelineSteps.Add(new CircuitBreakerStep());
            _pipelineSteps.Add(new BatchExecutionStep(this, RequestSource));
            _pipelineSteps.Add(new ExecutionStep());
            _pipelineSteps.Add(new ResultMetricsStep(this));
            _pipelineSteps.Add(new DeserializationStep(this));
            _pipelineSteps.Add(new PagingStep(this));
            _pipelineSteps.Add(new FlatteningStep(this));
        }
    }

    // ---------------------------------------------------------------------
    // Start/Stop/Dispose
    // ---------------------------------------------------------------------

    /// <summary>
    /// Startet die Worker-Tasks. Darf pro Instanz nur einmal aufgerufen werden.
    /// </summary>
    /// <param name="ct">CancellationToken, mit dem der Startvorgang abgebrochen werden kann.</param>
    public async Task StartAsync(CancellationToken ct = default)
    {
        if (Interlocked.Exchange(ref _started, 1) != 0)
            throw new InvalidOperationException("AzureApiEngine has already been started.");

        Observer.Info(
            AzureApiLogEventKind.EngineLifecycle,
            $"Starting engine (Workers={Options.Concurrency}).",
            subSource: "AzureApiEngine");

        var engineToken = EngineToken;

        for (int i = 0; i < Options.Concurrency; i++)
        {
            int workerId = i;
            _workers.Add(Task.Run(() => WorkerLoopAsync(workerId, engineToken), engineToken));
        }

        await Task.CompletedTask;
    }

    /// <summary>
    /// Stoppt die Engine kooperativ: schließt die Request-Quelle, cancelt
    /// engine-bezogene Warteoperationen sofort und wartet bis zum angegebenen
    /// Timeout auf das Beenden der Worker. Der ResultChannel bleibt offen;
    /// Ergebnisse können weiterhin gelesen werden. Nach dem Stop werden alle
    /// offenen ParentTracker geschlossen und der TokenStore geleert.
    /// </summary>
    /// <param name="timeout">Maximale Wartezeit für das Stoppen aller Worker.</param>
    /// <param name="ct">CancellationToken für den Stopvorgang.</param>
    public async Task StopAsync(TimeSpan timeout, CancellationToken ct = default)
    {
        if (Interlocked.Exchange(ref _stopped, 1) != 0)
            return;

        Observer.Info(
            AzureApiLogEventKind.EngineLifecycle,
            $"Stopping engine (Timeout={timeout}).",
            subSource: "AzureApiEngine");

        if (RequestSource is PriorityRequestQueue pq)
            pq.Complete();

        // EngineToken signalisiert ab jetzt "Engine lebt nicht mehr".
        _engineCts.Cancel();

        _stopTimeoutCts?.Dispose();
        _stopTimeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        _stopTimeoutCts.CancelAfter(timeout);

        try
        {
            await Task.WhenAll(_workers).WaitAsync(_stopTimeoutCts.Token).ConfigureAwait(false);

            Observer.Info(
                AzureApiLogEventKind.EngineLifecycle,
                "Engine stop completed; all workers finished.",
                subSource: "AzureApiEngine");
        }
        catch (OperationCanceledException)
        {
            Observer.Warn(
                AzureApiLogEventKind.EngineLifecycle,
                "Engine stop timed out or was cancelled while waiting for workers.",
                subSource: "AzureApiEngine");

            try
            {
                await Task.WhenAll(_workers).ConfigureAwait(false);
            }
            catch
            {
            }
        }
        finally
        {
            _stopTimeoutCts?.Dispose();
            _stopTimeoutCts = null;
        }

        CloseRemainingParentTrackersAfterStop();
        _tokenStore.Clear();
    }

    /// <summary>
    /// Asynchrone Bereinigung: Stoppt die Engine (falls noch nicht geschehen) und gibt Ressourcen frei.
    /// </summary>
    public async ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
            return;

        Observer.Info(
            AzureApiLogEventKind.EngineLifecycle,
            "Disposing engine and releasing resources.",
            subSource: "AzureApiEngine");

        await StopAsync(TimeSpan.FromSeconds(60));

        _engineCts.Cancel();

        foreach (var sched in _schedulers.Values)
            sched.Dispose();
        _schedulers.Clear();

        _resultChannel.Writer.TryComplete();

        _engineCts.Dispose();

        ServicePrincipalCatalog?.Dispose();
        CertificateCache.Dispose();

        Observer.Info(
            AzureApiLogEventKind.EngineLifecycle,
            "Engine disposal completed.",
            subSource: "AzureApiEngine");
    }

    /// <summary>
    /// Synchrone Bereinigung, ruft intern <see cref="DisposeAsync"/> blockierend auf.
    /// </summary>
    public void Dispose()
        => DisposeAsync().AsTask().GetAwaiter().GetResult();

    // ---------------------------------------------------------------------
    // Retry-Policy / Decision Helpers
    // ---------------------------------------------------------------------

    /// <summary>
    /// Liefert die effektive Retry-Konfiguration für einen Request.
    /// </summary>
    /// <param name="request">Der aktuelle Request.</param>
    internal AzureApiRetryPolicyConfig GetEffectiveRetryConfig(AzureApiRequest request)
        => _retryDecision.GetEffectiveRetryConfig(request);

    /// <summary>
    /// Wrapper für <see cref="AzureApiRetryPolicy.GetMaxAttempts"/> für den Zugriff
    /// aus Pipeline-Schritten. Ermittelt die maximal zulässigen Versuche für einen
    /// logischen Request (inklusive Erstversuch).
    /// </summary>
    /// <param name="requestOverride">Per-Request Override (<see cref="AzureApiRequest.RetryCountOverride"/>).</param>
    /// <param name="config">Effektive Retry-Policy-Konfiguration.</param>
    internal int RetryPolicyGetMaxAttempts(int? requestOverride, AzureApiRetryPolicyConfig config)
        => _retryPolicy.GetMaxAttempts(requestOverride, config);

    /// <summary>
    /// Prüft für einen Request und Statuscode individuell, ob ein Retry eingeplant werden soll.
    /// </summary>
    /// <param name="request">Der aktuelle Request.</param>
    /// <param name="statusCode">HTTP-Statuscode des letzten Versuchs.</param>
    /// <param name="config">Effektive Retry-Policy-Konfiguration.</param>
    /// <returns>
    /// <c>true</c>, wenn ein weiterer Versuch für diesen Request zulässig und sinnvoll ist,
    /// andernfalls <c>false</c>.
    /// </returns>
    internal bool ShouldRetryForStatusCode(
        AzureApiRequest           request,
        int                       statusCode,
        AzureApiRetryPolicyConfig config)
        => _retryDecision.ShouldRetryForStatusCode(request, statusCode, config);

    /// <summary>
    /// Prüft für einen Request und Exception, ob ein weiterer Versuch zulässig und sinnvoll ist.
    /// </summary>
    internal bool ShouldRetryForException(
        AzureApiRequest           request,
        Exception                 exception,
        AzureApiRetryPolicyConfig config)
        => _retryDecision.ShouldRetryForException(request, exception, config);

    // ---------------------------------------------------------------------
    // Paging-Modus
    // ---------------------------------------------------------------------

    /// <summary>
    /// Ermittelt den effektiven Paging-Modus für einen Request basierend auf
    /// Request-Override und globaler Engine-Option.
    /// </summary>
    /// <param name="request">Der aktuelle Request.</param>
    /// <returns>Effektiver Paging-Modus (Auto oder Manual).</returns>
    internal PagingMode GetEffectivePagingMode(AzureApiRequest request)
    {
        if (request.PagingMode.HasValue)
            return request.PagingMode.Value;

        return Options.PagingMode;
    }

    // ---------------------------------------------------------------------
    // Parent-Tracker-Hilfsfunktionen
    // ---------------------------------------------------------------------

    /// <summary>
    /// Hilfsfunktion, um den SkipGlobalResultQueue-Status eines Parents zu ermitteln.
    /// </summary>
    /// <param name="parentRequestId">ParentRequestId der Request-Gruppe.</param>
    internal bool TryGetParentSkipGlobal(string parentRequestId)
        => _parents.TryGetValue(parentRequestId, out var tracker) && tracker.SkipGlobalResultQueue;

    /// <summary>
    /// Gibt an, wie viele logische Requests für eine ParentRequestId aktuell noch in Arbeit sind.
    /// </summary>
    /// <param name="parentRequestId">Die ParentRequestId.</param>
    internal int GetPendingCount(string parentRequestId)
        => _parents.TryGetValue(parentRequestId, out var tracker) ? tracker.PendingCount : 0;

    // ---------------------------------------------------------------------
    // Enqueue-API (Root/Child)
    // ---------------------------------------------------------------------

    /// <summary>
    /// Enqueued einen Root-Request in die Engine auf Basis von <see cref="AzureApiRequestOptions"/>
    /// und liefert ein <see cref="RequestHandle"/> für die ParentRequestId zurück.
    /// Ergebnisse werden in die globale Result-Queue geschrieben.
    /// </summary>
    /// <param name="options">Request-Optionen.</param>
    /// <param name="ct">CancellationToken für den Enqueue-Vorgang.</param>
    public RequestHandle EnqueueRoot(
        AzureApiRequestOptions options,
        CancellationToken      ct = default)
    {
        if (options is null) throw new ArgumentNullException(nameof(options));

        var request = AzureApiRequest.CreateRoot(options);

        EnqueueInternal(request, skipGlobalResultQueue: false, ct: ct);
        return new RequestHandle(request.ParentRequestId, this, skipGlobalResultQueue: false);
    }

    /// <summary>
    /// Komfortvariante: Enqueued einen Root-Request mit einzelnen Parametern.
    /// Ergebnisse werden in die globale Result-Queue geschrieben.
    /// </summary>
    public RequestHandle EnqueueRoot(
        string          tenantId,
        string          url,
        string          method              = "GET",
        object?         body                = null,
        bool            useBatch            = true,
        IReadOnlyDictionary<string, string>? headers              = null,
        int?            retryCountOverride  = null,
        int?            retryDelaySecondsOverride = null,
        PagingMode?     pagingModeOverride  = null,
        int             priority            = 0,
        CancellationToken ct                = default)
    {
        var opts = new AzureApiRequestOptions
        {
            TenantId                  = tenantId,
            Url                       = url,
            Method                    = method,
            Body                      = body,
            UseBatch                  = useBatch,
            Headers                   = headers ?? new Dictionary<string, string>(),
            RetryCountOverride        = retryCountOverride,
            RetryDelaySecondsOverride = retryDelaySecondsOverride,
            Priority                  = priority,
            PagingMode                = pagingModeOverride
        };

        return EnqueueRoot(opts, ct);
    }

    /// <summary>
    /// Erweiterte Variante, die steuert, ob Ergebnisse dieses Root-Requests in die globale
    /// Result-Queue geschrieben werden sollen. Wird intern von Cmdlets verwendet.
    /// </summary>
    /// <param name="options">Request-Optionen.</param>
    /// <param name="skipGlobalResultQueue">
    /// Wenn <c>true</c>, werden Ergebnisse für diesen Parent ausschließlich über den
    /// <see cref="ParentTracker"/> bereitgestellt (z.B. für <see cref="RequestHandle"/>-Workflows).
    /// </param>
    /// <param name="ct">CancellationToken für den Enqueue-Vorgang.</param>
    internal RequestHandle EnqueueRoot(
        AzureApiRequestOptions options,
        bool                   skipGlobalResultQueue,
        CancellationToken      ct)
    {
        if (options is null) throw new ArgumentNullException(nameof(options));

        var request = AzureApiRequest.CreateRoot(options);

        EnqueueInternal(request, skipGlobalResultQueue, ct);
        return new RequestHandle(request.ParentRequestId, this, skipGlobalResultQueue);
    }

    /// <summary>
    /// Enqueued einen Child-Request (z. B. Paging- oder Folgeoperationen)
    /// in die Engine. Der Child-Request wird derselben Request-Gruppe
    /// wie der ursprüngliche Root-Request zugeordnet (gleiche ParentRequestId).
    /// </summary>
    /// <param name="parentRequestId">ParentRequestId der Request-Gruppe.</param>
    /// <param name="options">Request-Optionen.</param>
    /// <param name="ct">CancellationToken für den Enqueue-Vorgang.</param>
    public void EnqueueChild(
        string                 parentRequestId,
        AzureApiRequestOptions options,
        CancellationToken      ct = default)
    {
        if (options is null) throw new ArgumentNullException(nameof(options));
        if (string.IsNullOrWhiteSpace(parentRequestId))
            throw new ArgumentException("ParentRequestId must not be null or empty.", nameof(parentRequestId));

        var request = AzureApiRequest.CreateChild(parentRequestId, options);

        bool skipGlobal = _parents.TryGetValue(parentRequestId, out var tracker)
            && tracker.SkipGlobalResultQueue;

        EnqueueInternal(request, skipGlobalResultQueue: skipGlobal, ct: ct);
    }

    /// <summary>
    /// Komfortvariante: Enqueued einen Child-Request mit einzelnen Parametern.
    /// </summary>
    public void EnqueueChild(
        string          parentRequestId,
        string          tenantId,
        string          url,
        string          method              = "GET",
        object?         body                = null,
        bool            useBatch            = true,
        int?            retryCountOverride  = null,
        int?            retryDelaySecondsOverride = null,
        PagingMode?     pagingModeOverride  = null,
        int             priority            = 0,
        CancellationToken ct                = default)
    {
        var opts = new AzureApiRequestOptions
        {
            TenantId                  = tenantId,
            Url                       = url,
            Method                    = method,
            Body                      = body,
            UseBatch                  = useBatch,
            RetryCountOverride        = retryCountOverride,
            RetryDelaySecondsOverride = retryDelaySecondsOverride,
            Priority                  = priority,
            PagingMode                = pagingModeOverride
        };

        EnqueueChild(parentRequestId, opts, ct);
    }

    /// <summary>
    /// Interne Hilfsmethode zum Enqueue eines Requests aus dem Paging-Kontext.
    /// </summary>
    /// <param name="request">Zu enqueuender Request.</param>
    /// <param name="skipGlobalResultQueue">Gibt an, ob die globale Result-Queue umgangen werden soll.</param>
    /// <param name="ct">CancellationToken für den Enqueue-Vorgang.</param>
    internal void EnqueueInternalForPaging(AzureApiRequest request, bool skipGlobalResultQueue, CancellationToken ct)
        => EnqueueInternal(request, skipGlobalResultQueue, ct);

    /// <summary>
    /// Interne Hilfsmethode zum Enqueue eines Requests in die Request-Quelle.
    /// Registriert pro Parent/RequestId genau einen logischen Request im ParentTracker.
    /// Retries für denselben logischen Request verwenden dieselbe RequestId und erhöhen
    /// den Pending-Zähler nicht erneut.
    /// </summary>
    /// <param name="request">Der zu enqueuende Request.</param>
    /// <param name="skipGlobalResultQueue">
    /// Wenn <c>true</c>, werden Ergebnisse dieses Parents nicht in die globale ResultQueue geschrieben.
    /// </param>
    /// <param name="ct">CancellationToken für den Enqueue-Vorgang.</param>
    private void EnqueueInternal(AzureApiRequest request, bool skipGlobalResultQueue, CancellationToken ct)
    {
        if (request is null)
            throw new ArgumentNullException(nameof(request));

        var tracker = _parents.GetOrAdd(
            request.ParentRequestId,
            id => new ParentTracker(id, skipGlobalResultQueue));

        tracker.RegisterRequest(request.RequestId);

        Observer.Trace(
            AzureApiLogEventKind.Diagnostic,
            $"Enqueued request (Parent={request.ParentRequestId}, Url={request.Url}, Method={request.Method}, Priority={request.Priority}, SkipGlobal={skipGlobalResultQueue}, Attempt={request.InternalAttempt}).",
            requestId: request.RequestId,
            subSource: "AzureApiEngine",
            tenantId: request.TenantId);

        if (RequestSource is PriorityRequestQueue pq)
        {
            pq.Enqueue(request, ct);
        }
        else
        {
            throw new InvalidOperationException("Current RequestSource does not support enqueue via AzureApiEngine.");
        }
    }

    // ---------------------------------------------------------------------
    // Result-Streaming API
    // ---------------------------------------------------------------------

    /// <summary>
    /// Liest alle verfügbaren Ergebnisse aus der globalen Result-Queue als
    /// asynchronen Stream.
    /// </summary>
    /// <param name="ct">CancellationToken für den Stream.</param>
    public IAsyncEnumerable<AzureApiResult> ReadResultsAsync(CancellationToken ct = default)
        => _resultChannel.Reader.ReadAllAsync(ct);

    /// <summary>
    /// Liest das nächste verfügbare Ergebnis aus der globalen Result-Queue, ohne zu blockieren.
    /// Gibt <c>null</c> zurück, wenn kein Ergebnis verfügbar ist.
    /// </summary>
    public AzureApiResult? TryReadNextResult()
        => _resultChannel.Reader.TryRead(out var item) ? item : null;

    /// <summary>
    /// Liefert einen asynchronen Stream aller Ergebnisse, die zu einer ParentRequestId gehören.
    /// </summary>
    /// <param name="parentRequestId">Die ParentRequestId der Request-Gruppe.</param>
    /// <param name="ct">CancellationToken für den Stream.</param>
    internal IAsyncEnumerable<AzureApiResult> ReadResultsForParentAsync(
        string parentRequestId,
        CancellationToken ct = default)
    {
        if (!_parents.TryGetValue(parentRequestId, out var tracker))
            return AsyncEnumerable.Empty<AzureApiResult>();

        return tracker.ResultsAsync;
    }

    /// <summary>
    /// Wartet, bis alle Requests zu einer ParentRequestId abgeschlossen sind,
    /// und liefert alle zugehörigen Ergebnisse.
    /// </summary>
    /// <param name="parentRequestId">Die ParentRequestId der Request-Gruppe.</param>
    /// <param name="ct">CancellationToken für den Wartevorgang.</param>
    internal Task<IReadOnlyList<AzureApiResult>> WaitForParentCompletionAsync(
        string parentRequestId,
        CancellationToken ct = default)
    {
        if (!_parents.TryGetValue(parentRequestId, out var tracker))
            return Task.FromResult((IReadOnlyList<AzureApiResult>)Array.Empty<AzureApiResult>());

        return tracker.Completion.WaitAsync(ct);
    }

    // ---------------------------------------------------------------------
    // Status / Monitoring
    // ---------------------------------------------------------------------

    /// <summary>
    /// Liefert eine Momentaufnahme des aktuellen Engine-Status.
    /// Der Detaillierungsgrad wird durch <see cref="AzureApiEngineOptions.DetailedStatus"/> bestimmt.
    /// </summary>
    public AzureApiEngineStatus GetStatus()
    {
        var breakers = new Dictionary<string, CircuitBreakerStatus>();

        double schedAvg = 0.0;
        double schedMin = 0.0;
        double schedMax = 0.0;

        if (Options.DetailedStatus)
        {
            foreach (var kv in _breakers)
            {
                var breaker = kv.Value;
                breakers[kv.Key] = new CircuitBreakerStatus(
                    breaker.State.ToString(),
                    breaker.FailureCount,
                    breaker.OpenUntil);
            }

            if (!_schedulers.IsEmpty)
            {
                double sum = 0.0;
                double min = double.MaxValue;
                double max = double.MinValue;
                int    n   = 0;

                foreach (var sched in _schedulers.Values)
                {
                    var d = sched.CurrentDelay;
                    sum += d;
                    n++;

                    if (d < min) min = d;
                    if (d > max) max = d;
                }

                if (n > 0)
                {
                    schedAvg = sum / n;
                    schedMin = min;
                    schedMax = max;
                }
            }
        }

        var status = new AzureApiEngineStatus
        {
            Queue = new QueueStatus
            {
                Depth          = RequestSource.Count,
                PendingResults = _resultChannel.Reader.Count
            },
            Requests = new RequestMetrics
            {
                Total      = Interlocked.Read(ref _totalRequests),
                Successful = Interlocked.Read(ref _successfulRequests),
                Failed     = Interlocked.Read(ref _failedRequests),
                Retries    = Interlocked.Read(ref _totalRetries),
                Throttles  = Interlocked.Read(ref _throttleCount),
                Errors     = Interlocked.Read(ref _errorCount)
            },
            Latency = new LatencyMetrics
            {
                Under100Ms = Interlocked.Read(ref _latencyUnder100ms),
                Under500Ms = Interlocked.Read(ref _latencyUnder500ms),
                Under2s    = Interlocked.Read(ref _latencyUnder2s),
                Over2s     = Interlocked.Read(ref _latencyOver2s)
            },
            Tokens = new TokenMetrics
            {
                EntryCount   = _tokenStore.EntryCount,
                CacheHits    = _tokenStore.GlobalCacheHits,
                Acquisitions = _tokenStore.GlobalAcquisitions
            },
            Schedulers = new SchedulerMetrics
            {
                AvgSeconds = schedAvg,
                MinSeconds = schedMin,
                MaxSeconds = schedMax
            },
            CircuitBreakers = breakers
        };

        return status;
    }

    // ---------------------------------------------------------------------
    // Single-Request-Ausführung (ein Attempt)
    // ---------------------------------------------------------------------

    /// <summary>
    /// Führt genau einen physikalischen HTTP-Versuch für einen Request aus
    /// und erzeugt ein <see cref="AzureApiResult"/> auf Roh-Ebene:
    /// <see cref="AzureApiResult.Body"/> ist ein JSON-String (oder <c>null</c>),
    /// <see cref="AzureApiResult.Error"/> ist initial <c>null</c> und wird erst im
    /// Deserialisierungsschritt befüllt.
    /// <para>
    /// Retry-Entscheidungen (Exception oder Statuscodes) werden <b>nicht</b> in
    /// dieser Methode getroffen; sie erfolgen in <see cref="ExecutionStep"/> über
    /// <see cref="PlanSingleRetryIfNeededAsync"/>.
    /// </para>
    /// </summary>
    /// <param name="request">Der aktuelle Request (logischer Request, mit InternalAttempt).</param>
    /// <param name="apiType">API-Typ (z.B. "Graph" oder "Arm").</param>
    /// <param name="scheduler">Per-Tenant-Scheduler.</param>
    /// <param name="engineToken">CancellationToken der Engine-Ebene.</param>
    /// <param name="httpToken">CancellationToken für HTTP-Aufrufe.</param>
    internal async Task<AzureApiResult> ExecuteSingleAttemptAsync(
        AzureApiRequest   request,
        string            apiType,
        AdaptiveScheduler scheduler,
        CancellationToken engineToken,
        CancellationToken httpToken)
    {
        var sw = System.Diagnostics.Stopwatch.StartNew();

        var route     = RoutingPolicy.Route(request.Url);
        var scope     = route.Scope;
        var scopeKind = route.ScopeKind;
        var breaker   = GetBreaker(request.TenantId, apiType);

        Observer.Trace(
            AzureApiLogEventKind.Diagnostic,
            $"Starting HTTP attempt (ApiType={apiType}, Scope={scope}, Attempt={request.InternalAttempt}).",
            requestId: request.RequestId,
            subSource: "AzureApiEngine",
            tenantId: request.TenantId);

        if (!breaker.AllowRequest())
        {
            return new AzureApiResult
            {
                ParentRequestId = request.ParentRequestId,
                RequestId       = request.RequestId,
                TenantId        = request.TenantId,
                Url             = request.Url,
                Method          = request.Method,
                Success         = false,
                StatusCode      = 0,
                Body            = null,
                Error           = $"Circuit breaker OPEN for [{request.TenantId}] / {apiType}",
                Duration        = sw.Elapsed,
                Headers         = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase),
                Cancelled       = false
            };
        }

        int     statusCode   = 0;
        bool    success      = false;
        string? error        = null;
        string? bodyString   = null;
        IReadOnlyDictionary<string, string> headers =
            new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        bool cancelled = false;

        try
        {
            Observer.Trace(
                AzureApiLogEventKind.Diagnostic,
                $"Executing HTTP attempt {request.InternalAttempt}.",
                requestId: request.RequestId,
                subSource: "AzureApiEngine",
                tenantId: request.TenantId);

            using var response = await HttpExecutor
                .SendAsync(request, apiType, scope, scopeKind, httpToken)
                .ConfigureAwait(false);

            headers    = BuildHeadersDictionary(response);
            bodyString = await response.Content.ReadAsStringAsync(engineToken).ConfigureAwait(false);
            statusCode = (int)response.StatusCode;
            success    = response.IsSuccessStatusCode;
            error      = null;

            Observer.Debug(
                AzureApiLogEventKind.Request,
                $"Received HTTP response (Status={statusCode}, Success={success}, Attempt={request.InternalAttempt}).",
                requestId: request.RequestId,
                subSource: "AzureApiEngine",
                tenantId: request.TenantId);
        }
        catch (OperationCanceledException) when (engineToken.IsCancellationRequested || httpToken.IsCancellationRequested)
        {
            success   = false;
            error     = null;
            headers   = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            cancelled = true;

            Observer.Debug(
                AzureApiLogEventKind.EngineLifecycle,
                "HTTP attempt cancelled (engine or HTTP cancellation).",
                requestId: request.RequestId,
                subSource: "AzureApiEngine",
                tenantId: request.TenantId);

            return new AzureApiResult
            {
                ParentRequestId = request.ParentRequestId,
                RequestId       = request.RequestId,
                TenantId        = request.TenantId,
                Url             = request.Url,
                Method          = request.Method,
                StatusCode      = 0,
                Success         = false,
                Body            = null,
                Error           = null,
                Duration        = sw.Elapsed,
                Headers         = headers,
                Cancelled       = true
            };
        }
        catch (Exception ex)
        {
            Observer.Error(
                "Single HTTP attempt failed.",
                ex,
                requestId: request.RequestId,
                subSource: "AzureApiEngine",
                tenantId: request.TenantId);

            throw;
        }

        Observer.Trace(
            AzureApiLogEventKind.Request,
            $"HTTP attempt completed (Status={statusCode}, Success={success}, Cancelled={cancelled}).",
            requestId: request.RequestId,
            subSource: "AzureApiEngine",
            tenantId: request.TenantId);

        return new AzureApiResult
        {
            ParentRequestId = request.ParentRequestId,
            RequestId       = request.RequestId,
            TenantId        = request.TenantId,
            Url             = request.Url,
            Method          = request.Method,
            StatusCode      = statusCode,
            Success         = success,
            Body            = bodyString,   // Raw-JSON
            Error           = error,
            Duration        = sw.Elapsed,
            Headers         = headers,
            Cancelled       = cancelled
        };
    }

    /// <summary>
    /// Bewertet das Ergebnis eines einzelnen HTTP-Versuchs im Single-Pfad und entscheidet,
    /// ob dieses Ergebnis final ist oder ein Retry eingeplant werden soll.
    /// </summary>
    /// <param name="request">Der logische Request.</param>
    /// <param name="result">Das Ergebnis des Versuchs.</param>
    /// <param name="exception">Optionale Exception, falls der Versuch eine Exception geworfen hat.</param>
    /// <param name="apiType">API-Typ (z.B. "Graph").</param>
    /// <param name="scheduler">Per-Tenant-Scheduler.</param>
    /// <param name="config">Effektive Retry-Policy-Konfiguration.</param>
    /// <param name="perRequestDelaySeconds">Optionaler Mindestdelay (Sekunden) für diesen Request.</param>
    /// <param name="engineToken">CancellationToken der Engine-Ebene.</param>
    /// <returns>
    /// <c>true</c>, wenn das Ergebnis final ist (kein Retry geplant);
    /// <c>false</c>, wenn ein Retry asynchron geplant wurde.
    /// </returns>
    internal async Task<bool> PlanSingleRetryIfNeededAsync(
        AzureApiRequest           request,
        AzureApiResult            result,
        Exception?                exception,
        string                    apiType,
        AdaptiveScheduler         scheduler,
        AzureApiRetryPolicyConfig config,
        int?                      perRequestDelaySeconds,
        CancellationToken         engineToken)
    {
        // Cancelled-Result ist immer final.
        if (result.Cancelled)
            return true;

        // Wenn Engine bereits gestoppt/entsorgt ist, keine neuen Retries mehr einplanen.
        if (_stoppedFlag == 1 || _disposedFlag == 1)
            return true;

        // Exception-Kontext
        if (exception is not null)
        {
            if (!ShouldRetryForException(request, exception, config))
                return true;

            var delay = _retryPolicy.GetRetryDelayForException(
                exception,
                request.InternalAttempt,
                perRequestDelaySeconds,
                config);

            await ScheduleSingleRetryAsync(
                    request,
                    apiType,
                    scheduler,
                    config,
                    delay,
                    engineToken)
                .ConfigureAwait(false);

            return false;
        }

        // Kein Exception-Kontext → Statuscode-basiert.
        if (result.Success)
            return true;

        if (!ShouldRetryForStatusCode(request, result.StatusCode, config))
        {
            // MaxAttempts erreicht oder Statuscode nicht retrybar.
            var maxAttemptsForThisRequest = _retryDecision.GetMaxAttemptsForRequest(request, config);
            if (request.InternalAttempt >= maxAttemptsForThisRequest && maxAttemptsForThisRequest > 1 &&
                string.IsNullOrEmpty(result.Error))
            {
                result.Error = $"All {maxAttemptsForThisRequest} retry attempts exhausted.";
            }

            return true;
        }

        var delayForStatus = _retryPolicy.GetRetryDelayForResponse(
            new HttpResponseMessage((System.Net.HttpStatusCode)result.StatusCode),
            request.InternalAttempt,
            perRequestDelaySeconds,
            config);

        await ScheduleSingleRetryAsync(
                request,
                apiType,
                scheduler,
                config,
                delayForStatus,
                engineToken)
            .ConfigureAwait(false);

        return false;
    }

    /// <summary>
    /// Plant einen Retry für einen einzelnen Request: nach einem Delay wird
    /// ein neuer <see cref="AzureApiRequest"/> mit gleicher RequestId und
    /// erhöhtem InternalAttempt in die Engine enqueued.
    /// </summary>
    private async Task ScheduleSingleRetryAsync(
        AzureApiRequest           request,
        string                    apiType,
        AdaptiveScheduler         scheduler,
        AzureApiRetryPolicyConfig config,
        TimeSpan                  delay,
        CancellationToken         engineToken)
    {
        var nextAttempt = request.InternalAttempt + 1;

        Interlocked.Increment(ref _throttleCount);
        Interlocked.Increment(ref _totalRetries);

        scheduler.OnThrottle();
        _throttlePolicy.EvaluateOnThrottle(request.TenantId, apiType, delay);

        Observer.Debug(
            AzureApiLogEventKind.Throttle,
            $"Scheduling single-request retry (ApiType={apiType}, NextAttempt={nextAttempt}, Delay={delay.TotalSeconds:F1}s).",
            requestId: request.RequestId,
            subSource: "AzureApiEngine",
            tenantId: request.TenantId);

        var combinedToken = _stopTimeoutCts is not null
            ? CancellationTokenSource.CreateLinkedTokenSource(engineToken, _stopTimeoutCts.Token).Token
            : engineToken;

        var applied = await _retryPolicy
            .ApplyDelayAsync(delay, request.TenantId, apiType, nextAttempt, Observer, combinedToken)
            .ConfigureAwait(false);

        if (!applied)
        {
            Observer.Debug(
                AzureApiLogEventKind.Throttle,
                "Retry delay cancelled; request will not be re-enqueued.",
                requestId: request.RequestId,
                subSource: "AzureApiEngine",
                tenantId: request.TenantId);
            return;
        }

        // Nach Delay prüfen, ob Engine inzwischen gestoppt/entsorgt wurde.
        if (_stoppedFlag == 1 || _disposedFlag == 1)
        {
            Observer.Debug(
                AzureApiLogEventKind.EngineLifecycle,
                "Engine stopped or disposed before retry could be re-enqueued.",
                requestId: request.RequestId,
                subSource: "AzureApiEngine",
                tenantId: request.TenantId);
            return;
        }

        var retryOpts = new AzureApiRequestOptions
        {
            TenantId                  = request.TenantId,
            Url                       = request.Url,
            Method                    = request.Method,
            Body                      = request.Body,
            UseBatch                  = request.UseBatch,
            Headers                   = request.Headers,
            RetryCountOverride        = request.RetryCountOverride,
            RetryDelaySecondsOverride = request.RetryDelaySecondsOverride,
            Priority                  = request.Priority,
            RetryPolicyConfig         = request.RetryPolicyConfig,
            ResultBodyType            = request.ResultBodyType,
            ServicePrincipalName      = request.ServicePrincipalName,
            ServicePrincipalClientId  = request.ServicePrincipalClientId,
            ValueFlattening           = request.ValueFlattening,
            PagingMode                = request.PagingMode,
            InternalAttempt           = nextAttempt,
            InternalRequestId         = request.RequestId
        };

        var retryRequest = AzureApiRequest.CreateChild(request.ParentRequestId, retryOpts);
        bool skipGlobal  = TryGetParentSkipGlobal(request.ParentRequestId);

        EnqueueInternal(retryRequest, skipGlobalResultQueue: skipGlobal, ct: default);

        Observer.Debug(
            AzureApiLogEventKind.Diagnostic,
            $"Retry request enqueued (Attempt={nextAttempt}, Url={retryRequest.Url}, ApiType={apiType}).",
            requestId: retryRequest.RequestId,
            subSource: "AzureApiEngine",
            tenantId: retryRequest.TenantId);
    }

    // ---------------------------------------------------------------------
    // Batch-Ausführung mit Retry-Integration
    // ---------------------------------------------------------------------

    /// <summary>
    /// Führt einen Graph-Batch für die übergebenen Requests aus und liefert die finalen Roh-Ergebnisse
    /// dieses Batch-Versuchs. Jeder Request im Batch erhält genau ein Roh-
    /// <see cref="AzureApiResult"/> (Body = JSON-String oder <c>null</c>) oder
    /// wird, falls retrybar, als neuer Request mit erhöhtem
    /// <see cref="AzureApiRequest.InternalAttempt"/> erneut in die Engine enqueued.
    /// <para>
    /// Diese Methode erzeugt ausschließlich Roh-Resultate (HTTP-Ebene) und trifft keine
    /// Entscheidungen zur Deserialisierung, Paging oder Flattening. Diese Schritte
    /// werden in der Result-Phase über die Pipeline (ResultMetrics, Deserialization,
    /// Paging, Flattening) ausgeführt.
    /// </para>
    /// <para>
    /// Wichtig: jeder Request im Batch wird individiuell bewertet. Batching ist nur
    /// eine HTTP-Optimierung; sämtliche Retry-Entscheidungen, Metriken und
    /// Folgeoperationen werden strikt pro Request getroffen.
    /// </para>
    /// </summary>
    internal async Task<IReadOnlyList<AzureApiResult>> ExecuteBatchAsyncInternal(
        List<AzureApiRequest> requests,
        AdaptiveScheduler     scheduler,
        CancellationToken     engineToken,
        CancellationToken     httpToken)
    {
        if (requests.Count == 0)
            return Array.Empty<AzureApiResult>();

        var first     = requests[0];
        var tenantId  = first.TenantId;
        var route     = RoutingPolicy.Route(first.Url);
        var apiType   = route.ApiType;
        var scope     = route.Scope;
        var scopeKind = route.ScopeKind;
        var breaker   = GetBreaker(tenantId, apiType);
        var version   = route.GraphVersion ?? "v1.0";

        Observer.Trace(
            AzureApiLogEventKind.Diagnostic,
            $"Starting Graph batch execution (ApiType={apiType}, Version={version}, RequestCount={requests.Count}).",
            subSource: "AzureApiEngine",
            tenantId: tenantId);

        // Batch-Body vorbereiten
        var items   = new List<object>(requests.Count);
        var map     = new Dictionary<string, AzureApiRequest>(requests.Count);
        int counter = 0;

        foreach (var req in requests)
        {
            var method = req.Method.ToUpperInvariant();

            counter++;
            var id  = counter.ToString();
            var uri = new Uri(req.Url);
            var rel = uri.PathAndQuery.TrimStart('/');

            if (route.IsGraph && route.GraphVersion is string gv)
            {
                var prefix = gv.TrimEnd('/') + "/";
                if (rel.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                    rel = rel[prefix.Length..];
            }

            var item = new Dictionary<string, object?>
            {
                ["id"]     = id,
                ["method"] = method,
                ["url"]    = rel
            };

            Dictionary<string, string>? batchHeaders = null;

            if (req.Headers is { Count: > 0 })
            {
                batchHeaders = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                foreach (var kv in req.Headers)
                {
                    if (kv.Key.Equals("Authorization", StringComparison.OrdinalIgnoreCase))
                        continue;
                    if (kv.Key.Equals("Content-Type", StringComparison.OrdinalIgnoreCase))
                        continue;

                    batchHeaders[kv.Key] = kv.Value;
                }
            }

            if (req.Body is not null)
            {
                item["body"] = req.Body;

                batchHeaders ??= new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

                if (!batchHeaders.ContainsKey("Content-Type"))
                    batchHeaders["Content-Type"] = "application/json";
            }

            if (batchHeaders is not null && batchHeaders.Count > 0)
                item["headers"] = batchHeaders;

            items.Add(item);
            map[id] = req;
        }

        var batchBody = new { requests = items };
        var batchJson = System.Text.Json.JsonSerializer.Serialize(batchBody);

        var rawResults = new List<AzureApiResult>(requests.Count);

        try
        {
            using var response = await HttpExecutor
                .SendBatchAsync(tenantId, scope, scopeKind, version, batchJson, httpToken)
                .ConfigureAwait(false);

            var statusCode = (int)response.StatusCode;
            var respJson   = await response.Content.ReadAsStringAsync(engineToken).ConfigureAwait(false);

            Observer.Debug(
                AzureApiLogEventKind.Request,
                $"Received batch HTTP response (Status={statusCode}, Success={response.IsSuccessStatusCode}).",
                subSource: "AzureApiEngine",
                tenantId: tenantId);

            // Fehlerhafter Batch (z.B. 429/500 auf Batch-Ebene)
            if (!response.IsSuccessStatusCode)
            {
                foreach (var req in map.Values)
                {
                    var effectiveConfig = GetEffectiveRetryConfig(req);

                    if (ShouldRetryForStatusCode(req, statusCode, effectiveConfig) &&
                        _stoppedFlag == 0 &&
                        _disposedFlag == 0)
                    {
                        // Retrybarer Fehler → neuen Request wie im Single-Pfad enqueuen
                        EnqueueRetryAsChild(req, apiType, scheduler, effectiveConfig, req.RetryDelaySecondsOverride, engineToken, statusCode);
                    }
                    else
                    {
                        // Nicht-retrybarer Fehler → finales Roh-Result
                        rawResults.Add(new AzureApiResult
                        {
                            ParentRequestId = req.ParentRequestId,
                            RequestId       = req.RequestId,
                            TenantId        = req.TenantId,
                            Url             = req.Url,
                            Method          = req.Method,
                            Success         = false,
                            StatusCode      = statusCode,
                            Body            = null,
                            Error           = $"Batch request failed with StatusCode={statusCode}.",
                            Headers         = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase),
                            Cancelled       = false
                        });
                    }
                }

                breaker.OnFailure();
                return rawResults;
            }

            // Erfolgreicher HTTP-Status für den Batch → Einzel-Item-Auswertung
            using var doc = System.Text.Json.JsonDocument.Parse(respJson);

            if (!doc.RootElement.TryGetProperty("responses", out var responsesEl) ||
                responsesEl.ValueKind != System.Text.Json.JsonValueKind.Array)
            {
                var finalErrorMsg = "Invalid batch response: missing 'responses'.";

                breaker.OnFailure();

                foreach (var req in map.Values)
                {
                    rawResults.Add(new AzureApiResult
                    {
                        ParentRequestId = req.ParentRequestId,
                        RequestId       = req.RequestId,
                        TenantId        = req.TenantId,
                        Url             = req.Url,
                        Method          = req.Method,
                        Success         = false,
                        StatusCode      = 0,
                        Body            = null,
                        Error           = finalErrorMsg,
                        Headers         = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase),
                        Cancelled       = false
                    });
                }

                Observer.Warn(
                    AzureApiLogEventKind.Diagnostic,
                    "Batch response is missing 'responses' array.",
                    subSource: "AzureApiEngine",
                    tenantId: tenantId);

                return rawResults;
            }

            foreach (var respItem in responsesEl.EnumerateArray())
            {
                var id     = respItem.GetProperty("id").GetString()!;
                var status = respItem.GetProperty("status").GetInt32();
                var req    = map[id];

                string bodyString = string.Empty;
                if (respItem.TryGetProperty("body", out var bodyEl))
                    bodyString = bodyEl.GetRawText();

                bool isSuccess = status is >= 200 and < 300;
                var effectiveConfigForItem = GetEffectiveRetryConfig(req);

                if (isSuccess)
                {
                    rawResults.Add(new AzureApiResult
                    {
                        ParentRequestId = req.ParentRequestId,
                        RequestId       = req.RequestId,
                        TenantId        = req.TenantId,
                        Url             = req.Url,
                        Method          = req.Method,
                        StatusCode      = status,
                        Success         = true,
                        Body            = bodyString,
                        Error           = null,
                        Headers         = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase),
                        Cancelled       = false
                    });
                }
                else
                {
                    var retryable = ShouldRetryForStatusCode(req, status, effectiveConfigForItem);

                    if (retryable && _stoppedFlag == 0 && _disposedFlag == 0)
                    {
                        // Retrybarer Fehler auf Item-Ebene → neuen Request enqueuen
                        EnqueueRetryAsChild(req, apiType, scheduler, effectiveConfigForItem, req.RetryDelaySecondsOverride, engineToken, status);
                    }
                    else
                    {
                        rawResults.Add(new AzureApiResult
                        {
                            ParentRequestId = req.ParentRequestId,
                            RequestId       = req.RequestId,
                            TenantId        = req.TenantId,
                            Url             = req.Url,
                            Method          = req.Method,
                            StatusCode      = status,
                            Success         = false,
                            Body            = bodyString,
                            Error           = null,
                            Headers         = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase),
                            Cancelled       = false
                        });
                    }
                }
            }

            var anyFail = rawResults.Exists(r => !r.Success);
            if (anyFail)
                breaker.OnFailure();
            else
                breaker.OnSuccess();

            Observer.Trace(
                AzureApiLogEventKind.Request,
                $"Batch execution completed (ResultCount={rawResults.Count}, AnyFailure={anyFail}).",
                subSource: "AzureApiEngine",
                tenantId: tenantId);

            return rawResults;
        }
        catch (OperationCanceledException) when (engineToken.IsCancellationRequested || httpToken.IsCancellationRequested)
        {
            foreach (var req in requests)
            {
                rawResults.Add(new AzureApiResult
                {
                    ParentRequestId = req.ParentRequestId,
                    RequestId       = req.RequestId,
                    TenantId        = req.TenantId,
                    Url             = req.Url,
                    Method          = req.Method,
                    Success         = false,
                    StatusCode      = 0,
                    Body            = null,
                    Error           = null,
                    Headers         = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase),
                    Cancelled       = true
                });
            }

            Observer.Debug(
                AzureApiLogEventKind.EngineLifecycle,
                "Batch execution cancelled; marking all batch results as cancelled.",
                subSource: "AzureApiEngine",
                tenantId: tenantId);

            return rawResults;
        }
        catch (Exception ex) when (AzureApiRetryPolicy.IsTransient(ex))
        {
            // Transiente Ausnahme auf Batch-Ebene → alle Items retrybar behandeln.
            // Auch hier gilt: jeder Request wird individuell als neuer Request mit
            // eigener Attempt-Zählung wieder enqueued.
            foreach (var req in requests)
            {
                var effectiveConfigForItem = GetEffectiveRetryConfig(req);
                if (_stoppedFlag == 0 && _disposedFlag == 0)
                {
                    EnqueueRetryAsChild(req, apiType, scheduler, effectiveConfigForItem, req.RetryDelaySecondsOverride, engineToken, statusCode: 0);
                }
            }

            Observer.Warn(
                AzureApiLogEventKind.Request,
                "Transient exception during batch execution; items re-enqueued as retryable requests.",
                subSource: "AzureApiEngine",
                tenantId: tenantId);

            // Hier kein finales Result zurückgeben; die Retries werden später Ergebnisse erzeugen.
            return Array.Empty<AzureApiResult>();
        }
        catch (Exception ex)
        {
            var finalErrorMsg = ex.Message;

            Observer.Error(
                "Batch execution failed.",
                ex,
                subSource: "AzureApiEngine",
                tenantId: tenantId);

            foreach (var req in requests)
            {
                rawResults.Add(new AzureApiResult
                {
                    ParentRequestId = req.ParentRequestId,
                    RequestId       = req.RequestId,
                    TenantId        = req.TenantId,
                    Url             = req.Url,
                    Method          = req.Method,
                    Success         = false,
                    StatusCode      = 0,
                    Body            = null,
                    Error           = finalErrorMsg,
                    Headers         = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase),
                    Cancelled       = false
                });
            }

            breaker.OnFailure();
            return rawResults;
        }
    }

    /// <summary>
    /// Hilfsmethode, um einen Retry für ein Batch-Item über die zentrale
    /// Single-Retry-Mechanik zu planen:
    /// es wird ein neuer <see cref="AzureApiRequest"/> mit gleicher
    /// <see cref="AzureApiRequest.RequestId"/> und erhöhtem
    /// <see cref="AzureApiRequest.InternalAttempt"/> erzeugt und in die Engine enqueued.
    /// </summary>
    /// <param name="request">Das ursprüngliche Batch-Item.</param>
    /// <param name="apiType">API-Typ (z.B. "Graph").</param>
    /// <param name="scheduler">Per-Tenant-Scheduler.</param>
    /// <param name="config">Effektive Retry-Policy-Konfiguration für diesen Request.</param>
    /// <param name="perRequestDelaySeconds">Optionaler Mindestdelay (Sekunden) für diesen Request.</param>
    /// <param name="engineToken">CancellationToken der Engine-Ebene.</param>
    /// <param name="statusCode">Statuscode des Batch-Items (für Logging/Throttle-Auswertung).</param>
    private void EnqueueRetryAsChild(
        AzureApiRequest           request,
        string                    apiType,
        AdaptiveScheduler         scheduler,
        AzureApiRetryPolicyConfig config,
        int?                      perRequestDelaySeconds,
        CancellationToken         engineToken,
        int                       statusCode)
    {
        var nextAttempt = request.InternalAttempt + 1;

        // Delay-Berechnung über die zentrale RetryPolicy
        var dummyResponse = statusCode > 0
            ? new HttpResponseMessage((System.Net.HttpStatusCode)statusCode)
            : null;

        TimeSpan delay = dummyResponse is not null
            ? _retryPolicy.GetRetryDelayForResponse(dummyResponse, request.InternalAttempt, perRequestDelaySeconds, config)
            : _retryPolicy.GetRetryDelayForException(
                new HttpRequestException("Transient batch error without explicit status code."),
                request.InternalAttempt,
                perRequestDelaySeconds,
                config);

        Interlocked.Increment(ref _throttleCount);
        Interlocked.Increment(ref _totalRetries);

        scheduler.OnThrottle();
        _throttlePolicy.EvaluateOnThrottle(request.TenantId, apiType, delay);

        Observer.Trace(
            AzureApiLogEventKind.Throttle,
            $"Scheduling batch-item retry (ApiType={apiType}, NextAttempt={nextAttempt}, Delay={delay.TotalSeconds:F1}s).",
            requestId: request.RequestId,
            subSource: "AzureApiEngine",
            tenantId: request.TenantId);

        var combinedToken = _stopTimeoutCts is not null
            ? CancellationTokenSource.CreateLinkedTokenSource(engineToken, _stopTimeoutCts.Token).Token
            : engineToken;

        _ = Task.Run(async () =>
        {
            try
            {
                var applied = await _retryPolicy
                    .ApplyDelayAsync(delay, request.TenantId, apiType, nextAttempt, Observer, combinedToken)
                    .ConfigureAwait(false);

                if (!applied)
                {
                    Observer.Debug(
                        AzureApiLogEventKind.Throttle,
                        "Retry delay cancelled for batch item; request will not be re-enqueued.",
                        requestId: request.RequestId,
                        subSource: "AzureApiEngine",
                        tenantId: request.TenantId);
                    return;
                }

                // Nach Delay erneut prüfen, ob Engine noch lebt.
                if (_stoppedFlag == 1 || _disposedFlag == 1)
                {
                    Observer.Debug(
                        AzureApiLogEventKind.EngineLifecycle,
                        "Engine stopped or disposed before batch-item retry could be re-enqueued.",
                        requestId: request.RequestId,
                        subSource: "AzureApiEngine",
                        tenantId: request.TenantId);
                    return;
                }

                var retryOpts = new AzureApiRequestOptions
                {
                    TenantId                  = request.TenantId,
                    Url                       = request.Url,
                    Method                    = request.Method,
                    Body                      = request.Body,
                    UseBatch                  = request.UseBatch,
                    Headers                   = request.Headers,
                    RetryCountOverride        = request.RetryCountOverride,
                    RetryDelaySecondsOverride = request.RetryDelaySecondsOverride,
                    Priority                  = request.Priority,
                    RetryPolicyConfig         = request.RetryPolicyConfig,
                    ResultBodyType            = request.ResultBodyType,
                    ServicePrincipalName      = request.ServicePrincipalName,
                    ServicePrincipalClientId  = request.ServicePrincipalClientId,
                    ValueFlattening           = request.ValueFlattening,
                    PagingMode                = request.PagingMode,
                    InternalAttempt           = nextAttempt,
                    InternalRequestId         = request.RequestId
                };

                var retryRequest = AzureApiRequest.CreateChild(request.ParentRequestId, retryOpts);
                bool skipGlobal  = TryGetParentSkipGlobal(request.ParentRequestId);
                EnqueueInternal(retryRequest, skipGlobalResultQueue: skipGlobal, ct: default);

                Observer.Debug(
                    AzureApiLogEventKind.Diagnostic,
                    $"Batch-item retry enqueued (OriginalRequestId={request.RequestId}, Url={retryRequest.Url}, ApiType={apiType}, Attempt={nextAttempt}/{_retryDecision.GetMaxAttemptsForRequest(request, config)}).",
                    requestId: retryRequest.RequestId,
                    subSource: "AzureApiEngine",
                    tenantId: retryRequest.TenantId);
            }
            catch (OperationCanceledException)
            {
                Observer.Debug(
                    AzureApiLogEventKind.EngineLifecycle,
                    "Batch-item retry cancelled before re-enqueue.",
                    requestId: request.RequestId,
                    subSource: "AzureApiEngine",
                    tenantId: request.TenantId);
            }
            catch (Exception ex)
            {
                Observer.Error(
                    "Unexpected exception during delayed batch-item retry re-enqueue.",
                    ex,
                    requestId: request.RequestId,
                    subSource: "AzureApiEngine",
                    tenantId: request.TenantId);
            }
        }, combinedToken);
    }

    // ---------------------------------------------------------------------
    // Worker-Loop & Pipeline-Ausführung
    // ---------------------------------------------------------------------

    /// <summary>
    /// Haupt-Worker-Loop: liest Requests aus der Request-Quelle und verarbeitet sie durch die Pipeline.
    /// Berücksichtigt dabei Prioritäten (bei Nutzung von <see cref="PriorityRequestQueue"/>).
    /// </summary>
    /// <param name="workerId">Id des Worker-Threads.</param>
    /// <param name="ct">CancellationToken der Engine-Ebene.</param>
    private async Task WorkerLoopAsync(int workerId, CancellationToken ct)
    {
        var subSource = $"Worker-{workerId}";

        Observer.Debug(
            AzureApiLogEventKind.EngineLifecycle,
            $"Worker started (WorkerId={workerId}).",
            subSource: subSource);

        try
        {
            while (await RequestSource.WaitToReadAsync(ct).ConfigureAwait(false))
            {
                if (!RequestSource.TryDequeue(out var request))
                    continue;

                Observer.Trace(
                    AzureApiLogEventKind.Diagnostic,
                    $"Dequeued request (Parent={request.ParentRequestId}, Url={request.Url}, Method={request.Method}, Priority={request.Priority}).",
                    requestId: request.RequestId,
                    subSource: subSource,
                    tenantId: request.TenantId);

                var scheduler = GetScheduler(request.TenantId);
                var entered   = false;

                try
                {
                    entered = await scheduler.EnterAsync(ct).ConfigureAwait(false);
                    if (!entered)
                    {
                        Observer.Debug(
                            AzureApiLogEventKind.Diagnostic,
                            "Scheduler denied execution for this request.",
                            requestId: request.RequestId,
                            subSource: subSource,
                            tenantId: request.TenantId);
                        continue;
                    }

                    var route   = RoutingPolicy.Route(request.Url);
                    var breaker = GetBreaker(request.TenantId, route.ApiType);

                    Observer.Trace(
                        AzureApiLogEventKind.Routing,
                        $"Routing applied (ApiType={route.ApiType}, ScopeKind={route.ScopeKind}, IsGraph={route.IsGraph}, IsArm={route.IsArm}).",
                        requestId: request.RequestId,
                        subSource: subSource,
                        tenantId: request.TenantId);

                    var httpToken = _stopTimeoutCts is not null
                        ? CancellationTokenSource.CreateLinkedTokenSource(ct, _stopTimeoutCts.Token).Token
                        : ct;

                    var context = new RequestContext
                    {
                        Request               = request,
                        Engine                = this,
                        Observer              = Observer,
                        Scheduler             = scheduler,
                        Breaker               = breaker,
                        Routing               = RoutingPolicy,
                        CancellationToken     = ct,
                        HttpCancellationToken = httpToken,
                        RouteInfo             = route
                    };

                    await ExecutePipelineAsync(context).ConfigureAwait(false);

                    Observer.Trace(
                        AzureApiLogEventKind.Diagnostic,
                        $"Pipeline execution completed (ResultCount={(context.Result is null ? 0 : 1)}).",
                        requestId: request.RequestId,
                        subSource: subSource,
                        tenantId: request.TenantId);

                    if (context.Result is not null)
                    {
                        PushResult(context.Result);
                    }
                }
                finally
                {
                    if (entered)
                        scheduler.Exit();
                }
            }
        }
        catch (OperationCanceledException)
        {
            Observer.Debug(
                AzureApiLogEventKind.EngineLifecycle,
                $"Worker cancelled (WorkerId={workerId}).",
                subSource: subSource);
        }
        catch (Exception ex)
        {
            Observer.Error(
                $"Worker failed (WorkerId={workerId}).",
                ex,
                subSource: subSource);
        }

        Observer.Debug(
            AzureApiLogEventKind.EngineLifecycle,
            $"Worker exiting (WorkerId={workerId}).",
            subSource: subSource);
    }

    /// <summary>
    /// Führt die konfigurierte Pipeline für den angegebenen Kontext aus.
    /// </summary>
    /// <param name="context">Der aktuelle Request-Kontext.</param>
    private Task ExecutePipelineAsync(RequestContext context)
    {
        if (_pipelineSteps.Count == 0)
        {
            InitializeDefaultPipeline();

            Observer.Trace(
                AzureApiLogEventKind.EngineLifecycle,
                "Pipeline steps were empty; default pipeline initialized.",
                requestId: context.Request.RequestId,
                subSource: "AzureApiEngine",
                tenantId: context.Request.TenantId);
        }

        Task Invoke(int index)
        {
            if (index >= _pipelineSteps.Count)
                return Task.CompletedTask;

            var step = _pipelineSteps[index];
            return step.InvokeAsync(context, () => Invoke(index + 1));
        }

        return Invoke(0);
    }

    /// <summary>
    /// Führt nur die Result-Phase der Pipeline für einen gegebenen Kontext aus:
    /// <see cref="ResultMetricsStep"/>, <see cref="DeserializationStep"/>,
    /// <see cref="PagingStep"/> und <see cref="FlatteningStep"/>.
    /// <para>
    /// Diese Methode wird insbesondere vom <see cref="BatchExecutionStep"/> verwendet,
    /// um Batch-Item-Resultate durch dieselbe Result-Phase zu schicken wie
    /// Single-Requests, ohne den HTTP-Teil erneut auszuführen.
    /// </para>
    /// </summary>
    /// <param name="context">Request-Kontext mit gesetztem <see cref="RequestContext.Result"/>.</param>
    /// <param name="startIndex">
    /// Startindex in der internen Pipeline. In der Standardpipeline ist dies 4
    /// (ResultMetricsStep).
    /// </param>
    internal Task ExecuteResultPipelineAsync(RequestContext context, int startIndex = 4)
    {
        if (_pipelineSteps.Count == 0)
        {
            InitializeDefaultPipeline();

            Observer.Trace(
                AzureApiLogEventKind.EngineLifecycle,
                "Result pipeline initialized because PipelineSteps were empty.",
                requestId: context.Request.RequestId,
                subSource: "AzureApiEngine",
                tenantId: context.Request.TenantId);
        }

        var effectiveStart = Math.Max(0, startIndex);

        Task Invoke(int index)
        {
            if (index >= _pipelineSteps.Count)
                return Task.CompletedTask;

            var step = _pipelineSteps[index];
            return step.InvokeAsync(context, () => Invoke(index + 1));
        }

        return Invoke(effectiveStart);
    }

    /// <summary>
    /// Wird von Pipeline-Schritten verwendet, um ein bereits durch die Result-Phase
    /// verarbeitetes <see cref="AzureApiResult"/> in ParentTracker, Metriken und
    /// globale ResultQueue zu schreiben.
    /// </summary>
    /// <param name="result">Finales Ergebnis des Requests.</param>
    internal void PushResultFromPipeline(AzureApiResult result)
        => PushResult(result);

    // ---------------------------------------------------------------------
    // CircuitBreaker, Scheduler
    // ---------------------------------------------------------------------

    /// <summary>
    /// Erzeugt oder liefert einen CircuitBreaker für Tenant + API-Typ.
    /// </summary>
    /// <param name="tenantId">Tenant-Id.</param>
    /// <param name="apiType">API-Typ (z.B. Graph oder Arm).</param>
    private CircuitBreaker GetBreaker(string tenantId, string apiType)
    {
        var key = $"{tenantId}::{apiType}";
        return _breakers.GetOrAdd(key, _ => new CircuitBreaker(key, Observer));
    }

    /// <summary>
    /// Liefert den per-Tenant-Scheduler (<see cref="AdaptiveScheduler"/>). Falls noch keiner existiert, wird einer erstellt.
    /// </summary>
    /// <param name="tenantId">Der Tenant, für den der Scheduler benötigt wird.</param>
    private AdaptiveScheduler GetScheduler(string tenantId)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(tenantId);
        return _schedulers.GetOrAdd(tenantId, _ => new AdaptiveScheduler(Options.Concurrency));
    }

    // ---------------------------------------------------------------------
    // Result-Metriken, PushResult, Cleanup / Header / Token / Identity
    // ---------------------------------------------------------------------

    /// <summary>
    /// Wendet Ergebnis-Metriken (Breaker/Scheduler) auf ein Result an.
    /// Der CircuitBreaker reagiert dabei ausschließlich auf HTTP-Fehlercodes,
    /// nicht auf synthetische oder rein lokale Fehler.
    /// </summary>
    /// <param name="result">Das Ergebnis, dessen Metriken angewendet werden.</param>
    /// <param name="breaker">CircuitBreaker für Tenant+API-Typ.</param>
    /// <param name="scheduler">Per-Tenant Scheduler.</param>
    internal void ApplyResultMetricsInternal(
        AzureApiResult    result,
        CircuitBreaker    breaker,
        AdaptiveScheduler scheduler)
    {
        // Cancelled-Results sollen den CircuitBreaker/Scheduler nicht beeinflussen.
        // Abbrüche sind hier typischerweise eine bewusste Benutzer-/Engine-Entscheidung
        // (z.B. Stop/Timeout) und keine echte Fehler-/Throttling-Situation.
        if (result.Cancelled)
            return;

        if (result.Success)
        {
            breaker.OnSuccess();
            scheduler.OnSuccess();
        }
        else
        {
            // CircuitBreaker nur auf echte HTTP-Fehler reagieren lassen.
            // Synthetische Ergebnisse (StatusCode=0) sollen den Breaker nicht öffnen.
            if (result.StatusCode >= 400)
            {
                breaker.OnFailure();
            }
        }
    }

    /// <summary>
    /// Klassifiziert und zählt ein Ergebnis in den globalen Metriken.
    /// </summary>
    /// <param name="result">Das Ergebnis, das klassifiziert werden soll.</param>
    private void ClassifyAndCountResult(AzureApiResult result)
    {
        Interlocked.Increment(ref _totalRequests);

        if (result.Success)
            Interlocked.Increment(ref _successfulRequests);
        else
        {
            Interlocked.Increment(ref _failedRequests);
            Interlocked.Increment(ref _errorCount);
        }

        var ms = result.Duration.TotalMilliseconds;

        if (ms < 100)
            Interlocked.Increment(ref _latencyUnder100ms);
        else if (ms < 500)
            Interlocked.Increment(ref _latencyUnder500ms);
        else if (ms < 2000)
            Interlocked.Increment(ref _latencyUnder2s);
        else
            Interlocked.Increment(ref _latencyOver2s);
    }

    /// <summary>
    /// Schreibt ein Ergebnis in den ParentTracker, aktualisiert Zähler
    /// und schreibt es ggf. in die globale Result-Queue.
    /// </summary>
    /// <param name="result">Das zu pushende Ergebnis.</param>
    private void PushResult(AzureApiResult result)
    {
        int  pendingAfter = 0;
        bool skipGlobal   = false;

        if (_parents.TryGetValue(result.ParentRequestId, out var tracker))
        {
            pendingAfter = tracker.AddResult(result);
            skipGlobal   = tracker.SkipGlobalResultQueue;

            if (pendingAfter == 0)
            {
                _parents.TryRemove(result.ParentRequestId, out _);
            }
        }

        result.HasMoreInParent = pendingAfter > 0;

        if (!skipGlobal)
        {
            _resultChannel.Writer.TryWrite(result);
        }

        ClassifyAndCountResult(result);

        Observer.Trace(
            AzureApiLogEventKind.Request,
            $"Result pushed (Status={result.StatusCode}, Method={result.Method}, Url={result.Url}, Parent={result.ParentRequestId}, Cancelled={result.Cancelled}).",
            requestId: result.RequestId,
            subSource: "AzureApiEngine",
            tenantId: result.TenantId);
    }

    // ---------------------------------------------------------------------
    // ParentTracker nach Stop schließen
    // ---------------------------------------------------------------------

    /// <summary>
    /// Schliesst alle ParentTracker, die nach einem Engine-Stop noch Pending-Requests haben.
    /// Diese Requests können nicht mehr fertig werden; vorhandene Ergebnisse werden als
    /// Cancelled markiert, es werden keine neuen Ergebnisse erzeugt.
    /// </summary>
    private void CloseRemainingParentTrackersAfterStop()
    {
        foreach (var kv in _parents)
        {
            var parentId = kv.Key;
            var tracker  = kv.Value;

            if (tracker.PendingCount == 0)
                continue;

            tracker.ForceComplete();
            _parents.TryRemove(parentId, out _);

            Observer.Debug(
                AzureApiLogEventKind.EngineLifecycle,
                $"Parent tracker force-completed after engine stop (ParentRequestId={parentId}); pending requests will not complete.",
                subSource: "AzureApiEngine");
        }
    }

    // ---------------------------------------------------------------------
    // Header-Hilfsfunktion
    // ---------------------------------------------------------------------

    /// <summary>
    /// Baut aus den allgemeinen HTTP-Headern und den Content-Headern
    /// einer <see cref="HttpResponseMessage"/> ein Dictionary
    /// (case-insensitive), das im <see cref="AzureApiResult.Headers"/>
    /// abgelegt werden kann.
    /// </summary>
    /// <param name="response">Die HTTP-Antwort, deren Header extrahiert werden sollen.</param>
    private static IReadOnlyDictionary<string, string> BuildHeadersDictionary(HttpResponseMessage response)
    {
        var dict = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        foreach (var h in response.Headers)
            dict[h.Key] = string.Join(",", h.Value);

        if (response.Content is not null)
        {
            foreach (var h in response.Content.Headers)
                dict[h.Key] = string.Join(",", h.Value);
        }

        return dict;
    }

    // ---------------------------------------------------------------------
    // TokenStore-Hilfsfunktionen
    // ---------------------------------------------------------------------

    /// <summary>
    /// Setzt explizit ein Token für eine Tenant+Scope-Kombination in den Cache.
    /// Wird z.B. von <c>Connect-AzureApiEngine</c> nach einem interaktiven Login genutzt.
    /// </summary>
    /// <param name="tenantId">TenantId, für die das Token gilt.</param>
    /// <param name="scope">
    /// Scope/Resource, z. B. <c>https://graph.microsoft.com/.default</c>
    /// oder ein benutzerbezogener Scope wie <c>User.Read</c>.
    /// </param>
    /// <param name="entry">Der zu setzende Tokeneintrag.</param>
    public void SetTokenForTenantAndScope(string tenantId, string scope, TokenEntry entry)
        => _tokenStore.SetToken(tenantId, scope, entry);

    // ---------------------------------------------------------------------
    // Identity-Fassade
    // ---------------------------------------------------------------------

    /// <summary>
    /// Erstellt eine API-orientierte Identity-Fassade für diese Engine,
    /// mit der andere C#-Projekte Tenants auflösen und den optionalen
    /// Service-Principal-Katalog abfragen können.
    /// </summary>
    /// <returns>
    /// Eine neue <see cref="IAzureApiIdentityService"/>-Instanz, die auf
    /// dieser Engine basiert.
    /// </returns>
    public IAzureApiIdentityService CreateIdentityService()
        => new AzureApiIdentityService(this);
}