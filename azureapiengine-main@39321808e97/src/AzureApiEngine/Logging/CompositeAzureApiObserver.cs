using System;
using System.Collections.Generic;

namespace AzureApiEngine.Logging;

/// <summary>
/// Observer, der eingehende Log-Events an mehrere innere
/// <see cref="IAzureApiObserver"/>-Instanzen weiterleitet.
/// Ermöglicht z.B. gleichzeitiges Console- und Queue-Logging.
/// </summary>
public sealed class CompositeAzureApiObserver : IAzureApiObserver
{
    private readonly List<IAzureApiObserver> _observers = new();

    /// <summary>
    /// Erstellt einen neuen <see cref="CompositeAzureApiObserver"/> mit einer
    /// optionalen Liste initialer innerer Observer.
    /// </summary>
    /// <param name="observers">Optionale Startmenge innerer Observer.</param>
    public CompositeAzureApiObserver(params IAzureApiObserver[] observers)
    {
        if (observers is not null)
            _observers.AddRange(observers);
    }

    /// <summary>
    /// Ersetzt die aktuell registrierten inneren Observer durch die
    /// angegebene Liste.
    /// </summary>
    /// <param name="observers">Neue Menge innerer Observer.</param>
    public void SetObservers(params IAzureApiObserver[] observers)
    {
        _observers.Clear();
        if (observers is not null)
            _observers.AddRange(observers);
    }

    /// <summary>
    /// Liefert eine Momentaufnahme der aktuell registrierten inneren Observer.
    /// </summary>
    public IAzureApiObserver[] GetInnerObservers() => _observers.ToArray();

    /// <summary>
    /// Leitet das Log-Event an alle inneren Observer weiter.
    /// </summary>
    /// <param name="level">Level des Events (Trace/Debug/Information/... ).</param>
    /// <param name="kind">Art des Events (RequestCompleted, Throttle, ...).</param>
    /// <param name="message">Log-Nachricht.</param>
    /// <param name="requestId">Optionale RequestId zur Korrelation.</param>
    /// <param name="exception">Optionale Exception.</param>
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
        foreach (var o in _observers)
            o.Log(level, kind, message, requestId, exception, subSource, tenantId);
    }
}