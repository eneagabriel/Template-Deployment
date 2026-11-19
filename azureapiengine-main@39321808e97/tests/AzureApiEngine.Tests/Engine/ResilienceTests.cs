using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using AzureApiEngine;
using AzureApiEngine.Logging;
using NSubstitute;
using Xunit;

namespace AzureApiEngine.Tests;

/// <summary>
/// Tests für den CircuitBreaker (State-Übergänge, Thresholds, Observer-Hooks).
/// </summary>
public class CircuitBreakerTests
{
    [Fact]
    public void Starts_Closed_And_AllowsRequests()
    {
        var breaker = new CircuitBreaker("tenant::Graph", observer: null, failureThreshold: 3, successThreshold: 2, openSeconds: 1);

        Assert.Equal(CircuitState.Closed, breaker.State);
        Assert.True(breaker.AllowRequest());
    }

    [Fact]
    public void Trips_To_Open_After_FailureThreshold_And_Notifies_Observer()
    {
        var observer = Substitute.For<IAzureApiObserver>();
        var breaker  = new CircuitBreaker("tenant::Graph", observer, failureThreshold: 2, successThreshold: 1, openSeconds: 1);

        breaker.OnFailure();
        breaker.OnFailure();

        Assert.Equal(CircuitState.Open, breaker.State);

        observer.Received().Log(
            AzureApiLogLevel.Warning,
            AzureApiLogEventKind.CircuitState,
            Arg.Is<string>(m =>
                m.Contains("Breaker=tenant::Graph", StringComparison.Ordinal) &&
                m.Contains("StateChanged", StringComparison.Ordinal) &&
                m.Contains("Closed->Open", StringComparison.Ordinal)),
            requestId: Arg.Any<string?>(),
            exception: Arg.Any<Exception?>(),
            subSource: Arg.Any<string?>(),
            tenantId: Arg.Is<string?>(t => t == "tenant"));
    }

    [Fact]
    public void Moves_To_HalfOpen_After_Timeout()
    {
        var breaker = new CircuitBreaker("tenant::Graph", observer: null, failureThreshold: 1, successThreshold: 1, openSeconds: 0);

        breaker.OnFailure();
        Assert.Equal(CircuitState.Open, breaker.State);

        Assert.True(breaker.AllowRequest());
        Assert.Equal(CircuitState.HalfOpen, breaker.State);
    }

    [Fact]
    public void HalfOpen_Successes_Move_To_Closed()
    {
        var breaker = new CircuitBreaker("tenant::Graph", observer: null, failureThreshold: 1, successThreshold: 2, openSeconds: 0);

        breaker.OnFailure();
        Assert.True(breaker.AllowRequest());

        breaker.OnSuccess();
        Assert.Equal(CircuitState.HalfOpen, breaker.State);

        breaker.OnSuccess();
        Assert.Equal(CircuitState.Closed, breaker.State);
    }

    [Fact]
    public void HalfOpen_Failure_Trips_Open_Again()
    {
        var breaker = new CircuitBreaker("tenant::Graph", observer: null, failureThreshold: 1, successThreshold: 1, openSeconds: 0);

        breaker.OnFailure();
        Assert.True(breaker.AllowRequest());

        breaker.OnFailure();
        Assert.Equal(CircuitState.Open, breaker.State);
    }
}

/// <summary>
/// Tests für die ThrottlePolicy (Fenster & Threshold).
/// </summary>
public class ThrottlePolicyTests
{
    [Fact]
    public void IsHeavilyThrottled_Returns_False_Initially()
    {
        var policy = new ThrottlePolicy(windowSeconds: 60, countThreshold: 3);
        Assert.False(policy.IsHeavilyThrottled("tenant1::Graph"));
    }

    [Fact]
    public void IsHeavilyThrottled_Becomes_True_After_Threshold()
    {
        var policy = new ThrottlePolicy(windowSeconds: 60, countThreshold: 3);

        policy.RecordThrottle("tenant1::Graph");
        policy.RecordThrottle("tenant1::Graph");
        Assert.False(policy.IsHeavilyThrottled("tenant1::Graph"));

        policy.RecordThrottle("tenant1::Graph");
        Assert.True(policy.IsHeavilyThrottled("tenant1::Graph"));
    }
}

