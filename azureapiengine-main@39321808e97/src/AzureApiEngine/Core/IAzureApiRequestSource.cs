using System.Threading;
using System.Threading.Tasks;

namespace AzureApiEngine;

/// <summary>
/// Abstraktion einer Request-Quelle für die AzureApiEngine.
/// Ermöglicht unterschiedliche Implementierungen (z.B. Priority-Queue),
/// die von WorkerLoop und BatchBuilder gemeinsam genutzt werden.
/// </summary>
internal interface IAzureApiRequestSource
{
    /// <summary>
    /// Wartet, bis Requests zum Lesen verfügbar sind.
    /// </summary>
    /// <param name="ct">CancellationToken für den Wartevorgang.</param>
    /// <returns>
    /// true, wenn Daten gelesen werden können; false, wenn die Quelle beendet wurde.
    /// </returns>
    ValueTask<bool> WaitToReadAsync(CancellationToken ct);

    /// <summary>
    /// Wartet mit einem Timeout darauf, dass Requests zum Lesen verfügbar sind.
    /// </summary>
    /// <param name="timeout">
    /// Maximale Wartezeit. Ist der Timeout abgelaufen, ohne dass neue Requests
    /// verfügbar wurden, wird false zurückgegeben.
    /// </param>
    /// <param name="ct">CancellationToken für den Wartevorgang.</param>
    /// <returns>
    /// true, wenn innerhalb des Timeouts Requests verfügbar wurden; false,
    /// wenn entweder der Timeout abgelaufen ist oder die Quelle abgeschlossen wurde.
    /// </returns>
    ValueTask<bool> WaitToReadAsync(TimeSpan timeout, CancellationToken ct);

    /// <summary>
    /// Versucht, den nächsten Request mit höchster Priorität aus der Quelle zu entnehmen.
    /// </summary>
    /// <param name="request">Ausgegebener Request.</param>
    /// <returns>true, wenn ein Request geliefert werden konnte; andernfalls false.</returns>
    bool TryDequeue(out AzureApiRequest request);

    /// <summary>
    /// Versucht, den nächsten Request (gleiche Sicht wie TryDequeue) nur zu inspizieren,
    /// ohne ihn zu entfernen. Dient z.B. dem BatchBuilder für Lookahead.
    /// </summary>
    /// <param name="request">Peek-Request.</param>
    /// <returns>true, wenn ein Request verfügbar ist; andernfalls false.</returns>
    bool TryPeek(out AzureApiRequest request);

    /// <summary>
    /// Aktuelle Anzahl der Requests in der Quelle (inklusive gepufferter Elemente).
    /// </summary>
    int Count { get; }
}