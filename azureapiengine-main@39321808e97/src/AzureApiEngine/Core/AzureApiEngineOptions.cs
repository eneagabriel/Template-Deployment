using System;

namespace AzureApiEngine;

/// <summary>
/// Vordefinierte Profile für typische Szenarien der <see cref="AzureApiEngine"/>.
/// </summary>
public enum AzureApiEngineProfile
{
    /// <summary>
    /// Standardprofil für allgemeine Workloads (ausgewogener Mix aus Durchsatz und Latenz).
    /// </summary>
    Default,

    /// <summary>
    /// Profil für hohe Durchsatzanforderungen (viele parallele Requests, weniger Fokus auf Latenz).
    /// </summary>
    HighThroughput,

    /// <summary>
    /// Profil für latenzkritische Szenarien (schnelle Antworten, geringere Parallelität).
    /// </summary>
    LowLatency
}

/// <summary>
/// Globale Standard-Ausgabeform des Response-Bodys im <see cref="AzureApiResult"/>.
/// </summary>
public enum AzureApiResultBodyType
{
    /// <summary>
    /// Response-Bodies werden als JSON-String (Raw) im <see cref="AzureApiResult.Body"/> geliefert.
    /// </summary>
    Json = 0,

    /// <summary>
    /// Response-Bodies werden in PS-/Objektbäume deserialisiert (ähnlich ConvertFrom-Json in PowerShell).
    /// </summary>
    Object = 1
}

/// <summary>
/// Steuert, ob und wie eine "value"-Property im deserialisierten Body geflattet werden soll.
/// </summary>
public enum ValueFlatteningMode
{
    /// <summary>
    /// "value"-Property flach ausgeben, wenn sie ein Array enthält.
    /// </summary>
    Flatten = 0,

    /// <summary>
    /// "value"-Property nicht flach ausgeben, Body bleibt unverändert.
    /// </summary>
    NoFlatten = 1
}

/// <summary>
/// Steuert, ob und wie automatisches Paging (NextLink-Handling) durchgeführt wird.
/// </summary>
public enum PagingMode
{
    /// <summary>
    /// Automatisches Paging ist aktiviert. NextLinks werden, sofern möglich, automatisch verfolgt.
    /// </summary>
    Auto = 0,

    /// <summary>
    /// Automatisches Paging ist deaktiviert. NextLinks werden nicht automatisch verfolgt.
    /// </summary>
    Manual = 1
}

/// <summary>
/// Konfigurationsoptionen für eine <see cref="AzureApiEngine"/>-Instanz.
/// </summary>
public sealed class AzureApiEngineOptions
{
    /// <summary>
    /// Anzahl paralleler Worker-Tasks, die Requests aus der internen Queue verarbeiten.
    /// </summary>
    public int Concurrency { get; init; } = 16;

    /// <summary>
    /// Maximale Anzahl Requests, die gleichzeitig in der internen Queue liegen dürfen.
    /// </summary>
    public int MaxQueueSize { get; init; } = 50_000;

    /// <summary>
    /// Globales HTTP-Timeout für Requests (inkl. Retries).
    /// </summary>
    public TimeSpan RequestTimeout { get; init; } = TimeSpan.FromMinutes(5);

    /// <summary>
    /// Globale Vorgabe, in welcher Form Response-Bodies im <see cref="AzureApiResult.Body"/>
    /// geliefert werden sollen (JSON-String oder deserialisierter Objektbaum).
    /// </summary>
    public AzureApiResultBodyType DefaultResultBodyType { get; init; } = AzureApiResultBodyType.Object;

    /// <summary>
    /// Globales Verhalten für das Flattening der "value"-Property:
    /// Flatten (Standard) oder NoFlatten.
    /// </summary>
    public ValueFlatteningMode ValueFlattening { get; init; } = ValueFlatteningMode.NoFlatten;

    /// <summary>
    /// Globales Verhalten für Paging (NextLink-Handling):
    /// Auto (Standard) oder Manual.
    /// </summary>
    public PagingMode PagingMode { get; init; } = PagingMode.Auto;

    /// <summary>
    /// Schwellwert (in Sekunden) für Retry-After, ab dem Throttling
    /// als „stark“ gilt und zusätzlich den CircuitBreaker belastet.
    /// </summary>
    public int ThrottleStrongThresholdSeconds { get; init; } = 60;

