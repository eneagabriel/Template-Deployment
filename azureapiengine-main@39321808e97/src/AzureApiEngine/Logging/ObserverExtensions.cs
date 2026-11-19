using System;

namespace AzureApiEngine.Logging;

/// <summary>
/// Komfort-Erweiterungen für <see cref="IAzureApiObserver"/>, um
/// Logs mit verschiedenen Loglevels und Event-Kategorien konsistent
/// zu schreiben.
/// </summary>
public static class ObserverExtensions
{
    /// <summary>
    /// Loggt ein Trace-Event (feinste Stufe, sehr detailliert).
    /// </summary>
    /// <param name="observer">Observer-Instanz (kann null sein).</param>
    /// <param name="kind">Event-Kategorie (z.B. Generic, Routing, Paging).</param>
    /// <param name="message">Log-Nachricht.</param>
    /// <param name="requestId">Optionale RequestId zur Korrelation.</param>
    /// <param name="subSource">Optionale feinere Quelle (z.B. "Worker-3").</param>
    /// <param name="tenantId">Optionale TenantId (GUID-String).</param>
    public static void Trace(
        this IAzureApiObserver? observer,
        AzureApiLogEventKind    kind,
        string                  message,
        string?                 requestId = null,
        string?                 subSource = null,
        string?                 tenantId  = null)
        => observer?.Log(AzureApiLogLevel.Trace, kind, message, requestId, null, subSource, tenantId);

    /// <summary>
    /// Loggt ein Debug-Event (Diagnoseinformationen).
    /// </summary>
    /// <param name="observer">Observer-Instanz (kann null sein).</param>
    /// <param name="kind">Event-Kategorie, meist <see cref="AzureApiLogEventKind.Diagnostic"/> oder Generic.</param>
    /// <param name="message">Log-Nachricht.</param>
    /// <param name="requestId">Optionale RequestId zur Korrelation.</param>
    /// <param name="subSource">Optionale feinere Quelle (z.B. "Worker-3").</param>
    /// <param name="tenantId">Optionale TenantId (GUID-String).</param>
    public static void Debug(
        this IAzureApiObserver? observer,
        AzureApiLogEventKind    kind,
        string                  message,
        string?                 requestId = null,
        string?                 subSource = null,
        string?                 tenantId  = null)
        => observer?.Log(AzureApiLogLevel.Debug, kind, message, requestId, null, subSource, tenantId);

    /// <summary>
    /// Loggt ein Info-Event (normale Status-/Informationsmeldungen).
    /// </summary>
    /// <param name="observer">Observer-Instanz (kann null sein).</param>
    /// <param name="kind">Event-Kategorie (z.B. RequestCompleted, TokenAcquired).</param>
    /// <param name="message">Log-Nachricht.</param>
    /// <param name="requestId">Optionale RequestId zur Korrelation.</param>
    /// <param name="subSource">Optionale feinere Quelle.</param>
    /// <param name="tenantId">Optionale TenantId (GUID-String).</param>
    public static void Info(
        this IAzureApiObserver? observer,
        AzureApiLogEventKind    kind,
        string                  message,
        string?                 requestId = null,
        string?                 subSource = null,
        string?                 tenantId  = null)
        => observer?.Log(AzureApiLogLevel.Information, kind, message, requestId, null, subSource, tenantId);

    /// <summary>
    /// Loggt ein Warning-Event (ungewöhnliche, potenziell problematische Situation).
    /// </summary>
    /// <param name="observer">Observer-Instanz (kann null sein).</param>
    /// <param name="kind">Event-Kategorie (z.B. Throttle, CircuitStateChanged).</param>
    /// <param name="message">Log-Nachricht.</param>
    /// <param name="requestId">Optionale RequestId zur Korrelation.</param>
    /// <param name="subSource">Optionale feinere Quelle.</param>
    /// <param name="tenantId">Optionale TenantId (GUID-String).</param>
    public static void Warn(
        this IAzureApiObserver? observer,
        AzureApiLogEventKind    kind,
        string                  message,
        string?                 requestId = null,
        string?                 subSource = null,
        string?                 tenantId  = null)
        => observer?.Log(AzureApiLogLevel.Warning, kind, message, requestId, null, subSource, tenantId);

    /// <summary>
    /// Loggt ein Error-Event (Fehler, nach denen die Engine weiterlaufen kann).
    /// </summary>
    /// <param name="observer">Observer-Instanz (kann null sein).</param>
    /// <param name="message">Fehlerbeschreibung.</param>
    /// <param name="exception">Die zugehörige Exception.</param>
    /// <param name="requestId">Optionale RequestId zur Korrelation.</param>
    /// <param name="subSource">Optionale feinere Quelle (z.B. "ExecuteSingleAsyncInternal").</param>
    /// <param name="tenantId">Optionale TenantId (GUID-String).</param>
    public static void Error(
        this IAzureApiObserver? observer,
        string                  message,
        Exception               exception,
        string?                 requestId = null,
        string?                 subSource = null,
        string?                 tenantId  = null)
        => observer?.Log(
            AzureApiLogLevel.Error,
            AzureApiLogEventKind.Exception,
            message,
            requestId,
            exception,
            subSource,
            tenantId);

    /// <summary>
    /// Loggt ein Critical-Event (schwerwiegender Fehler).
    /// </summary>
    /// <param name="observer">Observer-Instanz (kann null sein).</param>
    /// <param name="message">Fehlerbeschreibung.</param>
    /// <param name="exception">Die zugehörige Exception.</param>
    /// <param name="requestId">Optionale RequestId zur Korrelation.</param>
    /// <param name="subSource">Optionale feinere Quelle.</param>
    /// <param name="tenantId">Optionale TenantId (GUID-String).</param>
    public static void Critical(
        this IAzureApiObserver? observer,
        string                  message,
        Exception               exception,
        string?                 requestId = null,
        string?                 subSource = null,
        string?                 tenantId  = null)
        => observer?.Log(
            AzureApiLogLevel.Critical,
            AzureApiLogEventKind.Exception,
            message,
            requestId,
            exception,
            subSource,
            tenantId);
}