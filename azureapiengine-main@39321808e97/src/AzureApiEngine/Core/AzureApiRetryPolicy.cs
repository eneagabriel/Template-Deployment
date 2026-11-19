using System;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Zentraler Retry-Policy-Executor der <see cref="AzureApiEngine"/>.
/// <para>
/// Diese Klasse kapselt die gesamte Retry-Logik der Engine:
/// </para>
/// <list type="bullet">
///   <item><description>
///     Ermittlung der effektiven maximalen Versuchszahl pro Request:
///     <see cref="GetMaxAttempts"/> (Request-Override &gt; Rules &gt; DefaultMaxAttempts).
///   </description></item>
///   <item><description>
///     Entscheidung, ob ein HTTP-Statuscode retrybar ist – in Kombination mit
///     <see cref="RetryDecisionService"/> und der effektiven MaxAttempts-Konfiguration.
///   </description></item>
///   <item><description>
///     Entscheidung, ob eine Exception als transient (wiederholbar) gilt:
///     <see cref="IsRetryableException"/> / <see cref="IsTransient"/>.
///   </description></item>
///   <item><description>
///     Berechnung eines Retry-Delays für Statuscodes und Exceptions, inkl.
///     <c>Retry-After</c>, optionalem <see cref="AzureApiRetryPolicyConfig.DelayProvider"/>,
///     exponentiellem Backoff + Jitter und konsequenter Anwendung von
///     Minimal-Delays (Request-Overrides, Statuscode-Regeln, globale Defaults).
///   </description></item>
///   <item><description>
///     Ausführung des Delays via <see cref="ApplyDelayAsync"/>, inkl. Logging.
///   </description></item>
/// </list>
/// <para>
/// Wichtige Garantien:
/// </para>
/// <list type="bullet">
///   <item><description>
///     <b>MinDelaySeconds ist immer ein Minimum</b>: egal ob aus Request-Override,
///     Statuscode-Regel oder Default – der effektive Delay ist niemals kleiner
///     als der größte dieser Mindestwerte. Das gilt auch dann, wenn ein
///     <c>Retry-After</c>-Header kleiner ist.
///   </description></item>
///   <item><description>
///     <b>Statuscode-Regeln werden konsistent verwendet</b>: sie beeinflussen sowohl,
///     ob ein Statuscode retrybar ist, als auch die Delay-Berechnung.
///   </description></item>
///   <item><description>
///     <b>DelayProvider hat höchste Priorität</b>: wenn gesetzt und ein nicht-null
///     <see cref="TimeSpan"/> zurückgibt, bestimmt er den Basis-Delay (vor
///     Minimal-Delays) sowohl für Statuscodes als auch für Exceptions.
///   </description></item>
/// </list>
/// </summary>
internal sealed class AzureApiRetryPolicy
{
    private readonly AzureApiEngineOptions _options;
    private readonly IAzureApiObserver?    _observer;

    /// <summary>
    /// Erstellt eine neue <see cref="AzureApiRetryPolicy"/>-Instanz.
    /// </summary>
    /// <param name="options">Engine-Optionen (für Logging und Profil-Defaults).</param>
    /// <param name="observer">Optionaler Observer für Retry-bezogene Logs.</param>
    public AzureApiRetryPolicy(
        AzureApiEngineOptions options,
        IAzureApiObserver?    observer)
    {
        _options  = options ?? throw new ArgumentNullException(nameof(options));
        _observer = observer;
    }

