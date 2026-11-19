using System;
using System.Net;
using System.Net.Http;
using AzureApiEngine;
using AzureApiEngine.Logging;
using Xunit;

namespace AzureApiEngine.Tests;

/// <summary>
/// Unit-Tests für die Delay-Berechnung in <see cref="AzureApiRetryPolicy"/>.
/// Diese Tests prüfen explizit den zeitlichen Aspekt (Backoff, Jitter, MinDelays),
/// ohne die Engine-Pipeline zu verwenden, und bleiben dadurch effizient.
/// </summary>
public class AzureApiRetryPolicyDelayTests
{
    /// <summary>
    /// Prüft, dass bei Statuscode-basierten Retries ohne DelayProvider
    /// der Delay für größere Attempt-Werte tendenziell größer wird.
    /// </summary>
    [Fact]
    public void GetRetryDelayForResponse_Groessere_Attempts_Erhoehen_Delay_Tendenziell()
    {
        var options = new AzureApiEngineOptions
        {
            RetryPolicyConfig = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 5,
                DefaultMinDelaySeconds = 0
            }
        };

        var policy = new AzureApiRetryPolicy(options, observer: null);

        using var resp = new HttpResponseMessage((HttpStatusCode)500);

        var d1 = policy.GetRetryDelayForResponse(resp, attempt: 1, perRequestSeconds: null, options.RetryPolicyConfig);
        var d2 = policy.GetRetryDelayForResponse(resp, attempt: 3, perRequestSeconds: null, options.RetryPolicyConfig);

