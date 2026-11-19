using System;
using System.Collections.Generic;
using System.Threading.Tasks;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Pipeline-Schritt, der für geeignete Graph-Requests Batching nutzt.
/// <para>
/// Verantwortlichkeiten:
/// </para>
/// <list type="bullet">
///   <item><description>
///     Identifiziert batch-fähige Requests (Graph-URL, <see cref="AzureApiRequest.UseBatch"/> = true,
///     HTTP-Methode in {GET, POST, PUT, PATCH, DELETE}).
///   </description></item>
///   <item><description>
///     Bildet Batches über <see cref="IAzureApiBatchBuilder"/>, führt diese via
///     <see cref="AzureApiEngine.ExecuteBatchAsyncInternal"/> aus und erhält pro Request
///     ein Roh-<see cref="AzureApiResult"/> (Body = JSON-String oder <c>null</c>).
///   </description></item>
///   <item><description>
///     Für alle Roh-Resultate wird die Result-Phase der Pipeline ausgeführt:
///     <see cref="ResultMetricsStep"/>, <see cref="DeserializationStep"/>,
///     <see cref="PagingStep"/>, <see cref="FlatteningStep"/>. Die finalen Ergebnisse
///     werden anschließend über <see cref="AzureApiEngine.PushResultFromPipeline"/>
///     in den ParentTracker und die globale Result-Queue geschrieben.
///   </description></item>
/// </list>
/// <para>
/// Batching beeinflusst damit ausschließlich den HTTP-Transport; die Ergebnisverarbeitung
/// ist für Single- und Batch-Requests identisch.
/// </para>
/// </summary>
internal sealed class BatchExecutionStep : IRequestPipelineStep
{
    private readonly AzureApiEngine         _engine;
    private readonly IAzureApiRequestSource _requestSource;

    /// <summary>
    /// Erstellt einen neuen <see cref="BatchExecutionStep"/>.
    /// </summary>
    /// <param name="engine">Zugehörige Engine-Instanz.</param>
    /// <param name="requestSource">Request-Quelle (z.B. Priority-Queue).</param>
    public BatchExecutionStep(AzureApiEngine engine, IAzureApiRequestSource requestSource)
    {
        _engine        = engine ?? throw new ArgumentNullException(nameof(engine));
        _requestSource = requestSource ?? throw new ArgumentNullException(nameof(requestSource));
    }