    /// <summary>
    /// Berechnet den Delay für einen Retry aufgrund eines HTTP-Statuscodes.
    /// <para>
    /// Logik:
    /// </para>
    /// <list type="number">
    ///   <item><description>
    ///     Wenn <see cref="AzureApiRetryPolicyConfig.DelayProvider"/> gesetzt ist und
    ///     einen Wert liefert, wird dieser als Basis-Delay verwendet.
    ///   </description></item>
    ///   <item><description>
    ///     Wenn kein DelayProvider gesetzt ist:
    ///     <list type="bullet">
    ///       <item><description>
    ///         Wenn ein <c>Retry-After</c>-Header (Delta) vorhanden und &gt; 0 ist,
    ///         wird er als Basis-Delay verwendet.
    ///       </description></item>
    ///       <item><description>
    ///         Andernfalls wird ein exponentielles Backoff mit Jitter
    ///         berechnet: <see cref="ComputeBaseBackoffDelay"/>.
    ///       </description></item>
    ///     </list>
    ///   </description></item>
    ///   <item><description>
    ///     Anschließend werden alle MinDelay-Quellen angewendet:
    ///     Request-Override &gt; Statuscode-Regel &gt; globale Defaults.
    ///     Der effektive Delay ist mindestens so groß wie der größte
    ///     dieser Mindestwerte.
    ///   </description></item>
    /// </list>
    /// </summary>
    /// <param name="response">HTTP-Antwort.</param>
    /// <param name="attempt">Aktueller Versuch (1-basiert).</param>
    /// <param name="perRequestSeconds">
    /// Optionaler Mindestdelay (Sekunden) nur für diesen Request.
    /// </param>
    /// <param name="config">Globale/effektive Retry-Policy-Konfiguration.</param>
    /// <returns>Der effektiv zu verwendende Delay.</returns>
    public TimeSpan GetRetryDelayForResponse(
        HttpResponseMessage      response,
        int                      attempt,
        int?                     perRequestSeconds,
        AzureApiRetryPolicyConfig config)
    {
        if (response is null) throw new ArgumentNullException(nameof(response));
        if (config   is null) throw new ArgumentNullException(nameof(config));

        var statusCode = (int)response.StatusCode;
        var rule       = GetRuleForStatusCode(statusCode, config);

        // 1) Custom DelayProvider hat höchste Priorität.
        if (config.DelayProvider is not null)
        {
            var custom = config.DelayProvider(attempt, null);
            if (custom is not null)
                return ApplyMinDelay(custom.Value, perRequestSeconds, config, rule);
        }

        // 2) Retry-After (Delta) als Basis, wenn vorhanden.
        TimeSpan? retryAfter = null;
        if (response.Headers.RetryAfter?.Delta is { } delta && delta > TimeSpan.Zero)
        {
            retryAfter = delta;
        }

        // 3) Fallback: generische Statuscode-Backoff-Logik.
        var baseline = retryAfter ?? ComputeBaseBackoffDelay(attempt);

        // 4) MinDelays anwenden (Request, Rule, Default).
        return ApplyMinDelay(baseline, perRequestSeconds, config, rule);
    }

    /// <summary>
    /// Berechnet den Delay für einen Retry aufgrund einer Exception.
    /// <para>
    /// Logik:
    /// </para>
    /// <list type="number">
    ///   <item><description>
    ///     Wenn <see cref="AzureApiRetryPolicyConfig.DelayProvider"/> gesetzt ist
    ///     und einen Wert liefert, wird dieser als Basis-Delay verwendet.
    ///   </description></item>
    ///   <item><description>
    ///     Andernfalls wird ein exponentielles Backoff mit Jitter
    ///     berechnet: <see cref="ComputeBaseBackoffDelay"/>.
    ///   </description></item>
    ///   <item><description>
    ///     Anschließend werden MinDelays aus Request-Override und
    ///     Default-Konfiguration angewendet (Statuscode-Regeln sind hier nicht relevant).
    ///   </description></item>
    /// </list>
    /// </summary>
    /// <param name="ex">Exception (z.B. <see cref="HttpRequestException"/>).</param>
    /// <param name="attempt">Aktueller Versuch (1-basiert).</param>
    /// <param name="perRequestSeconds">
    /// Optionaler Mindestdelay (Sekunden) nur für diesen Request.
    /// </param>
    /// <param name="config">Globale/effektive Retry-Policy-Konfiguration.</param>
    /// <returns>Der effektiv zu verwendende Delay.</returns>
    public TimeSpan GetRetryDelayForException(
        Exception                 ex,
        int                       attempt,
        int?                      perRequestSeconds,
        AzureApiRetryPolicyConfig config)
    {
        if (config is null) throw new ArgumentNullException(nameof(config));

        // 1) Custom DelayProvider (Exception-Kontext)
        if (config.DelayProvider is not null)
        {
            var custom = config.DelayProvider(attempt, ex);
            if (custom is not null)
                return ApplyMinDelay(custom.Value, perRequestSeconds, config, rule: null);
        }

        // 2) Basis: exponentielles Backoff + Jitter
        var delay = ComputeBaseBackoffDelay(attempt);

        // 3) MinDelays: Request-Override > Default
        return ApplyMinDelay(delay, perRequestSeconds, config, rule: null);
    }