    /// <summary>
    /// Wenn <c>true</c>, wird die vollständige Fehlerzusammenfassung aus JSON geparst
    /// (<see cref="ResponseParsingHelper.TryExtractErrorSummaryFull"/>),
    /// andernfalls wird die leichte Variante verwendet
    /// (<see cref="ResponseParsingHelper.TryExtractErrorSummaryLight"/>).
    /// </summary>
    public bool UseFullErrorSummaryParsing { get; init; } = false;

    /// <summary>
    /// Steuert, ob Graph-Batching global aktiviert ist.
    /// Wenn <c>false</c>, werden alle Requests als Einzelrequests ausgeführt,
    /// unabhängig vom <see cref="AzureApiRequest.UseBatch"/>-Flag.
    /// </summary>
    public bool EnableGraphBatch { get; init; } = true;

    /// <summary>
    /// Größe des Micro-Batching-Fensters (in Millisekunden) für Graph-Requests,
    /// die in Batches gruppiert werden sollen.
    /// <para>
    /// Ein Wert &gt; 0 bedeutet, dass der <see cref="DefaultAzureApiBatchBuilder"/>
    /// für bis zu diese Dauer versucht, weitere passende Requests aus der Queue
    /// zu sammeln, bevor ein Batch abgeschlossen wird.
    /// </para>
    /// <para>
    /// 0 bedeutet: kein zusätzliches Warten – es werden nur unmittelbar verfügbare
    /// passende Requests in einen Batch aufgenommen.
    /// </para>
    /// <para>
    /// Typische Werte liegen im Bereich 10–25 ms und erhöhen die Chance,
    /// viele kurz hintereinander enqueuete Requests in einem Batch zusammenzufassen,
    /// ohne die Latenz einzelner Requests signifikant zu erhöhen.
    /// </para>
    /// </summary>
    public int GraphMicroBatchWindowMs { get; init; } = 15;

    /// <summary>
    /// Steuert, ob <see cref="AzureApiEngine.GetStatus"/> detaillierte Informationen
    /// über Scheduler-Delays und CircuitBreaker-Zustände berechnet.
    /// Wenn <c>false</c>, werden diese Felder leer bzw. 0 befüllt, um Overhead zu sparen.
    /// </summary>
    public bool DetailedStatus { get; init; } = false;

    /// <summary>
    /// Globale Retry-Konfiguration für diese Engine-Instanz.
    /// <para>
    /// Sie definiert Defaultwerte sowie optionale Regeln pro Statuscode/-Bereich.
    /// Die Standardeinstellungen bilden das bisherige Verhalten ab:
    /// </para>
    /// <list type="bullet">
    ///   <item><description>DefaultMaxAttempts wird pro Profil gesetzt (z.B. 5 im Default-Profil).</description></item>
    ///   <item><description>DefaultMinDelaySeconds = 0.</description></item>
    ///   <item><description>
    ///     Statuscodes 429, 502, 503, 504 werden mit einem eigenen MaxAttempts behandelt
    ///     (über StatusCodeRules).
    ///   </description></item>
    /// </list>
    /// <para>
    /// Diese globale Config kann pro Request über
    /// <see cref="AzureApiRequestOptions.RetryPolicyConfig"/> teilweise oder
    /// vollständig überschrieben werden.
    /// </para>
    /// </summary>
    public AzureApiRetryPolicyConfig RetryPolicyConfig { get; init; } = new AzureApiRetryPolicyConfig();

    /// <summary>
    /// Optionaler Delegate, mit dem die Request-Pipeline der Engine
    /// individuell konfiguriert werden kann. Wenn nicht gesetzt, wird
    /// die Standard-Pipeline verwendet:
    /// Routing → CircuitBreaker → BatchExecution → Execution → ResultMetrics → Paging.
    /// </summary>
    internal Func<AzureApiEngine, IAzureApiRoutingPolicy, IAzureApiRequestSource, System.Collections.Generic.List<IRequestPipelineStep>>?
        PipelineBuilder { get; init; }

    // ---------------------------------------------------------------------
    // Identity-bezogene Optionen
    // ---------------------------------------------------------------------

    /// <summary>
    /// Optional: Konfiguration für den Zugriff auf eine Storage Table, die
    /// Service-Principal-Informationen für Tenants enthält.
    /// Wenn gesetzt, wird beim Erstellen der Engine ein
    /// <see cref="ServicePrincipalCatalog"/> im Hintergrund geladen.
    /// </summary>
    public StorageTableConfig? StorageTableConfig { get; init; }

