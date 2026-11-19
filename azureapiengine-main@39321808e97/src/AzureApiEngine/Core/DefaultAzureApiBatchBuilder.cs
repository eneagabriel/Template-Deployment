using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Threading;

namespace AzureApiEngine;

/// <summary>
/// Default-BatchBuilder: gruppiert Graph-Requests mit UseBatch=true
/// und gleichem Tenant + ApiType + Priority.
/// <para>
/// Diese Implementierung unterstützt optionales "Micro-Batching":
/// solange kontinuierlich passende Requests verfügbar sind, werden sie
/// in den Batch aufgenommen. Wenn der Batch noch nicht voll ist und
/// momentan keine passenden Requests vorliegen, wird für eine kurze
/// Inaktivitätsdauer (Micro-Batch-Window) auf neue Requests gewartet.
/// </para>
/// <para>
/// Das Micro-Batch-Window wird damit als Inaktivitäts-Timeout interpretiert:
/// es ist die maximale Zeit, die gewartet wird, wenn gerade keine passenden
/// Requests verfügbar sind. Solange passende Requests kontinuierlich
/// eintreffen, wird nicht abgebrochen, bis der Batch voll ist.
/// </para>
/// </summary>
internal sealed class DefaultAzureApiBatchBuilder : IAzureApiBatchBuilder
{
    /// <summary>
    /// Maximale Inaktivitätsdauer (Millisekunden), die beim Sammeln eines Batches
    /// gewartet wird, wenn aktuell keine passenden Requests verfügbar sind.
    /// 0 bedeutet: kein Warten; es werden nur unmittelbar verfügbare
    /// passende Requests in einen Batch aufgenommen.
    /// </summary>
    private readonly int _microBatchWindowMs;

    /// <summary>
    /// Erstellt einen neuen <see cref="DefaultAzureApiBatchBuilder"/> mit
    /// optionaler Micro-Batching-Unterstützung.
    /// </summary>
    /// <param name="microBatchWindowMs">
    /// Maximale Inaktivitätsdauer in Millisekunden, um weitere passende Requests
    /// in einen Batch aufzunehmen, wenn gerade keine passenden Requests vorliegen.
    /// 0 bedeutet: kein zusätzliches Warten.
    /// Typische Werte liegen bei 10–25 ms.
    /// </param>
    public DefaultAzureApiBatchBuilder(int microBatchWindowMs = 15)
    {
        if (microBatchWindowMs < 0)
            throw new ArgumentOutOfRangeException(nameof(microBatchWindowMs), "microBatchWindowMs must be >= 0.");

        _microBatchWindowMs = microBatchWindowMs;
    }

    /// <inheritdoc />
    public IReadOnlyList<AzureApiRequest> BuildBatch(
        AzureApiRequest        root,
        IAzureApiRequestSource requestSource,
        int                    maxBatchSize,
        IAzureApiRoutingPolicy routing,
        CancellationToken      ct)
    {
        // Root-Request ist immer Teil des Batches.
        var batch    = new List<AzureApiRequest> { root };
        var tenantId = root.TenantId;
        var priority = root.Priority;

        var rootRoute   = routing.Route(root.Url);
        var rootType    = rootRoute.ApiType;
        var rootVersion = rootRoute.GraphVersion;

        // Micro-Batching: wir sammeln weitere passende Requests,
        // solange wir welche finden. Wenn der Batch noch nicht voll ist
        // und aktuell keine passenden Requests verfügbar sind, warten wir
        // bis zu _microBatchWindowMs Millisekunden auf neue Requests.
        var sw = Stopwatch.StartNew();
        FillBatchWithWindow(batch, tenantId, priority, rootType, rootVersion, requestSource, routing, maxBatchSize, sw, _microBatchWindowMs, ct);

        return batch;
    }

    /// <summary>
    /// Prüft, ob eine HTTP-Methode für Graph-Batching geeignet ist.
    /// Der Graph-$batch-Endpunkt unterstützt nur bestimmte Methoden.
    /// </summary>
    private static bool IsBatchableHttpMethod(string method)
    {
        if (string.IsNullOrWhiteSpace(method))
            return false;

        var m = method.ToUpperInvariant();
        return m is "GET" or "POST" or "PUT" or "PATCH" or "DELETE";
    }

