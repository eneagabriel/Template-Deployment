using System;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Zustände eines CircuitBreakers.
/// </summary>
public enum CircuitState
{
    /// <summary>Normaler Betrieb, Requests werden zugelassen.</summary>
    Closed,

    /// <summary>Requests werden blockiert, bis das Open-Intervall abgelaufen ist.</summary>
    Open,

    /// <summary>Probe-Zustand: einzelne Requests werden zugelassen, um Recovery zu prüfen.</summary>
    HalfOpen
}

/// <summary>
/// Thread-sicherer Circuit Breaker mit CLOSED → OPEN → HALFOPEN → CLOSED.
/// Meldet State-Änderungen an einen Observer.
/// </summary>
internal sealed class CircuitBreaker
{
    private readonly object _sync             = new();
    private readonly int    _failureThreshold;
    private readonly int    _successThreshold;
    private readonly int    _openSeconds;

    private readonly IAzureApiObserver? _observer;
    private readonly string             _breakerKey;

    private int            _failureCount;
    private int            _successCount;
    private DateTimeOffset _openUntil = DateTimeOffset.UtcNow;
    private CircuitState   _state     = CircuitState.Closed;

    /// <summary>
    /// Erstellt einen CircuitBreaker.
    /// </summary>
    /// <param name="breakerKey">Logischer Schlüssel, z. B. "tenantId::Graph".</param>
    /// <param name="observer">Optionaler Observer für State-Änderungen.</param>
    /// <param name="failureThreshold">Fehleranzahl bis zum Öffnen (min. 1).</param>
    /// <param name="successThreshold">Erfolgsanzahl in HALFOPEN bis zum Schließen (min. 1).</param>
    /// <param name="openSeconds">
    /// Dauer des OPEN-Zustands (Sekunden). 0 bedeutet „keine Verzögerung“ – 
    /// der nächste AllowRequest-Aufruf geht direkt in den HALFOPEN-Zustand.
    /// </param>
    public CircuitBreaker(
        string             breakerKey,
        IAzureApiObserver? observer,
        int failureThreshold = 8,
        int successThreshold = 3,
        int openSeconds      = 30)
    {
        if (failureThreshold <= 0) throw new ArgumentOutOfRangeException(nameof(failureThreshold));
        if (successThreshold <= 0) throw new ArgumentOutOfRangeException(nameof(successThreshold));
        if (openSeconds < 0)      throw new ArgumentOutOfRangeException(nameof(openSeconds));

        _breakerKey       = breakerKey;
        _observer         = observer;
        _failureThreshold = failureThreshold;
        _successThreshold = successThreshold;
        _openSeconds      = openSeconds;
    }

    /// <summary>Aktueller Zustand des Breakers.</summary>
    public CircuitState State
    {
        get { lock (_sync) return _state; }
    }

    /// <summary>Zeitpunkt, bis zu dem der Breaker im Zustand Open bleiben soll.</summary>
    public DateTimeOffset OpenUntil
    {
        get { lock (_sync) return _openUntil; }
    }

    /// <summary>Aktuelle Fehleranzahl seit letzter Rücksetzung.</summary>
    public int FailureCount
    {
        get { lock (_sync) return _failureCount; }
    }

    /// <summary>
    /// Prüft, ob ein Request aktuell zugelassen wird.
    /// </summary>
    /// <returns><c>true</c>, wenn der Request zugelassen wird, sonst <c>false</c>.</returns>
    public bool AllowRequest()
    {
        lock (_sync)
        {
            switch (_state)
            {
                case CircuitState.Open:
                    if (DateTimeOffset.UtcNow < _openUntil)
                        return false;

                    // Open-Zeit abgelaufen oder 0 → Probe-Phase HALFOPEN
                    SetState(CircuitState.HalfOpen);
                    _successCount = 0;
                    return true;

                default:
                    return true;
            }
        }
    }

    /// <summary>
    /// Muss nach einem erfolgreichen Request aufgerufen werden.
    /// </summary>
    public void OnSuccess()
    {
        lock (_sync)
        {
            switch (_state)
            {
                case CircuitState.HalfOpen:
                    if (++_successCount >= _successThreshold)
                    {
                        _failureCount = 0;
                        _successCount = 0;
                        SetState(CircuitState.Closed);
                    }
                    break;

                case CircuitState.Closed:
                    _failureCount = 0;
                    break;
            }
        }
    }

    /// <summary>
    /// Muss nach einem fehlgeschlagenen Request aufgerufen werden.
    /// </summary>
    public void OnFailure()
    {
        lock (_sync)
        {
            switch (_state)
            {
                case CircuitState.HalfOpen:
                    // Bereits in Probephase → erneut Öffnen
                    TripOpen();
                    break;

                case CircuitState.Closed:
                    if (++_failureCount >= _failureThreshold)
                        TripOpen();
                    break;

                case CircuitState.Open:
                    // Deadline bei weiterem Fehler verlängern.
                    _openUntil = DateTimeOffset.UtcNow.AddSeconds(_openSeconds);
                    break;
            }
        }
    }

    private void TripOpen()
    {
        _failureCount = 0;
        _successCount = 0;
        _openUntil    = DateTimeOffset.UtcNow.AddSeconds(_openSeconds);
        SetState(CircuitState.Open);
    }

    /// <summary>
    /// Extrahiert die TenantId (falls vorhanden) aus dem BreakerKey "tenantId::ApiType".
    /// </summary>
    private string? GetTenantIdFromBreakerKey()
    {
        var idx = _breakerKey.IndexOf("::", StringComparison.Ordinal);
        if (idx <= 0)
            return null;

        var tenantPart = _breakerKey.Substring(0, idx);
        return string.IsNullOrWhiteSpace(tenantPart) ? null : tenantPart;
    }

    /// <summary>
    /// Setzt den Zustand und meldet die Änderung an den Observer.
    /// </summary>
    private void SetState(CircuitState newState)
    {
        if (_state == newState) return;

        var oldState = _state;
        _state = newState;

        var tenantId = GetTenantIdFromBreakerKey();

        var message = newState == CircuitState.Open
            ? $"Breaker={_breakerKey} StateChanged {oldState}->{newState} OpenUntil={_openUntil:O}"
            : $"Breaker={_breakerKey} StateChanged {oldState}->{newState}";

        if (newState == CircuitState.Open)
        {
            _observer?.Warn(
                AzureApiLogEventKind.CircuitState,
                message,
                tenantId: tenantId);
        }
        else
        {
            _observer?.Info(
                AzureApiLogEventKind.CircuitState,
                message,
                tenantId: tenantId);
        }
    }
}