using System;

namespace AzureApiEngine.Logging;

/// <summary>
/// Observer, der anhand eines minimalen Loglevels filtert,
/// welche Ereignisse an einen inneren <see cref="IAzureApiObserver"/>
/// weitergereicht werden.
/// </summary>
public sealed class LogLevelAzureApiObserver : IAzureApiObserver
{
    private readonly IAzureApiObserver _inner;
    private readonly AzureApiLogLevel  _minLevel;

    /// <summary>
    /// Erstellt einen neuen <see cref="LogLevelAzureApiObserver"/>.
    /// </summary>
    /// <param name="inner">
    /// Innerer Observer, der die eigentliche Ausgabe/Weiterverarbeitung übernimmt.
    /// </param>
    /// <param name="minLevel">
    /// Minimaler Loglevel. Alle Events mit <paramref name="minLevel"/> oder höher
    /// werden durchgelassen; Events darunter werden verworfen.
    /// </param>
    public LogLevelAzureApiObserver(IAzureApiObserver inner, AzureApiLogLevel minLevel)
    {
        _inner    = inner ?? throw new ArgumentNullException(nameof(inner));
        _minLevel = minLevel;
    }

    /// <summary>
    /// Wendet die Loglevel-Filterung an und delegiert ggf. an den inneren Observer.
    /// </summary>
    /// <param name="level">Level des Events (Trace/Debug/Information/...).</param>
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
        // Wenn Logging vollständig deaktiviert wurde oder das Level
        // unterhalb der Mindestschwelle liegt, Event verwerfen.
        if (_minLevel == AzureApiLogLevel.None || level < _minLevel)
            return;

        // Event weiterreichen, da Level >= Mindestlevel.
        _inner.Log(level, kind, message, requestId, exception, subSource, tenantId);
    }
}