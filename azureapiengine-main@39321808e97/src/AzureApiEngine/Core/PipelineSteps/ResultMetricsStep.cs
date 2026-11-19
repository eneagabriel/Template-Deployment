using System.Threading.Tasks;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Aktualisiert Metriken und CircuitBreaker/Scheduler basierend auf dem Ergebnis
/// des aktuellen Requests.
/// </summary>
internal sealed class ResultMetricsStep : IRequestPipelineStep
{
    private readonly AzureApiEngine _engine;

    /// <summary>
    /// Erstellt einen neuen <see cref="ResultMetricsStep"/>.
    /// </summary>
    /// <param name="engine">Zugehörige Engine-Instanz.</param>
    public ResultMetricsStep(AzureApiEngine engine)
    {
        _engine = engine;
    }

    /// <summary>
    /// Wendet Ergebnis-Metriken auf <see cref="RequestContext.Result"/> an,
    /// sofern ein Ergebnis vorhanden ist.
    /// </summary>
    public Task InvokeAsync(RequestContext context, System.Func<Task> next)
    {
        var result = context.Result;
        if (result is not null)
        {
            _engine.ApplyResultMetricsInternal(
                result,
                context.Breaker,
                context.Scheduler);

            context.Observer?.Trace(
                AzureApiLogEventKind.Diagnostic,
                $"Applied result metrics (Success={result.Success}, StatusCode={result.StatusCode}, DurationMs={result.Duration.TotalMilliseconds:F1}ms).",
                requestId: result.RequestId,
                subSource: "ResultMetricsStep",
                tenantId: result.TenantId);
        }

        return next();
    }
}