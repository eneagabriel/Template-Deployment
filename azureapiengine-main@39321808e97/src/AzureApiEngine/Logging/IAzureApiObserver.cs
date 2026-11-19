using System;

namespace AzureApiEngine.Logging;

/// <summary>
/// Beobachter-Schnittstelle für Ereignisse der <see cref="AzureApiEngine.AzureApiEngine"/>.
/// Ermöglicht Logging, Monitoring oder Telemetrie.
/// </summary>
public interface IAzureApiObserver
{
    /// <summary>
    /// Generischer Log-Callback.
    /// </summary>
    /// <param name="level">Loglevel (Trace/Debug/Information/Warning/Error/Critical).</param>
    /// <param name="kind">Art des Events (RequestCompleted, Throttle, Generic, ...).</param>
    /// <param name="message">Menschlich lesbare Nachricht.</param>
    /// <param name="requestId">Optionale RequestId zur Korrelation.</param>
    /// <param name="exception">Optionale Exception für Fehler-Events.</param>
    /// <param name="subSource">
    /// Optionale feingranulare Quelle (z. B. "Worker-3", "PagingStep").
    /// Wird, falls vorhanden, als "[subSource]" an den Anfang der Nachricht gestellt.
    /// </param>
    /// <param name="tenantId">
    /// Optionale TenantId (GUID-String), die dem Log-Event zugeordnet werden soll.
    /// </param>
    void Log(
        AzureApiLogLevel     level,
        AzureApiLogEventKind kind,
        string               message,
        string?              requestId = null,
        Exception?           exception = null,
        string?              subSource = null,
        string?              tenantId  = null);
}