using System;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Kapselt die Auswertung von Throttling-Ereignissen und deren Auswirkungen
/// auf CircuitBreaker und Engine-Metriken.
/// </summary>
internal sealed class AzureApiThrottlePolicy
{
    private readonly ThrottlePolicy         _historyPolicy;
    private readonly AzureApiEngineOptions  _options;
    private readonly IAzureApiObserver?     _observer;
    private readonly Func<string, string, CircuitBreaker> _breakerFactory;

    /// <summary>
    /// Erstellt eine neue <see cref="AzureApiThrottlePolicy"/>-Instanz.
    /// </summary>
    /// <param name="options">Engine-Optionen (enthält z.B. ThrottleStrongThresholdSeconds).</param>
    /// <param name="observer">Optionaler Observer für Throttle-/Circuit-Logs.</param>
    /// <param name="breakerFactory">
    /// Factory-Funktion zur Ermittlung eines CircuitBreakers anhand TenantId und ApiType.
    /// </param>
    public AzureApiThrottlePolicy(
        AzureApiEngineOptions                options,
        IAzureApiObserver?                   observer,
        Func<string, string, CircuitBreaker> breakerFactory)
    {
        _options        = options ?? throw new ArgumentNullException(nameof(options));
        _observer       = observer;
        _breakerFactory = breakerFactory ?? throw new ArgumentNullException(nameof(breakerFactory));

        // Standard: 5 Minuten Fenster, ab 5 Throttles "stark gedrosselt".
        _historyPolicy = new ThrottlePolicy(windowSeconds: 300, countThreshold: 5);
    }

    /// <summary>
    /// Bewertet einen beobachteten Throttle-Delay und belastet ggf. den CircuitBreaker,
    /// wenn im aktuellen Fenster "starkes" Throttling vorliegt.
    /// </summary>
    /// <param name="tenantId">Tenant, für den das Throttling auftrat.</param>
    /// <param name="apiType">API-Typ (z.B. "Graph", "Arm").</param>
    /// <param name="delay">Verwendeter Delay (z.B. aus Retry-After oder Backoff).</param>
    public void EvaluateOnThrottle(
        string   tenantId,
        string   apiType,
        TimeSpan delay)
    {
        var seconds = (int)delay.TotalSeconds;
        if (seconds < _options.ThrottleStrongThresholdSeconds)
            return;

        var key = $"{tenantId}::{apiType}";
        _historyPolicy.RecordThrottle(key);

        if (_historyPolicy.IsHeavilyThrottled(key))
        {
            var breaker = _breakerFactory(tenantId, apiType);
            breaker.OnFailure();

        _observer?.Warn(
            AzureApiLogEventKind.Throttle,
            $"Heavy throttling detected (ApiType={apiType}, Delay={seconds}s); circuit breaker failure recorded.",
            subSource: "ThrottlePolicy",
            tenantId: tenantId);
        }
    }
}