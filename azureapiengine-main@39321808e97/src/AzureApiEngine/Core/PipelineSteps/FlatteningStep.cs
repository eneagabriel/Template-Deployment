using System.Threading.Tasks;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Pipeline-Schritt, der Value-Flattening auf den Response-Body anwendet.
/// Er wird ausschließlich im Objektmodus (ResultBodyType=Object) und nur dann
/// ausgeführt, wenn ValueFlattening=Flatten (global oder per Request) aktiv ist.
/// Paging und Error-Parsing sind zu diesem Zeitpunkt bereits abgeschlossen.
/// </summary>
internal sealed class FlatteningStep : IRequestPipelineStep
{
    private readonly AzureApiEngine _engine;

    /// <summary>
    /// Erstellt einen neuen <see cref="FlatteningStep"/>.
    /// </summary>
    /// <param name="engine">Zugehörige Engine-Instanz.</param>
    public FlatteningStep(AzureApiEngine engine)
    {
        _engine = engine;
    }

    /// <summary>
    /// Wendet Value-Flattening auf das Ergebnis des aktuellen Requests an,
    /// sofern der Body als Objekt geliefert werden soll und Flattening aktiv ist.
    /// </summary>
    /// <param name="context">Aktueller Request-Kontext.</param>
    /// <param name="next">Delegat für den nächsten Pipeline-Schritt.</param>
    public async Task InvokeAsync(RequestContext context, System.Func<Task> next)
    {
        // Vorherige Schritte (Execution, Metrics, Deserialization, Paging) ausführen.
        await next().ConfigureAwait(false);

        var request = context.Request;

        var effectiveBodyType = request.ResultBodyType ?? _engine.Options.DefaultResultBodyType;
        var flattenMode       = request.ValueFlattening ?? _engine.Options.ValueFlattening;

        context.Observer?.Trace(
            AzureApiLogEventKind.Diagnostic,
            $"Evaluating flattening (BodyType={effectiveBodyType}, FlattenMode={flattenMode}).",
            requestId: request.RequestId,
            subSource: "FlatteningStep",
            tenantId: request.TenantId);

        if (effectiveBodyType != AzureApiResultBodyType.Object)
            return;

        if (flattenMode == ValueFlatteningMode.NoFlatten)
            return;

        var result = context.Result;
        if (result is null)
            return;

        if (result.Body is System.Management.Automation.PSObject pso)
        {
            var valueProp = pso.Properties["value"];
            if (valueProp is not null && valueProp.Value is object[] arr)
            {
                context.Observer?.Trace(
                    AzureApiLogEventKind.Diagnostic,
                    $"Applying value-array flattening (Length={arr.Length}).",
                    requestId: result.RequestId,
                    subSource: "FlatteningStep",
                    tenantId: result.TenantId);

                // Kompatibel zum bisherigen Verhalten: Body wird direkt das Array.
                result.Body = arr;
            }
        }
    }
}