        Assert.True(d1 >= TimeSpan.Zero);
        Assert.True(d2 >= TimeSpan.Zero);
        Assert.True(d2 >= d1); // tendenziell steigender Backoff
    }

    /// <summary>
    /// Prüft, dass ein gesetzter DefaultMinDelaySeconds als Mindestdelay wirkt,
    /// selbst wenn der berechnete Backoff kleiner wäre.
    /// </summary>
    [Fact]
    public void GetRetryDelayForResponse_Beachtet_DefaultMinDelay()
    {
        var options = new AzureApiEngineOptions
        {
            RetryPolicyConfig = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 5,
                DefaultMinDelaySeconds = 5  // 5 Sekunden Mindestdelay
            }
        };

        var policy = new AzureApiRetryPolicy(options, observer: null);

        using var resp = new HttpResponseMessage((HttpStatusCode)500);

        var d1 = policy.GetRetryDelayForResponse(resp, attempt: 1, perRequestSeconds: null, options.RetryPolicyConfig);

        Assert.True(d1 >= TimeSpan.FromSeconds(5));
    }

    /// <summary>
    /// Prüft, dass ein per-Request Override (RetryDelaySecondsOverride) als oberste
    /// MinDelay-Quelle wirkt (größer als Defaults/Rules).
    /// </summary>
    [Fact]
    public void GetRetryDelayForResponse_Beachtet_PerRequest_MinDelayOverride()
    {
        var options = new AzureApiEngineOptions
        {
            RetryPolicyConfig = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 5,
                DefaultMinDelaySeconds = 1
            }
        };

        var policy = new AzureApiRetryPolicy(options, observer: null);

        using var resp = new HttpResponseMessage((HttpStatusCode)500);

        var d = policy.GetRetryDelayForResponse(
            resp,
            attempt: 1,
            perRequestSeconds: 10, // Override: 10 Sekunden Mindestdelay
            options.RetryPolicyConfig);

        Assert.True(d >= TimeSpan.FromSeconds(10));
    }

    /// <summary>
    /// Prüft, dass ein Retry-After-Header als Basisdelay verwendet wird,
    /// aber MinDelay-Quellen (Default/Override) den Delay nach oben korrigieren können.
    /// </summary>
    [Fact]
    public void GetRetryDelayForResponse_Verwendet_RetryAfter_Als_Basis()
    {
        var options = new AzureApiEngineOptions
        {
            RetryPolicyConfig = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 5,
                DefaultMinDelaySeconds = 0
            }
        };

        var policy = new AzureApiRetryPolicy(options, observer: null);

        var resp = new HttpResponseMessage((HttpStatusCode)429);
        resp.Headers.RetryAfter = new System.Net.Http.Headers.RetryConditionHeaderValue(TimeSpan.FromSeconds(7));

        var d = policy.GetRetryDelayForResponse(
            resp,
            attempt: 1,
            perRequestSeconds: null,
            options.RetryPolicyConfig);

        Assert.True(d >= TimeSpan.FromSeconds(7));
    }

    /// <summary>
    /// Prüft, dass im Exception-Pfad ohne DelayProvider ein positiver Backoff
    /// berechnet wird, der mit höheren Attempt-Werten zunimmt.
    /// </summary>
    [Fact]
    public void GetRetryDelayForException_Steigert_Delay_Mit_Attempt()
    {
        var options = new AzureApiEngineOptions
        {
            RetryPolicyConfig = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 5,
                DefaultMinDelaySeconds = 0
            }
        };

        var policy = new AzureApiRetryPolicy(options, observer: null);

        var ex = new HttpRequestException("transient");

        var d1 = policy.GetRetryDelayForException(ex, attempt: 1, perRequestSeconds: null, options.RetryPolicyConfig);
        var d2 = policy.GetRetryDelayForException(ex, attempt: 3, perRequestSeconds: null, options.RetryPolicyConfig);

        Assert.True(d1 >= TimeSpan.Zero);
        Assert.True(d2 >= TimeSpan.Zero);
        Assert.True(d2 >= d1);
    }

    /// <summary>
    /// Prüft, dass ein DelayProvider, der eine explizite Zeit zurückgibt,
    /// diese Zeit als Basisdelay nutzt (vor MinDelay-Anpassung).
    /// </summary>
    [Fact]
    public void GetRetryDelayForException_Verwendet_DelayProvider_Wenn_Gesetzt()
    {
        TimeSpan provided = TimeSpan.FromSeconds(3);

        var cfg = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 5,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = (attempt, ex) => provided
        };

        var options = new AzureApiEngineOptions
        {
            RetryPolicyConfig = cfg
        };

        var policy = new AzureApiRetryPolicy(options, observer: null);

        var ex = new HttpRequestException("transient");

        var d = policy.GetRetryDelayForException(ex, attempt: 1, perRequestSeconds: null, cfg);

        Assert.Equal(provided, d);
    }

    /// <summary>
    /// Randfall: Statuscode ohne spezifische Rule, globale DefaultMaxAttempts=1.
    /// Es darf niemals als retrybar betrachtet werden, weder über Policy noch über RetryDecisionService.
    /// </summary>
    [Fact]
    public void Statuscode_ohne_Rule_Und_DefaultMaxAttempts1_Ist_Nicht_Retrybar()
    {
        var cfg = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 1,
            DefaultMinDelaySeconds = 0
        };

        var options = new AzureApiEngineOptions
        {
            RetryPolicyConfig = cfg
        };

        var policy   = new AzureApiRetryPolicy(options, observer: null);
        var decision = new RetryDecisionService(options, policy);

        var req = new AzureApiRequest("parent")
        {
            TenantId           = "tenant",
            Url                = "https://graph.microsoft.com/v1.0/users",
            Method             = "GET",
            RetryCountOverride = null,
            // InternalAttempt startet bei 1
        };

        // 418 hat keine Rule, DefaultMaxAttempts=1 => kein Retry
        bool retryableByPolicy = policy.IsRetryableStatusCode(418, cfg);
        Assert.False(retryableByPolicy);

        bool shouldRetry = decision.ShouldRetryForStatusCode(req, 418, cfg);
        Assert.False(shouldRetry);
    }

    /// <summary>
    /// Randfall: per-Request RetryCountOverride=1. Unabhängig von globalen Defaults
    /// darf es keine Retries geben, obwohl Rules z.B. MaxAttempts&gt;1 vorsehen könnten.
    /// </summary>
    [Fact]
    public void RetryCountOverride1_Verhindert_Alle_Retries()
    {
        var cfg = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 5,
            DefaultMinDelaySeconds = 0,
            Rules = new System.Collections.Generic.List<StatusCodeRule>
            {
                new StatusCodeRule { FromStatusCode = 500, ToStatusCode = 500, MaxAttempts = 5, MinDelaySeconds = 0 }
            }
        };

        var options = new AzureApiEngineOptions
        {
            RetryPolicyConfig = cfg
        };

        var policy   = new AzureApiRetryPolicy(options, observer: null);
        var decision = new RetryDecisionService(options, policy);

        var req = new AzureApiRequest("parent")
        {
            TenantId           = "tenant",
            Url                = "https://graph.microsoft.com/v1.0/users",
            Method             = "GET",
            RetryCountOverride = 1,
            // InternalAttempt=1
        };

        // IsRetryableStatusCode sieht nur Policy und Rules → true
        Assert.True(policy.IsRetryableStatusCode(500, cfg));

        // RetryDecisionService muss per RequestOverride=1 verhindern, dass ein Retry stattfindet
        bool shouldRetry = decision.ShouldRetryForStatusCode(req, 500, cfg);
        Assert.False(shouldRetry);
    }

    /// <summary>
    /// Randfall: InternalAttempt == MaxAttempts. Weder Statuscode- noch Exception-Pfad
    /// dürfen weitere Retries planen.
    /// </summary>
    [Fact]
    public void Kein_Retry_Wenn_InternalAttempt_Bereits_MaxAttempts_Erreicht()
    {
        var cfg = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 3,
            DefaultMinDelaySeconds = 0
        };

        var options = new AzureApiEngineOptions
        {
            RetryPolicyConfig = cfg
        };

        var policy   = new AzureApiRetryPolicy(options, observer: null);
        var decision = new RetryDecisionService(options, policy);

        var req = new AzureApiRequest("parent")
        {
            TenantId           = "tenant",
            Url                = "https://graph.microsoft.com/v1.0/users",
            Method             = "GET",
            RetryCountOverride = null,
            // Wir setzen InternalAttempt explizit auf 3 (Max)
            // (normalerweise macht das die Engine bei Retries)
        };
        typeof(AzureApiRequest)
            .GetProperty("InternalAttempt", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)!
            .SetValue(req, 3);

        // Statuscode-Pfad
        bool shouldRetryStatus = decision.ShouldRetryForStatusCode(req, 500, cfg);
        Assert.False(shouldRetryStatus);

        // Exception-Pfad
        bool shouldRetryException = decision.ShouldRetryForException(req, new HttpRequestException("transient"), cfg);
        Assert.False(shouldRetryException);
    }

}