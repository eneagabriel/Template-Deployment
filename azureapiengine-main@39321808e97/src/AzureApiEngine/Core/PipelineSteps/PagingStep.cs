using System.Threading.Tasks;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Automatisches Paging: erzeugt für NextLinks neue Requests.
/// <para>
/// Der effektive Paging-Modus wird pro Request über <see cref="AzureApiRequest.PagingMode"/>
/// (Override) und global über <see cref="AzureApiEngineOptions.PagingMode"/> bestimmt.
/// Die NextLink-Information wird im <see cref="DeserializationStep"/> aus dem JSON
/// extrahiert und als interne Property im <see cref="AzureApiResult"/> hinterlegt.
/// </para>
/// <para>
/// Wichtige Invariante:
/// </para>
/// <list type="bullet">
///   <item><description>
///     Der Nachfolge-Request (NextLink) erbt die Batching-Eigenschaft
///     <see cref="AzureApiRequest.UseBatch"/> des ursprünglichen Requests.
///     Wenn der Benutzer z.B. <c>-NoBatch</c> angegeben hat, werden alle
///     automatisch erzeugten Paging-Requests ebenfalls nicht gebatcht,
///     auch wenn es sich um eine Graph-URL handelt.
///   </description></item>
/// </list>
/// </summary>
internal sealed class PagingStep : IRequestPipelineStep
{
    private readonly AzureApiEngine _engine;

    /// <summary>
    /// Erstellt einen neuen <see cref="PagingStep"/>.
    /// </summary>
    /// <param name="engine">Zugehörige Engine-Instanz.</param>
    public PagingStep(AzureApiEngine engine)
    {
        _engine = engine;
    }

    /// <summary>
    /// Führt den Paging-Schritt aus: nach Ausführung aller vorherigen Schritte
    /// wird geprüft, ob für den aktuellen Request und die globalen Optionen
    /// automatisches Paging aktiviert ist. Falls ja, wird die NextLink-
    /// Information aus dem Ergebnis gelesen und als Child-Request erneut
    /// in die Engine enqueued.
    /// </summary>
    /// <param name="context">Aktueller Request-Kontext.</param>
    /// <param name="next">Delegat für den nächsten Pipeline-Schritt.</param>
    public async Task InvokeAsync(RequestContext context, System.Func<Task> next)
    {
        // Alle vorherigen Schritte ausführen (Execution, Metrics, Deserialization, Flattening).
        await next().ConfigureAwait(false);

        var request = context.Request;

        // Effektiven Paging-Modus bestimmen (Request-Override > Engine-Default).
        var effectivePaging   = _engine.GetEffectivePagingMode(request);
        var autoPagingEnabled = effectivePaging == PagingMode.Auto;

        if (!autoPagingEnabled)
        {
            context.Observer?.Trace(
                AzureApiLogEventKind.Paging,
                $"AutoPaging skipped (PagingMode={effectivePaging}).",
                requestId: request.RequestId,
                subSource: "PagingStep",
                tenantId: request.TenantId);

            return;
        }

        var result = context.Result;
        if (result is null)
            return;

        var nextLink = result.NextLink;
        if (string.IsNullOrWhiteSpace(nextLink))
            return;

        var route  = context.RouteInfo;
        var origin = context.Request;

        // Batching-Einstellung des Ursprungsrequests übernehmen.
        var opts = new AzureApiRequestOptions
        {
            TenantId                  = result.TenantId,
            Url                       = nextLink!,
            Method                    = "GET",
            Body                      = null,

            // UseBatch vom Ursprung erben, nicht aus route.IsGraph ableiten.
            UseBatch                  = origin.UseBatch,

            Headers                   = origin.Headers,
            RetryCountOverride        = origin.RetryCountOverride,
            RetryDelaySecondsOverride = origin.RetryDelaySecondsOverride,
            Priority                  = origin.Priority,
            RetryPolicyConfig         = origin.RetryPolicyConfig,
            ResultBodyType            = origin.ResultBodyType,
            ServicePrincipalName      = origin.ServicePrincipalName,
            ServicePrincipalClientId  = origin.ServicePrincipalClientId,
            ValueFlattening           = origin.ValueFlattening,
            PagingMode                = origin.PagingMode
        };

        context.Observer?.Trace(
            AzureApiLogEventKind.Paging,
            $"Enqueuing paging continuation (ParentRequestId={origin.ParentRequestId}, NextUrl={nextLink}, ApiType={route.ApiType}, PagingKind={route.PagingKind}, UseBatch={opts.UseBatch}).",
            requestId: origin.RequestId,
            subSource: "PagingStep",
            tenantId: result.TenantId);

        bool skipGlobal = _engine.TryGetParentSkipGlobal(origin.ParentRequestId);

        var child = AzureApiRequest.CreateChild(origin.ParentRequestId, opts);
        _engine.EnqueueInternalForPaging(child, skipGlobal, context.CancellationToken);
    }
}