    /// <summary>
    /// Optionaler globaler Default-ServicePrincipalName, der verwendet wird,
    /// wenn kein Request-spezifischer ServicePrincipalName angegeben wurde.
    /// Exklusiv zu <see cref="DefaultServicePrincipalClientId"/>.
    /// </summary>
    public string? DefaultServicePrincipalName { get; init; }

    /// <summary>
    /// Optionale globale Default-ClientId (AppId) eines Service Principals,
    /// der verwendet wird, wenn kein Request-spezifischer ClientId-Override
    /// angegeben wurde. Exklusiv zu <see cref="DefaultServicePrincipalName"/>.
    /// </summary>
    public Guid? DefaultServicePrincipalClientId { get; init; }

    /// <summary>
    /// Wenn <c>true</c>, wird als letzter Fallback versucht, eine TenantId
    /// über den öffentlichen OpenID-Discovery-Endpunkt zu ermitteln, wenn
    /// weder TokenStore, MSAL-Registrierungen noch Storage-Table-Einträge
    /// für einen Tenant verfügbar sind.
    /// </summary>
    public bool EnableTenantDiscoveryFallback { get; init; } = false;

    /// <summary>
    /// Validiert die Optionen und wirft eine <see cref="ArgumentOutOfRangeException"/>
    /// oder <see cref="ArgumentException"/>, wenn Werte außerhalb sinnvoller
    /// Grenzen liegen oder Identity-Optionen inkonsistent sind.
    /// </summary>
    /// <exception cref="ArgumentOutOfRangeException">
    /// Wird geworfen, wenn <see cref="Concurrency"/>, <see cref="MaxQueueSize"/>,
    /// <see cref="RequestTimeout"/>, <see cref="ThrottleStrongThresholdSeconds"/> oder
    /// <see cref="GraphMicroBatchWindowMs"/> ungültige Werte haben.
    /// </exception>
    /// <exception cref="ArgumentException">
    /// Wird geworfen, wenn Identity-bezogene Optionen inkonsistent sind.
    /// </exception>
    public void Validate()
    {
        if (Concurrency <= 0) throw new ArgumentOutOfRangeException(nameof(Concurrency));
        if (MaxQueueSize <= 0) throw new ArgumentOutOfRangeException(nameof(MaxQueueSize));
        if (RequestTimeout <= TimeSpan.Zero) throw new ArgumentOutOfRangeException(nameof(RequestTimeout));
        if (ThrottleStrongThresholdSeconds <= 0) throw new ArgumentOutOfRangeException(nameof(ThrottleStrongThresholdSeconds));
        if (GraphMicroBatchWindowMs < 0) throw new ArgumentOutOfRangeException(nameof(GraphMicroBatchWindowMs));

        if (!string.IsNullOrWhiteSpace(DefaultServicePrincipalName) &&
            DefaultServicePrincipalClientId.HasValue)
        {
            throw new ArgumentException(
                "Only one of DefaultServicePrincipalName or DefaultServicePrincipalClientId may be specified.");
        }

        if (StorageTableConfig is not null)
        {
            StorageTableConfig.Validate();

            if (string.IsNullOrWhiteSpace(DefaultServicePrincipalName) &&
                !DefaultServicePrincipalClientId.HasValue)
            {
                throw new ArgumentException(
                    "When StorageTableConfig is specified, either DefaultServicePrincipalName " +
                    "or DefaultServicePrincipalClientId must be provided.");
            }
        }
    }

