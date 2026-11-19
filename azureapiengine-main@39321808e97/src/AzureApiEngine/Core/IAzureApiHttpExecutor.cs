using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

namespace AzureApiEngine;

/// <summary>
/// Abstraktion der HTTP-Ebene für AzureApiEngine.
/// </summary>
public interface IAzureApiHttpExecutor
{
    /// <summary>
    /// Sendet einen HTTP-Request für eine AzureApiRequest mit gegebenem ApiType und Scope.
    /// </summary>
    Task<HttpResponseMessage> SendAsync(
        AzureApiRequest request,
        string          apiType,
        string          scope,
        ApiResourceScope scopeKind,
        CancellationToken ct);

    /// <summary>
    /// Sendet einen Graph-Batch-Request mit gegebenem Scope und Version.
    /// </summary>
    Task<HttpResponseMessage> SendBatchAsync(
        string            tenantId,
        string            scope,
        ApiResourceScope  scopeKind,
        string            version,
        string            batchJson,
        CancellationToken ct);
}