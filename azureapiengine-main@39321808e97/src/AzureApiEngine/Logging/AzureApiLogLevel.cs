namespace AzureApiEngine.Logging;

/// <summary>
/// Steuert, welche Log-Ereignisse an Observer weitergegeben werden.
/// Angelehnt an Microsoft.Extensions.Logging.LogLevel:
/// je niedriger der Wert, desto mehr Logs.
/// </summary>
public enum AzureApiLogLevel
{
    /// <summary>
    /// Alle Logs (feinste Stufe, entspricht Trace).
    /// </summary>
    Trace = 0,

    /// <summary>
    /// Debug-Informationen für Diagnosezwecke.
    /// </summary>
    Debug = 1,

    /// <summary>
    /// Normale Informationsmeldungen.
    /// </summary>
    Information = 2,

    /// <summary>
    /// Potenzielle Probleme / ungewöhnliche Situationen.
    /// </summary>
    Warning = 3,

    /// <summary>
    /// Fehler, nach denen die Anwendung weiterlaufen kann.
    /// </summary>
    Error = 4,

    /// <summary>
    /// Schwere Fehler, die das System oder den Request ernsthaft beeinträchtigen.
    /// </summary>
    Critical = 5,

    /// <summary>
    /// Logging deaktiviert (keine Ereignisse).
    /// </summary>
    None = 6
}