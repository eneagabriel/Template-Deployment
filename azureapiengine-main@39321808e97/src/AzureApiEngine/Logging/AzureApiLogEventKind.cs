namespace AzureApiEngine.Logging;

/// <summary>
/// Typ/Kategorie eines Log-Events (z.B. Request, Throttle, CircuitState, Identity).
/// </summary>
public enum AzureApiLogEventKind
{
    /// <summary>
    /// Generische Ereignisse ohne spezifische Kategorie.
    /// Sollte möglichst selten verwendet werden.
    /// </summary>
    Generic = 0,

    /// <summary>
    /// Abgeschlossener Request (Ergebnis eines HTTP-Aufrufs).
    /// </summary>
    Request = 1,

    /// <summary>
    /// Throttling-Situation (z. B. 429/503 mit Delay).
    /// </summary>
    Throttle = 2,

    /// <summary>
    /// Unerwartete Ausnahme (Exception) im Engine-Kontext,
    /// z.B. Fehler in Worker-Loop oder HTTP-Ausführung.
    /// </summary>
    Exception = 3,

    /// <summary>
    /// Diagnose-/Detail-Log (intern, prozessbezogen, nicht direkt fachlich).
    /// </summary>
    Diagnostic = 4,

    /// <summary>
    /// Änderung des CircuitBreaker-Zustands.
    /// </summary>
    CircuitState = 5,

    /// <summary>
    /// Identity-bezogene Ereignisse, z. B. Tenant-Registrierung oder
    /// Erwerb bzw. Aktualisierung von Tokens im <see cref="TokenIsolationStore"/>.
    /// </summary>
    Identity = 6,

    /// <summary>
    /// Engine-Lifecycle (Start/Stop/Dispose/etc.).
    /// </summary>
    EngineLifecycle = 7,

    /// <summary>
    /// Routing-bezogene Logs.
    /// </summary>
    Routing = 8,

    /// <summary>
    /// Paging-bezogene Logs (NextLink/Continuation).
    /// </summary>
    Paging = 9
}