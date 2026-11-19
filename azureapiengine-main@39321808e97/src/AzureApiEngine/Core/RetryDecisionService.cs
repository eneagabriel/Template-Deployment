using System;

namespace AzureApiEngine;

/// <summary>
/// Kapselt alle Retry-bezogenen Entscheidungen der <see cref="AzureApiEngine"/>
/// auf Request-Ebene. Batching nutzt dieselbe Logik wie Single-Requests:
/// Batching ist ausschließlich eine HTTP-Optimierung, sämtliche
/// Retry-Entscheidungen werden strikt pro Request getroffen.
/// <para>
/// Diese Klasse verbindet die reine Policy-Konfiguration
/// (<see cref="AzureApiRetryPolicyConfig"/>) mit Request-spezifischen
/// Overrides (<see cref="AzureApiRequest.RetryCountOverride"/> und
/// <see cref="AzureApiRequest.RetryPolicyConfig"/>).
/// </para>
/// </summary>
internal sealed class RetryDecisionService
{
    private readonly AzureApiRetryPolicy    _retryPolicy;
    private readonly AzureApiEngineOptions  _options;

    /// <summary>
    /// Erstellt einen neuen <see cref="RetryDecisionService"/>.
    /// </summary>
    /// <param name="options">Globale Engine-Optionen der Instanz.</param>
    /// <param name="retryPolicy">Zentrale RetryPolicy der Engine.</param>
    public RetryDecisionService(
        AzureApiEngineOptions options,
        AzureApiRetryPolicy   retryPolicy)
    {
        _options     = options  ?? throw new ArgumentNullException(nameof(options));
        _retryPolicy = retryPolicy ?? throw new ArgumentNullException(nameof(retryPolicy));
    }

    /// <summary>
    /// Liefert die effektive Retry-Konfiguration für einen Request:
    /// per Request gesetzte Config hat Vorrang, ansonsten wird die
    /// globale <see cref="AzureApiEngineOptions.RetryPolicyConfig"/> verwendet.
    /// </summary>
    /// <param name="request">Der aktuelle Request.</param>
    public AzureApiRetryPolicyConfig GetEffectiveRetryConfig(AzureApiRequest request)
        => request.RetryPolicyConfig ?? _options.RetryPolicyConfig;

    /// <summary>
    /// Liefert die maximal zulässige Anzahl Versuche (inklusive Erstversuch)
    /// für einen Request aus Sicht der Retry-Policy.
    /// </summary>
    /// <param name="request">Der aktuelle Request.</param>
    /// <param name="config">Effektive Retry-Policy-Konfiguration.</param>
    /// <returns>Maximale Anzahl Versuche für diesen Request.</returns>
    public int GetMaxAttemptsForRequest(
        AzureApiRequest           request,
        AzureApiRetryPolicyConfig config)
    {
        if (request is null) throw new ArgumentNullException(nameof(request));
        if (config  is null) throw new ArgumentNullException(nameof(config));

        return _retryPolicy.GetMaxAttempts(request.RetryCountOverride, config);
    }

    /// <summary>
    /// Prüft für einen Request und Statuscode individuell, ob prinzipiell
    /// ein weiterer Versuch zulässig und sinnvoll ist.
    /// <para>
    /// Dabei werden sowohl Statuscode-Regeln als auch Request-Overrides
    /// berücksichtigt. Ein per-Request Override (<see cref="AzureApiRequest.RetryCountOverride"/>)
    /// darf einen Statuscode explizit „hochziehen“, auch wenn die globale
    /// Policy (Regeln/Defaults) nur einen Versuch vorsieht.
    /// </para>
    /// </summary>
    /// <param name="request">Der aktuelle Request.</param>
    /// <param name="statusCode">HTTP-Statuscode des letzten Versuchs.</param>
    /// <param name="config">Effektive Retry-Policy-Konfiguration.</param>
    /// <returns>
    /// <c>true</c>, wenn dieser Statuscode nach Policy und Override retrybar ist und
    /// die maximal zulässige Versuchszahl noch nicht erreicht wurde,
    /// andernfalls <c>false</c>.
    /// </returns>
    public bool ShouldRetryForStatusCode(
        AzureApiRequest           request,
        int                       statusCode,
        AzureApiRetryPolicyConfig config)
    {
        if (request is null) throw new ArgumentNullException(nameof(request));
        if (config  is null) throw new ArgumentNullException(nameof(config));

        // 1) Effektive maximale Versuche für diesen Request (inkl. Erstversuch)
        var maxAttemptsForThisRequest = _retryPolicy.GetMaxAttempts(
            request.RetryCountOverride,
            config);

        // Wenn nur ein Versuch erlaubt ist, gibt es niemals Retries.
        if (maxAttemptsForThisRequest <= 1)
            return false;

        // 2) Statuscode-Regel bestimmen (falls vorhanden).
        //    Über die Regel/Defaults kann ein Statuscode global „non-retrybar“ sein.
        var rule = _retryPolicy.TryGetRuleForStatusCode(statusCode, config);

        var baseMaxAttemptsForStatus = rule?.MaxAttempts ?? config.DefaultMaxAttempts;

        // a) Ohne per-Request-Override: wenn die Policy für diesen Statuscode
        //    effektiv nur 1 Versuch vorsieht, ist er nicht retrybar.
        if (request.RetryCountOverride is null && baseMaxAttemptsForStatus <= 1)
            return false;

        // b) Mit Override: Override darf MaxAttempts „hochziehen“ –
        //    damit wird der Statuscode retrybar, sofern wir das per-Request-Limit
        //    noch nicht erreicht haben.
        return request.InternalAttempt < maxAttemptsForThisRequest;
    }

    /// <summary>
    /// Prüft, ob eine Exception für einen Request als transient (retrybar)
    /// betrachtet wird und noch weitere Versuche zulässig sind.
    /// </summary>
    /// <param name="request">Der aktuelle Request.</param>
    /// <param name="exception">Die aufgetretene Exception.</param>
    /// <param name="config">Effektive Retry-Policy-Konfiguration.</param>
    /// <returns>
    /// <c>true</c>, wenn die Exception als transient betrachtet wird und
    /// die maximal zulässige Versuchszahl noch nicht erreicht wurde,
    /// andernfalls <c>false</c>.
    /// </returns>
    public bool ShouldRetryForException(
        AzureApiRequest           request,
        Exception                 exception,
        AzureApiRetryPolicyConfig config)
    {
        if (request   is null) throw new ArgumentNullException(nameof(request));
        if (exception is null) throw new ArgumentNullException(nameof(exception));
        if (config    is null) throw new ArgumentNullException(nameof(config));

        if (!AzureApiRetryPolicy.IsTransient(exception))
            return false;

        var maxAttemptsForThisRequest = _retryPolicy.GetMaxAttempts(
            request.RetryCountOverride,
            config);

        return request.InternalAttempt < maxAttemptsForThisRequest;
    }
}