/// <summary>
/// Tests für den AdaptiveScheduler (Delay-Anpassung, Concurrency).
/// </summary>
public class AdaptiveSchedulerTests
{
    [Fact]
    public void OnThrottle_Increases_Delay_Up_To_Max()
    {
        var sched = new AdaptiveScheduler(concurrency: 1);

        double initial = sched.CurrentDelay;
        Assert.Equal(0.05, initial, 3);

        for (int i = 0; i < 10; i++)
            sched.OnThrottle();

        Assert.True(sched.CurrentDelay <= 5.0);
        Assert.True(sched.CurrentDelay > initial);
    }

    [Fact]
    public void OnSuccess_Decreases_Delay_Down_To_Min()
    {
        var sched = new AdaptiveScheduler(concurrency: 1);

        for (int i = 0; i < 10; i++)
            sched.OnThrottle();

        var before = sched.CurrentDelay;
        for (int i = 0; i < 20; i++)
            sched.OnSuccess();

        Assert.True(sched.CurrentDelay <= before);
        Assert.True(sched.CurrentDelay >= 0.05);
    }

    [Fact]
    public async Task EnterAsync_Respects_Cancellation()
    {
        var sched = new AdaptiveScheduler(concurrency: 1);

        using var cts = new CancellationTokenSource();
        cts.Cancel();

        var result = await sched.EnterAsync(cts.Token);

        Assert.False(result);
    }
}

/// <summary>
/// Tests für die Integration von Throttling (Retry-After) und CircuitBreaker.
/// </summary>
public class BreakerThrottleTests
{
    [Fact]
    public async Task Strong_Throttle_Belastet_CircuitBreaker()
    {
        var policy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 1,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = (attempt, ex) => TimeSpan.Zero
        };

        var options = new AzureApiEngineOptions
        {
            Concurrency                    = 1,
            MaxQueueSize                   = 10,
            DefaultResultBodyType          = AzureApiResultBodyType.Json,
            EnableGraphBatch               = false,
            PagingMode                     = PagingMode.Manual,
            ThrottleStrongThresholdSeconds = 1,
            DetailedStatus                 = true,
            RetryPolicyConfig              = policy
        };

        var observer = new TestObserver();
        var msal     = new FakeMsalProvider();
        var http     = new ThrottlingHttpExecutor(retryAfterSeconds: 5);
        var engine   = new AzureApiEngine(options, msal, observer, httpExecutor: http);

