using System.Threading.Tasks;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Prüft den CircuitBreaker. Bei OPEN wird die Pipeline kurzgeschlossen,
/// indem ein Fehler-<see cref="AzureApiResult"/> in <see cref="RequestContext.Result"/>
/// geschrieben und der nächste Schritt nicht mehr aufgerufen wird.
/// </summary>
internal sealed class CircuitBreakerStep : IRequestPipelineStep
{
    public Task InvokeAsync(RequestContext context, System.Func<Task> next)
    {
        var apiType = context.RouteInfo.ApiType;

        if (!context.Breaker.AllowRequest())
        {
            var result = new AzureApiResult
            {
                ParentRequestId = context.Request.ParentRequestId,
                RequestId       = context.Request.RequestId,
                TenantId        = context.Request.TenantId,
                Url             = context.Request.Url,
                Method          = context.Request.Method,
                Success         = false,
                StatusCode      = 0,
                Error           = $"Circuit breaker is open for [{context.Request.TenantId}] / {apiType}.",
                Headers         = new System.Collections.Generic.Dictionary<string, string>(System.StringComparer.OrdinalIgnoreCase),
                Cancelled       = false
            };

            context.Result = result;
            return Task.CompletedTask;
        }

        return next();
    }
}