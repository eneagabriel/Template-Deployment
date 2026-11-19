using System;
using System.Collections.Generic;

namespace AzureApiEngine;

/// <summary>
/// Aggregierter Status der <see cref="AzureApiEngine"/> für Monitoring und Diagnose.
/// </summary>
/// <remarks>
/// Der Detaillierungsgrad wird über <see cref="AzureApiEngineOptions.DetailedStatus"/> gesteuert.
/// </remarks>
public sealed class AzureApiEngineStatus
{
    /// <summary>
    /// Informationen zur Request-Queue und ausstehenden Ergebnissen.
    /// </summary>
    public QueueStatus Queue { get; init; } = new();

    /// <summary>
    /// Aggregierte Request- und Retry-Metriken.
    /// </summary>
    public RequestMetrics Requests { get; init; } = new();

    /// <summary>
    /// Aggregierte Latenz-Metriken.
    /// </summary>
    public LatencyMetrics Latency { get; init; } = new();

    /// <summary>
    /// Token-Cache-Metriken des <see cref="TokenIsolationStore"/>.
    /// </summary>
    public TokenMetrics Tokens { get; init; } = new();

    /// <summary>
    /// Aggregierte Scheduler-Delay-Informationen.
    /// </summary>
    public SchedulerMetrics Schedulers { get; init; } = new();

    /// <summary>
    /// CircuitBreaker-Status je Tenant/ApiType (Key: "tenantId::ApiType").
    /// Wird nur befüllt, wenn <see cref="AzureApiEngineOptions.DetailedStatus"/> = true ist.
    /// </summary>
    public IReadOnlyDictionary<string, CircuitBreakerStatus> CircuitBreakers { get; init; }
        = new Dictionary<string, CircuitBreakerStatus>();
}

/// <summary>
/// Status der internen Request-Queue.
/// </summary>
public sealed class QueueStatus
{
    /// <summary>Aktuelle Länge der Request-Queue.</summary>
    public int Depth { get; init; }

    /// <summary>Anzahl noch ausstehender Ergebnisse in der Result-Queue.</summary>
    public int PendingResults { get; init; }
}

/// <summary>
/// Aggregierte Metriken zu Requests und Retries.
/// </summary>
public sealed class RequestMetrics
{
    /// <summary>Gesamtanzahl verarbeiteter Requests (inkl. Retries).</summary>
    public long Total { get; init; }

    /// <summary>Anzahl erfolgreicher Requests.</summary>
    public long Successful { get; init; }

    /// <summary>Anzahl fehlgeschlagener Requests.</summary>
    public long Failed { get; init; }

    /// <summary>Gesamtanzahl ausgeführter Retries über alle Requests hinweg.</summary>
    public long Retries { get; init; }

    /// <summary>Gesamtanzahl erkannter Throttling-Ereignisse (429/5xx mit Delay).</summary>
    public long Throttles { get; init; }

    /// <summary>Gesamtanzahl von Ergebnissen, die als Fehler klassifiziert wurden.</summary>
    public long Errors { get; init; }
}

/// <summary>
/// Latenz-Metriken der Engine.
/// </summary>
public sealed class LatencyMetrics
{
    /// <summary>Anzahl Requests mit Dauer &lt; 100 ms.</summary>
    public long Under100Ms { get; init; }

    /// <summary>Anzahl Requests mit Dauer 100–&lt;500 ms.</summary>
    public long Under500Ms { get; init; }

    /// <summary>Anzahl Requests mit Dauer 500–&lt;2000 ms.</summary>
    public long Under2s { get; init; }

    /// <summary>Anzahl Requests mit Dauer ≥ 2000 ms.</summary>
    public long Over2s { get; init; }
}

/// <summary>
/// Token-Cache-Metriken des <see cref="TokenIsolationStore"/>.
/// </summary>
public sealed class TokenMetrics
{
    /// <summary>Anzahl aktuell vorhandener Token-Cache-Einträge.</summary>
    public int EntryCount { get; init; }

    /// <summary>Gesamtanzahl Cache-Hits im Token-Store.</summary>
    public long CacheHits { get; init; }

    /// <summary>Gesamtanzahl Token-Akquisitionen.</summary>
    public long Acquisitions { get; init; }
}

/// <summary>
/// Scheduler-Delay-Metriken über alle aktiven Scheduler.
/// </summary>
public sealed class SchedulerMetrics
{
    /// <summary>Durchschnittlicher Delay-Wert (in Sekunden).</summary>
    public double AvgSeconds { get; init; }

    /// <summary>Minimaler Delay-Wert (in Sekunden).</summary>
    public double MinSeconds { get; init; }

    /// <summary>Maximaler Delay-Wert (in Sekunden).</summary>
    public double MaxSeconds { get; init; }
}

/// <summary>
/// Status eines CircuitBreakers.
/// </summary>
/// <param name="State">
/// Aktueller Zustand als String (z.B. "Closed", "Open", "HalfOpen").
/// </param>
/// <param name="FailureCount">
/// Anzahl der Fehler seit letzter Rücksetzung.
/// </param>
/// <param name="OpenUntil">
/// Zeitpunkt, bis zu dem der Breaker im Zustand Open bleiben soll.
/// </param>
public sealed record CircuitBreakerStatus(
    string         State,
    int            FailureCount,
    DateTimeOffset OpenUntil);