        await engine.StartAsync();

        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(10));

        var handle  = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        var results = await handle.WaitForCompletionAsync(cts.Token);

        Assert.Single(results);
        Assert.False(results[0].Success);
        Assert.Equal(429, results[0].StatusCode);
        Assert.False(results[0].Cancelled);

        var breakerStatus = engine.GetStatus().CircuitBreakers;
        Assert.True(breakerStatus.Any());

        await engine.DisposeAsync();
    }

    [Fact]
    public async Task Weak_Throttle_Belastet_CircuitBreaker_Nicht()
    {
        var policy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 1,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = (attempt, ex) => TimeSpan.Zero
        };

        var options = new AzureApiEngineOptions
        {
            Concurrency                    = 1,
            MaxQueueSize                   = 10,
            DefaultResultBodyType          = AzureApiResultBodyType.Json,
            EnableGraphBatch               = false,
            PagingMode                     = PagingMode.Manual,
            ThrottleStrongThresholdSeconds = 60,
            RetryPolicyConfig              = policy
        };

        var observer = new TestObserver();
        var msal     = new FakeMsalProvider();
        var http     = new ThrottlingHttpExecutor(retryAfterSeconds: 1);
        var engine   = new AzureApiEngine(options, msal, observer, httpExecutor: http);

        await engine.StartAsync();

        var handle  = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        Assert.Single(results);
        Assert.False(results[0].Success);
        Assert.Equal(429, results[0].StatusCode);
        Assert.False(results[0].Cancelled);

        Assert.DoesNotContain(
            observer.Events,
            e => e.Kind == AzureApiLogEventKind.CircuitState
                && e.Message.Contains("StateChanged", StringComparison.OrdinalIgnoreCase)
                && e.Message.Contains("Closed->Open", StringComparison.OrdinalIgnoreCase));

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Erweiterter Test: mehrere 429-Antworten mit starkem Retry-After
    /// führen zu genau einem finalen Result und belasten den CircuitBreaker
    /// mehrfach, ohne zusätzliche Ergebnisse zu erzeugen.
    /// </summary>
    [Fact]
    public async Task Strong_Throttle_Mit_Mehreren_Retries_Ergibt_Ein_Finale_Result()
    {
        var policy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 3,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = (attempt, ex) => TimeSpan.Zero
        };

        var options = new AzureApiEngineOptions
        {
            Concurrency                    = 1,
            MaxQueueSize                   = 10,
            DefaultResultBodyType          = AzureApiResultBodyType.Json,
            EnableGraphBatch               = false,
            PagingMode                     = PagingMode.Manual,
            ThrottleStrongThresholdSeconds = 1,
            DetailedStatus                 = true,
            RetryPolicyConfig              = policy
        };

        var observer = new TestObserver();
        var msal     = new FakeMsalProvider();
        // ThrottlingHttpExecutor liefert immer 429; Engine wird nach MaxAttempts abbrechen
        var http     = new ThrottlingHttpExecutor(retryAfterSeconds: 5);
        var engine   = new AzureApiEngine(options, msal, observer, httpExecutor: http);

        await engine.StartAsync();

        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(15));

        var handle  = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        var results = await handle.WaitForCompletionAsync(cts.Token);

        Assert.Single(results);
        var r = results[0];
        Assert.False(r.Success);
        Assert.Equal(429, r.StatusCode);

        // CircuitBreaker sollte mindestens einen Eintrag haben
        var breakerStatus = engine.GetStatus().CircuitBreakers;
        Assert.True(breakerStatus.Any());

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Der CircuitBreaker soll nicht auf synthetische Ergebnisse mit StatusCode=0 reagieren.
    /// </summary>
    [Fact]
    public async Task CircuitBreaker_Reagiert_Nicht_Auf_StatusCode_0()
    {
        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = false,
            PagingMode            = PagingMode.Manual,
            DetailedStatus        = true,
            RetryPolicyConfig     = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 1,
                DefaultMinDelaySeconds = 0
            }
        };

        var msal   = new FakeMsalProvider();
        var http   = new FakeHttpExecutor(200, "{}");
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        // Wir erzeugen ein künstliches Ergebnis mit StatusCode=0 und Success=false
        var breaker   = typeof(AzureApiEngine).GetMethod("GetStatus", System.Reflection.BindingFlags.Public | System.Reflection.BindingFlags.Instance);
        var cb        = new CircuitBreaker("tenant::Graph", observer: null);
        var scheduler = new AdaptiveScheduler(1);

        var result = new AzureApiResult
        {
            ParentRequestId = "parent",
            RequestId       = "r1",
            TenantId        = "tenant",
            Url             = "https://graph.microsoft.com/v1.0/users",
            Method          = "GET",
            Success         = false,
            StatusCode      = 0,
            Cancelled       = false
        };

        // Aufruf von ApplyResultMetricsInternal via Reflection
        var method = typeof(AzureApiEngine)
            .GetMethod("ApplyResultMetricsInternal", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)!;

        method.Invoke(engine, new object[] { result, cb, scheduler });

        Assert.Equal(CircuitState.Closed, cb.State);

        await engine.DisposeAsync();
    }
}

