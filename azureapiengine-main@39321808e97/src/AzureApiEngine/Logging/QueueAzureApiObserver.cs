using System;
using System.Collections.Concurrent;

namespace AzureApiEngine.Logging;

/// <summary>
/// Observer-Implementierung, die generische Log-Ereignisse in eine
/// <see cref="BlockingCollection{T}"/> von <see cref="AzureApiLogEvent"/> schreibt.
/// Ideal, um in PowerShell oder anderen Hosts Events asynchron zu konsumieren.
/// </summary>
public sealed class QueueAzureApiObserver : IAzureApiObserver, IDisposable
{
    private readonly BlockingCollection<AzureApiLogEvent> _queue = new();

    /// <summary>
    /// Thread-sichere Queue aller Log-Ereignisse.
    /// In PowerShell: <c>$observer.Events.GetConsumingEnumerable()</c>.
    /// </summary>
    public BlockingCollection<AzureApiLogEvent> Events => _queue;

    /// <summary>
    /// Fügt ein neues Log-Event mit den angegebenen Parametern in die Queue ein.
    /// </summary>
    /// <param name="level">Loglevel des Events.</param>
    /// <param name="kind">Art des Events (RequestCompleted, Throttle, ...).</param>
    /// <param name="message">Log-Nachricht.</param>
    /// <param name="requestId">Optionale RequestId zur Korrelation.</param>
    /// <param name="exception">Optionale Exception für Fehler-Events.</param>
    /// <param name="subSource">Optionale feinere Quelle (z.B. "Worker-3").</param>
    /// <param name="tenantId">Optionale TenantId (GUID-String).</param>
    public void Log(
        AzureApiLogLevel     level,
        AzureApiLogEventKind kind,
        string               message,
        string?              requestId = null,
        Exception?           exception = null,
        string?              subSource = null,
        string?              tenantId  = null)
    {
        _queue.Add(new AzureApiLogEvent(
            DateTimeOffset.UtcNow,
            level,
            kind,
            message,
            requestId,
            exception,
            subSource,
            tenantId));
    }

    /// <summary>
    /// Signalisiert, dass keine weiteren Ereignisse mehr produziert werden.
    /// </summary>
    public void Complete() => _queue.CompleteAdding();

    /// <summary>
    /// Markiert die Queue als abgeschlossen und gibt Ressourcen frei.
    /// </summary>
    public void Dispose()
    {
        _queue.CompleteAdding();
        _queue.Dispose();
    }
}