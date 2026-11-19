using System;
using System.Threading.Tasks;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Bestimmt Routing-Informationen (ApiType, Scope, GraphVersion, Flags) aus der URL.
/// </summary>
internal sealed class RoutingStep : IRequestPipelineStep
{
    public Task InvokeAsync(RequestContext context, Func<Task> next)
    {
        context.RouteInfo = context.Routing.Route(context.Request.Url);

        // Debug-Log für Routing-Entscheidung.
        context.Observer?.Trace(
            AzureApiLogEventKind.Routing,
            $"Resolved routing (ApiType={context.RouteInfo.ApiType}, IsGraph={context.RouteInfo.IsGraph}, IsArm={context.RouteInfo.IsArm}, Scope={context.RouteInfo.Scope}).",
            requestId: context.Request.RequestId,
            subSource: "RoutingStep",
            tenantId: context.Request.TenantId);

        return next();
    }
}