    /// <summary>
    /// Führt den gegebenen Delay asynchron aus. Gibt <c>false</c> zurück,
    /// wenn der Delay durch Cancellation abgebrochen wurde.
    /// </summary>
    /// <param name="delay">Auszuführender Delay.</param>
    /// <param name="tenantId">Tenant, für den der Retry ausgeführt wird.</param>
    /// <param name="apiType">API-Typ (z.B. "Graph", "Arm").</param>
    /// <param name="attempt">Aktueller Versuch (1-basiert).</param>
    /// <param name="observer">
    /// Optionaler Observer; wenn null, wird der bei Erstellung übergebene verwendet.
    /// </param>
    /// <param name="ct">CancellationToken für den Delay.</param>
    /// <returns><c>true</c>, wenn der Delay vollständig ausgeführt wurde; andernfalls <c>false</c>.</returns>
    public async Task<bool> ApplyDelayAsync(
        TimeSpan           delay,
        string             tenantId,
        string             apiType,
        int                attempt,
        IAzureApiObserver? observer,
        CancellationToken  ct)
    {
        if (delay <= TimeSpan.Zero)
            return true;

        observer ??= _observer;

        observer?.Debug(
            AzureApiLogEventKind.Throttle,
            $"Applying retry delay (ApiType={apiType}, Delay={delay.TotalSeconds:F1}s, Attempt={attempt}).",
            subSource: "Retry",
            tenantId: tenantId);

        try
        {
            await Task.Delay(delay, ct).ConfigureAwait(false);
            return true;
        }
        catch (OperationCanceledException)
        {
            return false;
        }
    }

    /// <summary>
    /// Liefert die effektive maximale Versuchszahl für einen Request.
    /// <para>
    /// Reihenfolge:
    /// </para>
    /// <list type="number">
    ///   <item><description>Request-Override (<c>-RetryCount</c> / <see cref="AzureApiRequest.RetryCountOverride"/>).</description></item>
    ///   <item><description>
    ///     MaxAttempts aus Regeln (<see cref="StatusCodeRule.MaxAttempts"/>), sofern sinnvoll.
    ///   </description></item>
    ///   <item><description><see cref="AzureApiRetryPolicyConfig.DefaultMaxAttempts"/>.</description></item>
    ///   <item><description>Fallback: 1, wenn alles andere 0 oder kleiner ist.</description></item>
    /// </list>
    /// </summary>
    /// <param name="requestOverride">Per-Request Override (inkl. Erstversuch).</param>
    /// <param name="config">Globale Retry-Policy-Konfiguration.</param>
    public int GetMaxAttempts(int? requestOverride, AzureApiRetryPolicyConfig config)
    {
        if (config is null) throw new ArgumentNullException(nameof(config));

        // Request-spezifischer Override hat Vorrang und kann Policy „hochziehen“.
        if (requestOverride is { } r && r > 0)
            return r;

        var maxFromRules = 0;
        foreach (var rule in config.Rules)
        {
            if (rule.MaxAttempts > maxFromRules)
                maxFromRules = rule.MaxAttempts;
        }

        if (maxFromRules > 0)
            return maxFromRules;

        if (config.DefaultMaxAttempts > 0)
            return config.DefaultMaxAttempts;

        // Fallback: mindestens ein Versuch.
        return 1;
    }

    /// <summary>
    /// Gibt an, ob ein HTTP-Statuscode grundsätzlich retrybar ist,
    /// basierend auf der Policy-Konfiguration (ohne Request-Kontext).
    /// </summary>
    /// <param name="statusCode">HTTP-Statuscode.</param>
    /// <param name="config">Retry-Policy-Konfiguration.</param>
    /// <remarks>
    /// Diese Methode betrachtet nur die Policy-Ebene (Rules, DefaultMaxAttempts)
    /// und <b>keine</b> Request-spezifischen Overrides. Die eigentliche Entscheidung,
    /// ob ein konkreter Request einen weiteren Versuch erhält, wird in
    /// <see cref="RetryDecisionService"/> getroffen.
    /// </remarks>
    public bool IsRetryableStatusCode(int statusCode, AzureApiRetryPolicyConfig config)
    {
        if (config is null) throw new ArgumentNullException(nameof(config));

        var rule        = GetRuleForStatusCode(statusCode, config);
        var maxAttempts = rule?.MaxAttempts ?? config.DefaultMaxAttempts;
        return maxAttempts > 1;
    }

    /// <summary>
    /// Prüft, ob eine Exception als transient (wiederholbar) betrachtet wird.
    /// </summary>
    /// <param name="ex">Die zu bewertende Exception.</param>
    public bool IsRetryableException(Exception ex)
        => IsTransient(ex);

    /// <summary>
    /// Basis-Backoff (exponentiell + Jitter) ohne Policy-Kontext.
    /// </summary>
    private static TimeSpan ComputeBaseBackoffDelay(int attempt)
    {
        var baseBackoff = TimeSpan.FromSeconds(Math.Min(30, Math.Pow(2, attempt)));
        return AddJitter(baseBackoff);
    }