    /// <summary>
    /// Liefert vorkonfigurierte Optionen für ein vordefiniertes Profil.
    /// </summary>
    /// <param name="profile">Das gewünschte Profil.</param>
    /// <returns>Eine neue <see cref="AzureApiEngineOptions"/>-Instanz mit Profil-Defaults.</returns>
    public static AzureApiEngineOptions ForProfile(AzureApiEngineProfile profile)
        => profile switch
        {
            AzureApiEngineProfile.Default => new AzureApiEngineOptions
            {
                Concurrency                    = 8,
                MaxQueueSize                   = 50_000,
                RequestTimeout                 = TimeSpan.FromMinutes(2),
                DefaultResultBodyType          = AzureApiResultBodyType.Object,
                ValueFlattening                = ValueFlatteningMode.NoFlatten,
                PagingMode                     = PagingMode.Auto,
                ThrottleStrongThresholdSeconds = 60,
                UseFullErrorSummaryParsing     = false,
                EnableGraphBatch               = true,
                DetailedStatus                 = false,
                GraphMicroBatchWindowMs        = 15,
                RetryPolicyConfig              = new AzureApiRetryPolicyConfig
                {
                    DefaultMaxAttempts     = 5,
                    DefaultMinDelaySeconds = 0,
                    Rules = new System.Collections.Generic.List<StatusCodeRule>
                    {
                        new StatusCodeRule { FromStatusCode = 429, ToStatusCode = 429, MaxAttempts = 5, MinDelaySeconds = 0 },
                        new StatusCodeRule { FromStatusCode = 502, ToStatusCode = 502, MaxAttempts = 5, MinDelaySeconds = 0 },
                        new StatusCodeRule { FromStatusCode = 503, ToStatusCode = 503, MaxAttempts = 5, MinDelaySeconds = 0 },
                        new StatusCodeRule { FromStatusCode = 504, ToStatusCode = 504, MaxAttempts = 5, MinDelaySeconds = 0 }
                    }
                }
            },
            AzureApiEngineProfile.HighThroughput => new AzureApiEngineOptions
            {
                Concurrency                    = 16,
                MaxQueueSize                   = 200_000,
                RequestTimeout                 = TimeSpan.FromMinutes(3),
                DefaultResultBodyType          = AzureApiResultBodyType.Json,
                ValueFlattening                = ValueFlatteningMode.NoFlatten,
                PagingMode                     = PagingMode.Auto,
                ThrottleStrongThresholdSeconds = 120,
                UseFullErrorSummaryParsing     = false,
                EnableGraphBatch               = true,
                DetailedStatus                 = false,
                GraphMicroBatchWindowMs        = 15,
                RetryPolicyConfig              = new AzureApiRetryPolicyConfig
                {
                    DefaultMaxAttempts     = 3,
                    DefaultMinDelaySeconds = 0,
                    Rules = new System.Collections.Generic.List<StatusCodeRule>
                    {
                        new StatusCodeRule { FromStatusCode = 429, ToStatusCode = 429, MaxAttempts = 5, MinDelaySeconds = 0 },
                        new StatusCodeRule { FromStatusCode = 502, ToStatusCode = 502, MaxAttempts = 5, MinDelaySeconds = 0 },
                        new StatusCodeRule { FromStatusCode = 503, ToStatusCode = 503, MaxAttempts = 5, MinDelaySeconds = 0 },
                        new StatusCodeRule { FromStatusCode = 504, ToStatusCode = 504, MaxAttempts = 5, MinDelaySeconds = 0 }
                    }
                }
            },
            AzureApiEngineProfile.LowLatency => new AzureApiEngineOptions
            {
                Concurrency                    = 4,
                MaxQueueSize                   = 10_000,
                RequestTimeout                 = TimeSpan.FromSeconds(30),
                DefaultResultBodyType          = AzureApiResultBodyType.Object,
                ValueFlattening                = ValueFlatteningMode.NoFlatten,
                PagingMode                     = PagingMode.Auto,
                ThrottleStrongThresholdSeconds = 30,
                UseFullErrorSummaryParsing     = false,
                EnableGraphBatch               = true,
                DetailedStatus                 = false,
                GraphMicroBatchWindowMs        = 15,
                RetryPolicyConfig              = new AzureApiRetryPolicyConfig
                {
                    DefaultMaxAttempts     = 5,
                    DefaultMinDelaySeconds = 0,
                    Rules = new System.Collections.Generic.List<StatusCodeRule>
                    {
                        new StatusCodeRule { FromStatusCode = 429, ToStatusCode = 429, MaxAttempts = 3, MinDelaySeconds = 0 },
                        new StatusCodeRule { FromStatusCode = 502, ToStatusCode = 502, MaxAttempts = 3, MinDelaySeconds = 0 },
                        new StatusCodeRule { FromStatusCode = 503, ToStatusCode = 503, MaxAttempts = 3, MinDelaySeconds = 0 },
                        new StatusCodeRule { FromStatusCode = 504, ToStatusCode = 504, MaxAttempts = 3, MinDelaySeconds = 0 }
                    }
                }
            },
            _ => new AzureApiEngineOptions()
        };
}