    /// <summary>
    /// Versucht, ausgehend vom aktuellen Request einen Batch zu bauen
    /// und ihn via <see cref="AzureApiEngine.ExecuteBatchAsyncInternal"/> auszuführen.
    /// <para>
    /// Wenn Batching nicht möglich ist (global deaktiviert, kein Graph, kein UseBatch,
    /// oder HTTP-Methode nicht batchfähig), wird direkt der nächste
    /// Pipeline-Schritt (Single-Execution) aufgerufen.
    /// </para>
    /// <para>
    /// Im Batch-Fall werden für <b>alle</b> Requests im Batch die Roh-Resultate
    /// durch die Result-Phase der Pipeline geführt und via
    /// <see cref="AzureApiEngine.PushResultFromPipeline"/> in ParentTracker und
    /// Result-Queue gebracht. Batching ist damit eine reine HTTP-Optimierung.
    /// </para>
    /// </summary>
    /// <param name="context">Aktueller Request-Kontext.</param>
    /// <param name="next">Delegat für den nächsten Pipeline-Schritt.</param>
    public async Task InvokeAsync(RequestContext context, Func<Task> next)
    {
        var headRequest = context.Request;
        var route       = context.RouteInfo;

        // Kein Batching möglich → Single-Execution.
        if (!_engine.Options.EnableGraphBatch ||
            !route.IsGraph ||
            route.ApiType != "Graph" ||
            !headRequest.UseBatch)
        {
            context.Observer?.Trace(
                AzureApiLogEventKind.Generic,
                $"Skipping batch execution (EnableGraphBatch={_engine.Options.EnableGraphBatch}, IsGraph={route.IsGraph}, ApiType={route.ApiType}, UseBatch={headRequest.UseBatch}).",
                requestId: headRequest.RequestId,
                subSource: "BatchExecutionStep",
                tenantId: headRequest.TenantId);

            await next().ConfigureAwait(false);
            return;
        }

        // Methoden, die Graph-Batch nativ unterstützt (laut Graph-Dokumentation):
        // GET, POST, PUT, PATCH, DELETE. Andere (z.B. MERGE) werden als Einzelrequests ausgeführt.
        var method = headRequest.Method.ToUpperInvariant();
        if (method is not ("GET" or "POST" or "PUT" or "PATCH" or "DELETE"))
        {
            context.Observer?.Trace(
                AzureApiLogEventKind.Generic,
                $"Non-batchable HTTP method detected (Method={method}); falling back to single execution.",
                requestId: headRequest.RequestId,
                subSource: "BatchExecutionStep",
                tenantId: headRequest.TenantId);

            await next().ConfigureAwait(false);
            return;
        }

        context.Observer?.Trace(
            AzureApiLogEventKind.Generic,
            $"Attempting batch build, Priority={headRequest.Priority}).",
            requestId: headRequest.RequestId,
            subSource: "BatchExecutionStep",
            tenantId: headRequest.TenantId);

        var engineToken = context.CancellationToken;
        var httpToken   = context.HttpCancellationToken ?? context.CancellationToken;

        // Batches bilden (Head + passende weitere Requests).
        var batch = _engine.BatchBuilder.BuildBatch(
            headRequest,
            _requestSource,
            maxBatchSize: 20,
            context.Routing,
            engineToken);

        if (batch.Count <= 1)
        {
            context.Observer?.Trace(
                AzureApiLogEventKind.Generic,
                "Batch contains only a single request; falling back to single execution.",
                requestId: headRequest.RequestId,
                subSource: "BatchExecutionStep",
                tenantId: headRequest.TenantId);

            await next().ConfigureAwait(false);
            return;
        }

        context.Observer?.Trace(
            AzureApiLogEventKind.Generic,
            $"Executing Graph batch (Count={batch.Count}, Priority={headRequest.Priority}).",
            requestId: headRequest.ParentRequestId,
            subSource: "BatchExecutionStep",
            tenantId: headRequest.TenantId);

        // HTTP-Batch ausführen → Roh-Resultate pro Request (Body = JSON-String oder null).
        var rawResults = await _engine.ExecuteBatchAsyncInternal(
                new List<AzureApiRequest>(batch),
                context.Scheduler,
                engineToken,
                httpToken)
            .ConfigureAwait(false);

        if (rawResults.Count == 0)
        {
            // Alle Items wurden nur für Retries verwendet → keine finalen Results in diesem Durchlauf.
            context.Observer?.Trace(
                AzureApiLogEventKind.Generic,
                $"Batch execution produced no raw results (ParentRequestId={headRequest.ParentRequestId}); all items scheduled for retry.",
                requestId: headRequest.RequestId,
                subSource: "BatchExecutionStep",
                tenantId: headRequest.TenantId);

            context.Result = null;
            return;
        }

        // Für alle Roh-Resultate einen eigenen Kontext bauen, Result-Phase laufen lassen und PushResult ausführen.
        foreach (var raw in rawResults)
        {
            // Routing-Info für das Item (URL kann vom Head abweichen).
            var routeForItem = context.Routing.Route(raw.Url);

            // Request-Objekt für die Result-Phase: HTTP ist bereits erfolgt,
            // daher übernimmt dieser Request nur Metadaten (Tenant, Url, Optionen).
            var itemRequest = new AzureApiRequest(raw.ParentRequestId, raw.RequestId)
            {
                TenantId                  = raw.TenantId,
                Url                       = raw.Url,
                Method                    = raw.Method,
                Body                      = null, // kein weiterer HTTP-Call
                UseBatch                  = headRequest.UseBatch,
                Headers                   = headRequest.Headers,
                RetryCountOverride        = headRequest.RetryCountOverride,
                RetryDelaySecondsOverride = headRequest.RetryDelaySecondsOverride,
                Priority                  = headRequest.Priority,
                RetryPolicyConfig         = headRequest.RetryPolicyConfig,
                ResultBodyType            = headRequest.ResultBodyType,
                ServicePrincipalName      = headRequest.ServicePrincipalName,
                ServicePrincipalClientId  = headRequest.ServicePrincipalClientId,
                ValueFlattening           = headRequest.ValueFlattening,
                PagingMode                = headRequest.PagingMode,
                InternalAttempt           = headRequest.InternalAttempt
            };

            var itemContext = new RequestContext
            {
                Request               = itemRequest,
                Engine                = context.Engine,
                Observer              = context.Observer,
                Scheduler             = context.Scheduler,
                Breaker               = context.Breaker,
                Routing               = context.Routing,
                CancellationToken     = context.CancellationToken,
                HttpCancellationToken = context.HttpCancellationToken,
                RouteInfo             = routeForItem,
                Result                = raw // Roh-Result, das durch die Result-Phase verarbeitet werden soll
            };

            // Result-Phase ab ResultMetricsStep (Index 4):
            // ResultMetrics → Deserialization → Paging → Flattening.
            await _engine.ExecuteResultPipelineAsync(itemContext, startIndex: 4).ConfigureAwait(false);

            if (itemContext.Result is not null)
            {
                // Voll verarbeitetes Ergebnis in Engine/ParentTracker/ResultQueue schreiben.
                _engine.PushResultFromPipeline(itemContext.Result);
            }
        }

        // Dieser Pipeline-Durchlauf soll im Worker-Kontext kein weiteres Ergebnis liefern;
        // alle Batch-Items wurden bereits gepusht.
        context.Result = null;
    }
}