    /// <summary>
    /// Wendet Mindestdelays aus Request, Statuscode-Regel und Default-Konfiguration an.
    /// <para>
    /// Reihenfolge:
    /// </para>
    /// <list type="bullet">
    ///   <item><description>Per-Request Override (höchste Priorität).</description></item>
    ///   <item><description>Statuscode-Regel (<see cref="StatusCodeRule.MinDelaySeconds"/>).</description></item>
    ///   <item><description>Globale Default-MinDelaySeconds.</description></item>
    /// </list>
    /// Der effektive Delay ist mindestens so groß, wie der größte dieser Werte.
    /// </summary>
    private TimeSpan ApplyMinDelay(
        TimeSpan                 delay,
        int?                     perRequestSeconds,
        AzureApiRetryPolicyConfig config,
        StatusCodeRule?          rule)
    {
        if (config is null) throw new ArgumentNullException(nameof(config));

        TimeSpan maxMinDelay = TimeSpan.Zero;

        // 1) Per-Request Override
        if (perRequestSeconds is not null && perRequestSeconds.Value > 0)
        {
            maxMinDelay = TimeSpan.FromSeconds(perRequestSeconds.Value);
        }

        // 2) Statuscode-Regel
        if (rule is not null && rule.MinDelaySeconds > 0)
        {
            var ruleDelay = TimeSpan.FromSeconds(rule.MinDelaySeconds);
            if (ruleDelay > maxMinDelay)
                maxMinDelay = ruleDelay;
        }

        // 3) Globale Defaults
        if (config.DefaultMinDelaySeconds > 0)
        {
            var defaultDelay = TimeSpan.FromSeconds(config.DefaultMinDelaySeconds);
            if (defaultDelay > maxMinDelay)
                maxMinDelay = defaultDelay;
        }

        if (delay < maxMinDelay)
            return maxMinDelay;

        return delay;
    }

    /// <summary>
    /// Sucht eine passende <see cref="StatusCodeRule"/> für den angegebenen Statuscode.
    /// </summary>
    private StatusCodeRule? GetRuleForStatusCode(int statusCode, AzureApiRetryPolicyConfig config)
    {
        if (config is null) throw new ArgumentNullException(nameof(config));

        foreach (var rule in config.Rules)
        {
            if (rule.Matches(statusCode))
                return rule;
        }

        return null;
    }

    /// <summary>
    /// Interner Helfer: liefert die passende <see cref="StatusCodeRule"/> für einen Statuscode.
    /// Wird von <see cref="RetryDecisionService"/> verwendet, um Statuscode-spezifische
    /// Entscheidungen pro Request in Kombination mit Request-Overrides zu treffen.
    /// </summary>
    /// <param name="statusCode">HTTP-Statuscode, für den eine Regel gesucht wird.</param>
    /// <param name="config">Retry-Policy-Konfiguration.</param>
    /// <returns>Die passende Regel oder <c>null</c>, wenn keine Regel vorhanden ist.</returns>
    internal StatusCodeRule? TryGetRuleForStatusCode(int statusCode, AzureApiRetryPolicyConfig config)
        => GetRuleForStatusCode(statusCode, config);

    /// <summary>
    /// Prüft, ob eine Exception als transient (wiederholbar) betrachtet wird.
    /// </summary>
    /// <param name="ex">Die zu prüfende Exception.</param>
    public static bool IsTransient(Exception ex)
        => ex is HttpRequestException or TaskCanceledException;

    /// <summary>
    /// Fügt einem Basis-Delay einen Jitter von ±20 % hinzu, um
    /// Thundering-Herd-Effekte zu reduzieren.
    /// </summary>
    /// <param name="baseDelay">Basis-Delay ohne Jitter.</param>
    /// <param name="jitterFactor">
    /// Jitter-Faktor (Standard 0,2 = ±20 %). 0 bedeutet kein Jitter.
    /// </param>
    public static TimeSpan AddJitter(TimeSpan baseDelay, double jitterFactor = 0.2)
    {
        if (baseDelay <= TimeSpan.Zero) return TimeSpan.Zero;

        var ms     = baseDelay.TotalMilliseconds;
        var jitter = ms * jitterFactor;
        var minMs  = Math.Max(0, ms - jitter);
        var maxMs  = ms + jitter;
        var actual = Random.Shared.NextDouble() * (maxMs - minMs) + minMs;

        return TimeSpan.FromMilliseconds(actual);
    }
}