    /// <summary>
    /// Füllt den Batch, indem kontinuierlich passende Requests eingesammelt werden:
    /// <list type="bullet">
    ///   <item><description>
    ///     Solange passende Requests sofort verfügbar sind, werden sie ohne Wartezeit
    ///     in den Batch aufgenommen.
    ///   </description></item>
    ///   <item><description>
    ///     Wenn der Batch noch nicht voll ist und derzeit keine passenden Requests
    ///     verfügbar sind, wird bis zu <paramref name="windowMs"/> Millisekunden auf
    ///     neue Requests gewartet (Inaktivitäts-Timeout).
    ///   </description></item>
    ///   <item><description>
    ///     Kommt innerhalb des Fensters nichts Neues, wird der Batch geschlossen.
    ///   </description></item>
    /// </list>
    /// </summary>
    private static void FillBatchWithWindow(
        List<AzureApiRequest>  batch,
        string                 tenantId,
        int                    priority,
        string                 rootType,
        string?                rootVersion,
        IAzureApiRequestSource requestSource,
        IAzureApiRoutingPolicy routing,
        int                    maxBatchSize,
        Stopwatch              windowStopwatch,
        int                    windowMs,
        CancellationToken      ct)
    {
        // Zeitpunkt der letzten Aufnahme eines Requests in den Batch.
        // Wird bei jedem Add aktualisiert und dient als Referenz für das
        // Inaktivitäts-Timeout.
        var lastAddTime = windowStopwatch.ElapsedMilliseconds;

        while (batch.Count < maxBatchSize)
        {
            ct.ThrowIfCancellationRequested();

            // Zuerst versuchen wir, ohne Warten einen passenden Request zu finden.
            if (!TryDequeueMatching(
                    tenantId,
                    priority,
                    rootType,
                    rootVersion,
                    requestSource,
                    routing,
                    out var next))
            {
                // Kein passender Request direkt verfügbar.
                // Wenn kein Inaktivitätsfenster konfiguriert ist, brechen wir ab.
                if (windowMs <= 0)
                    break;

                // Verbleibende Zeit seit der letzten erfolgreichen Aufnahme bestimmen.
                var now          = windowStopwatch.ElapsedMilliseconds;
                var inactiveFor  = now - lastAddTime;
                var remainingMs  = windowMs - inactiveFor;

                if (remainingMs <= 0)
                    break;

                // Auf neue Requests warten – wird innerhalb des Inaktivitätsfensters
                // nichts geliefert, schließen wir den Batch.
                var waitSucceeded = requestSource
                    .WaitToReadAsync(TimeSpan.FromMilliseconds(remainingMs), ct)
                    .AsTask().GetAwaiter().GetResult();

                if (!waitSucceeded)
                    break;

                // Nach dem Wait einen erneuten Versuch unternehmen, einen passenden
                // Request zu peeken/dequeuen. Wenn es erneut nicht klappt, beenden.
                if (!TryDequeueMatching(
                        tenantId,
                        priority,
                        rootType,
                        rootVersion,
                        requestSource,
                        routing,
                        out next))
                {
                    break;
                }
            }

            // Passender Request gefunden → in den Batch aufnehmen und Zeitstempel aktualisieren.
            batch.Add(next);
            lastAddTime = windowStopwatch.ElapsedMilliseconds;
        }
    }

    /// <summary>
    /// Versucht, aus der Request-Quelle den nächsten für den aktuellen Batch passenden
    /// Request zu entnehmen:
    /// <list type="bullet">
    ///   <item><description>gleicher Tenant,</description></item>
    ///   <item><description>gleiche Priority,</description></item>
    ///   <item><description>gleicher ApiType,</description></item>
    ///   <item><description>gleiche Graph-Version (bei Graph),</description></item>
    ///   <item><description><see cref="AzureApiRequest.UseBatch"/> = true,</description></item>
    ///   <item><description>HTTP-Methode batch-fähig.</description></item>
    /// </list>
    /// </summary>
    private static bool TryDequeueMatching(
        string                 tenantId,
        int                    priority,
        string                 rootType,
        string?                rootVersion,
        IAzureApiRequestSource requestSource,
        IAzureApiRoutingPolicy routing,
        out AzureApiRequest    matched)
    {
        matched = null!;

        if (!requestSource.TryPeek(out var next))
            return false;

        // 1) Schnell raus, wenn UseBatch=false (kein Routing nötig)
        if (!next.UseBatch)
            return false;

        // 2) Schnell raus, wenn Tenant/Priority abweichen (kein Routing nötig)
        if (!string.Equals(next.TenantId, tenantId, StringComparison.Ordinal) ||
            next.Priority != priority)
            return false;

        // 3) HTTP-Methode muss batch-fähig sein.
        if (!IsBatchableHttpMethod(next.Method))
            return false;

        // 4) Routing-Informationen für den nächsten Request bestimmen
        var nextRoute = routing.Route(next.Url);

        // Gleicher API-Typ (Graph/Arm/...) – aktuell verwenden wir Batching nur für Graph.
        if (!string.Equals(nextRoute.ApiType, rootType, StringComparison.Ordinal))
            return false;

        // Bei Graph: Version (v1.0/beta) muss gleich sein.
        if (!string.Equals(rootVersion, nextRoute.GraphVersion, StringComparison.OrdinalIgnoreCase))
            return false;

        // Jetzt tatsächlich aus der Quelle entfernen.
        if (!requestSource.TryDequeue(out var consumed))
            return false;

        matched = consumed;
        return true;
    }
}