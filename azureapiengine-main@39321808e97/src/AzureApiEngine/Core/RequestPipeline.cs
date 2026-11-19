using System;
using System.Threading;
using System.Threading.Tasks;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Kontext für einen Pipeline-Durchlauf.
/// Enthält Request, Engine, Scheduler, Breaker, Routing-Info und
/// genau ein Ergebnisobjekt (<see cref="Result"/>), das in den
/// Schritten Execution → Metrics → Deserialization → Paging → Flattening
/// verarbeitet wird.
/// </summary>
internal sealed class RequestContext
{
    /// <summary>
    /// Der aktuelle Request, der durch die Pipeline verarbeitet wird.
    /// </summary>
    public AzureApiRequest Request { get; init; } = null!;

    /// <summary>
    /// Zugehörige Engine-Instanz.
    /// </summary>
    public AzureApiEngine Engine { get; init; } = null!;

    /// <summary>
    /// Optionaler Observer für Logging/Monitoring.
    /// </summary>
    public IAzureApiObserver? Observer { get; init; }

    /// <summary>
    /// Per-Tenant Scheduler (Parallelität + adaptives Delay).
    /// </summary>
    public AdaptiveScheduler Scheduler { get; init; } = null!;

    /// <summary>
    /// CircuitBreaker für Tenant + ApiType.
    /// </summary>
    public CircuitBreaker Breaker { get; init; } = null!;

    /// <summary>
    /// Routing-Policy, die API-Typ, Scope, Paging etc. aus der URL ableitet.
    /// </summary>
    public IAzureApiRoutingPolicy Routing { get; init; } = null!;

    /// <summary>
    /// CancellationToken der Engine-Ebene. Steuert primär:
    /// - WaitToReadAsync auf der Queue
    /// - Scheduler-Delays
    /// - Retry-/Throttle-Delays
    /// </summary>
    public CancellationToken CancellationToken { get; init; }

    /// <summary>
    /// Spezieller CancellationToken für HTTP-Aufrufe dieses Requests.
    /// Wenn nicht gesetzt, wird <see cref="CancellationToken"/> verwendet.
    /// Typischerweise ein LinkedToken, der Engine-Token + Stop-Timeout kombiniert.
    /// </summary>
    public CancellationToken? HttpCancellationToken { get; init; }

    /// <summary>
    /// Routing-Informationen für die aktuelle URL.
    /// </summary>
    public RouteInfo RouteInfo { get; set; } = new("Graph", "", "v1.0", true, false);

    /// <summary>
    /// Das im Verlauf dieses Pipeline-Durchlaufs erzeugte Ergebnis für
    /// <see cref="Request"/> (Root, ggf. Single-Batch-Item).
    /// </summary>
    public AzureApiResult? Result { get; set; }
}

/// <summary>
/// Ein Verarbeitungsschritt in der Request-Pipeline.
/// </summary>
internal interface IRequestPipelineStep
{
    /// <summary>
    /// Führt den Pipeline-Schritt aus und ruft anschließend den nächsten Schritt.
    /// </summary>
    /// <param name="context">Aktueller Request-Kontext.</param>
    /// <param name="next">
    /// Delegat, der den nächsten Schritt der Pipeline ausführt.
    /// </param>
    Task InvokeAsync(RequestContext context, Func<Task> next);
}