/// <summary>
/// Tests für das Cancelled-Flag im Zusammenhang mit Retry/Policy.
/// </summary>
public class RetryCancellationFlagTests
{
    /// <summary>
    /// Policy-gesteuerte Abbrüche (MaxAttempts) setzen Cancelled=false.
    /// </summary>
    [Fact]
    public async Task MaxAttempts_Exhausted_Does_Not_Set_Cancelled()
    {
        var policy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 2,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = (attempt, ex) => TimeSpan.Zero
        };

        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = false,
            PagingMode            = PagingMode.Manual,
            RetryPolicyConfig     = policy
        };

        var msal   = new FakeMsalProvider();
        var http   = new FakeHttpExecutor(500, "{}");
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var handle  = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        Assert.Single(results);
        var r = results[0];

        Assert.False(r.Success);
        Assert.False(r.Cancelled);
        Assert.Equal(500, r.StatusCode);

        await engine.DisposeAsync();
    }
}

/// <summary>
/// Tests für die Batching Funktion (DefaultAzureApiBatchBuilder).
/// </summary>
public class DefaultAzureApiBatchBuilderTests
{
    [Fact]
    public void BuildBatch_Gruppiert_Nur_Gleichen_Tenant_Und_Graph_UseBatch()
    {
        var builder = new DefaultAzureApiBatchBuilder();
        var routing = new DefaultAzureApiRoutingPolicy();

        var root = new AzureApiRequest("parent")
        {
            TenantId = "t1",
            Url      = "https://graph.microsoft.com/v1.0/users",
            Method   = "GET",
            UseBatch = true
        };

        var r2 = new AzureApiRequest("parent")
        {
            TenantId = "t1",
            Url      = "https://graph.microsoft.com/v1.0/groups",
            Method   = "GET",
            UseBatch = true
        };

        var r3 = new AzureApiRequest("parent")
        {
            TenantId = "t2",
            Url      = "https://graph.microsoft.com/v1.0/users",
            Method   = "GET",
            UseBatch = true
        };

        var r4 = new AzureApiRequest("parent")
        {
            TenantId = "t1",
            Url      = "https://management.azure.com/subscriptions/...",
            Method   = "GET",
            UseBatch = true
        };

        var r5 = new AzureApiRequest("parent")
        {
            TenantId = "t1",
            Url      = "https://graph.microsoft.com/v1.0/sites",
            Method   = "GET",
            UseBatch = false
        };

        var requestSource = new FakeRequestSource(new[] { r2, r3, r4, r5 });

        var batch = builder.BuildBatch(
            root,
            requestSource,
            maxBatchSize: 10,
            routing,
            CancellationToken.None);

        Assert.Equal(2, batch.Count);
        Assert.Contains(root, batch);
        Assert.Contains(r2, batch);
        Assert.DoesNotContain(r3, batch);
        Assert.DoesNotContain(r4, batch);
        Assert.DoesNotContain(r5, batch);
    }
    
}

/// <summary>
/// Zusätzliche Tests für die per-Request RetryPolicyConfig im Single-Pfad.
/// </summary>
public class PerRequestPolicyConfigTests
{
    /// <summary>
    /// Prüft, dass eine per-Request PolicyConfig (mit höherem MaxAttempts)
    /// die globale Policy für diesen Request überschreibt.
    /// </summary>
    [Fact]
    public async Task PerRequest_PolicyConfig_Ueberschreibt_Globalen_MaxAttempts()
    {
        var globalPolicy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 1,
            DefaultMinDelaySeconds = 0
        };

        var perRequestPolicy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 3,
            DefaultMinDelaySeconds = 0
        };

        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = false,
            PagingMode            = PagingMode.Manual,
            RetryPolicyConfig     = globalPolicy
        };

        var msal   = new FakeMsalProvider();
        var http   = new TwoFailuresThenSuccessExecutor();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var opts = new AzureApiRequestOptions
        {
            TenantId          = "tenant",
            Url               = "https://graph.microsoft.com/v1.0/users",
            Method            = "GET",
            RetryPolicyConfig = perRequestPolicy
        };

        var handle  = engine.EnqueueRoot(opts, CancellationToken.None);
        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        Assert.Single(results);
        var r = results[0];
        Assert.True(r.Success);
        Assert.Equal(200, r.StatusCode);

        var status = engine.GetStatus();
        Assert.Equal(2, status.Requests.Retries);

        await engine.DisposeAsync();
    }
}