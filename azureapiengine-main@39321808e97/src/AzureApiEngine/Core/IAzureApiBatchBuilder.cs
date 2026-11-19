using System.Collections.Generic;
using System.Threading;

namespace AzureApiEngine;

/// <summary>
/// Baut Batches für AzureApiRequests (z. B. Graph $batch).
/// </summary>
internal interface IAzureApiBatchBuilder
{
    /// <summary>
    /// Versucht, ausgehend von einem Root-Request weitere Requests aus einer
    /// abstrakten Request-Quelle (<see cref="IAzureApiRequestSource"/>) in einen
    /// Batch zu gruppieren. Implementierungen können dabei z.B. Prioritäten
    /// berücksichtigen.
    /// </summary>
    /// <param name="root">Root-Request, mit dem der Batch beginnt.</param>
    /// <param name="requestSource">Request-Quelle (z.B. Priority-Queue).</param>
    /// <param name="maxBatchSize">Maximale Anzahl Requests im Batch.</param>
    /// <param name="routing">Routing-Policy zur Bestimmung von ApiType/Scope.</param>
    /// <param name="ct">CancellationToken für den Vorgang.</param>
    /// <returns>Eine Liste der Requests, die zusammen in einem Batch ausgeführt werden sollen.</returns>
    IReadOnlyList<AzureApiRequest> BuildBatch(
        AzureApiRequest        root,
        IAzureApiRequestSource requestSource,
        int                    maxBatchSize,
        IAzureApiRoutingPolicy routing,
        CancellationToken      ct);
}