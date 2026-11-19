using System;
using System.Threading.Tasks;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Pipeline-Schritt, der einen einzelnen HTTP-Request (ohne Batch) ausführt
/// und entscheidet, ob das Ergebnis final ist oder ein Retry erforderlich ist.
/// <para>
/// Verhalten:
/// </para>
/// <list type="bullet">
///   <item><description>
///     Es wird genau <b>ein</b> physikalischer HTTP-Versuch über
///     <see cref="AzureApiEngine.ExecuteSingleAttemptAsync"/> ausgeführt.
///   </description></item>
///   <item><description>
///     Wir fangen Exceptions auf dieser Ebene (z. B. <see cref="HttpRequestException"/>)
///     ab und übergeben sie zusammen mit einem neutralen <see cref="AzureApiResult"/>
///     an die zentrale Retry-Logik <see cref="AzureApiEngine.PlanSingleRetryIfNeededAsync"/>.
///   </description></item>
///   <item><description>
///     Die Retry-Logik entscheidet, ob ein weiterer Versuch notwendig ist und
///     plant diesen ggf. asynchron (Delay + neuer <see cref="AzureApiRequest"/> mit
///     derselben <see cref="AzureApiRequest.RequestId"/> und erhöhtem
///     <see cref="AzureApiRequest.InternalAttempt"/>).
///   </description></item>
///   <item><description>
///     Wenn das Ergebnis final ist (kein Retry geplant), wird es als
///     <see cref="RequestContext.Result"/> in die Pipeline weitergereicht.
///     Andernfalls bleibt <see cref="RequestContext.Result"/> <c>null</c>
///     und die weiteren Pipeline-Schritte (ResultMetrics, Deserialization, Paging, Flattening)
///     werden in diesem Durchlauf nicht aufgerufen.
///   </description></item>
/// </list>
/// </summary>
internal sealed class ExecutionStep : IRequestPipelineStep
{
    /// <summary>
    /// Führt den Request über <see cref="AzureApiEngine.ExecuteSingleAttemptAsync"/>
    /// aus und delegiert die Retry-Entscheidung an
    /// <see cref="AzureApiEngine.PlanSingleRetryIfNeededAsync"/>.
    /// <para>
    /// Im Erfolgsfall (finales Ergebnis) wird <see cref="RequestContext.Result"/>
    /// gesetzt und der nächste Pipeline-Schritt aufgerufen. Im Retry-Fall wird
    /// im Hintergrund ein neuer Request enqueued und dieser Durchlauf erzeugt
    /// kein finales Ergebnis.
    /// </para>
    /// </summary>
    /// <param name="context">Aktueller Request-Kontext.</param>
    /// <param name="next">Delegat für den nächsten Pipeline-Schritt.</param>
    public async Task InvokeAsync(RequestContext context, Func<Task> next)
    {
        if (context is null)
            throw new ArgumentNullException(nameof(context));

        var engine  = context.Engine;
        var request = context.Request;
        var apiType = context.RouteInfo.ApiType;

        context.Observer?.Trace(
            AzureApiLogEventKind.Generic,
            $"Executing single request: ApiType={apiType}, Url={request.Url}, Attempt={request.InternalAttempt}",
            requestId: request.RequestId,
            subSource: "ExecutionStep",
            tenantId: request.TenantId);

        var engineToken = context.CancellationToken;
        var httpToken   = context.HttpCancellationToken ?? context.CancellationToken;

        AzureApiResult result;
        Exception?     exception = null;

        try
        {
            // Ein physikalischer Attempt (HTTP-Call, inkl. CircuitBreaker).
            result = await engine.ExecuteSingleAttemptAsync(
                    request,
                    apiType,
                    context.Scheduler,
                    engineToken,
                    httpToken)
                .ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (engineToken.IsCancellationRequested || httpToken.IsCancellationRequested)
        {
            // Engine- oder HTTP-spezifische Cancellation → endgültig Cancelled.
            result = new AzureApiResult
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
                Duration        = TimeSpan.Zero,
                Headers         = new System.Collections.Generic.Dictionary<string, string>(StringComparer.OrdinalIgnoreCase),
                Cancelled       = true
            };

            context.Observer?.Debug(
                AzureApiLogEventKind.EngineLifecycle,
                $"HTTP attempt cancelled.",
                requestId: request.RequestId,
                subSource: "ExecutionStep",
                tenantId: request.TenantId);
        }
        catch (Exception ex)
        {
            // Physikalischer Versuch mit Exception (z.B. HttpRequestException).
            // Die zentrale Retry-Logik entscheidet später, ob ein Retry erfolgt
            // (über IsTransient + GetRetryDelayForException/DelayProvider).
            exception = ex;

            context.Observer?.Error(
                "Single HTTP attempt threw an exception.",
                ex,
                requestId: request.RequestId,
                subSource: "ExecutionStep",
                tenantId: request.TenantId);

            result = new AzureApiResult
            {
                ParentRequestId = request.ParentRequestId,
                RequestId       = request.RequestId,
                TenantId        = request.TenantId,
                Url             = request.Url,
                Method          = request.Method,
                StatusCode      = 0,
                Success         = false,
                Body            = null,
                Error           = ex.Message,
                Duration        = TimeSpan.Zero,
                Headers         = new System.Collections.Generic.Dictionary<string, string>(StringComparer.OrdinalIgnoreCase),
                Cancelled       = false
            };
        }

        var config          = engine.GetEffectiveRetryConfig(request);
        var perRequestDelay = request.RetryDelaySecondsOverride;

        // Zentrale Retry-Entscheidung: final oder Retry?
        var isFinal = await engine.PlanSingleRetryIfNeededAsync(
                request,
                result,
                exception,
                apiType,
                context.Scheduler,
                config,
                perRequestDelay,
                engineToken)
            .ConfigureAwait(false);

        if (!isFinal)
        {
            // Retry wurde asynchron geplant (Delay + Enqueue im Hintergrund),
            // dieser Attempt erzeugt kein finales Ergebnis.
            context.Observer?.Debug(
                AzureApiLogEventKind.Diagnostic,
                $"Async retry scheduled (NextAttempt={request.InternalAttempt + 1}).",
                requestId: request.RequestId,
                subSource: "ExecutionStep",
                tenantId: request.TenantId);

            context.Result = null;
            return;
        }

        context.Observer?.Trace(
            AzureApiLogEventKind.Diagnostic,
            $"Final HTTP result (Status={result.StatusCode}, Success={result.Success}, Attempt={request.InternalAttempt}).",
            requestId: request.RequestId,
            subSource: "ExecutionStep",
            tenantId: request.TenantId);

        context.Result = result;

        // Nächsten Pipeline-Schritt ausführen (ResultMetrics, Deserialization, Paging, Flattening, ...).
        await next().ConfigureAwait(false);
    }
}