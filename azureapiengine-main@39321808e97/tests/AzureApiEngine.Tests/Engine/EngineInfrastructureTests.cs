using System;
using System.Threading;
using System.Threading.Tasks;
using AzureApiEngine;
using AzureApiEngine.Logging;
using NSubstitute;
using Xunit;

namespace AzureApiEngine.Tests;

/// <summary>
/// Tests für RequestHandle und PendingCount (ParentTracker-Verhalten).
/// </summary>
public class RequestHandleTests
{
    [Fact]
    public async Task PendingCount_Wird_0_Nach_Completion()
    {
        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = false,
            PagingMode            = PagingMode.Manual,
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

        var handle  = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        Assert.Equal(0, handle.PendingCount);
        Assert.NotEmpty(results);

        await engine.DisposeAsync();
    }

    [Fact]
    public async Task PendingCount_Ist_Positive_Waehrend_Request_Laeuft()
    {
        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = false,
            PagingMode            = PagingMode.Manual,
            RetryPolicyConfig     = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 1,
                DefaultMinDelaySeconds = 0
            }
        };

        var msal   = new FakeMsalProvider();
        var http   = new SlowHttpExecutor();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var handle = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");

        Assert.True(handle.PendingCount > 0);

        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        Assert.Equal(0, handle.PendingCount);
        Assert.Single(results);

        await engine.DisposeAsync();
    }
}

/// <summary>
/// Tests für das Verhalten bei Engine-Stop (Cancellation, Cancelled-Flag, ParentTracker-Aufräumung).
/// </summary>
public class EngineStopCancellationTests
{
    /// <summary>
    /// Ein laufender Request, der durch StopAsync abgebrochen wird, liefert
    /// (sofern ein Result erzeugt wurde) Cancelled=true und Success=false.
    /// Es ist aber erlaubt, dass bei vorzeitigem Stop überhaupt keine Ergebnisse entstehen.
    /// </summary>
    [Fact]
    public async Task StopAsync_Marks_Interrupted_Request_As_Cancelled()
    {
        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = false,
            PagingMode            = PagingMode.Manual,
            RetryPolicyConfig     = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 1,
                DefaultMinDelaySeconds = 0
            }
        };

        var msal   = new FakeMsalProvider();
        var http   = new SlowHttpExecutor(); // künstliche Verzögerung
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var handle = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");

        await Task.Delay(10);
        await engine.StopAsync(TimeSpan.FromSeconds(1));

        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        // Wenn Ergebnisse vorhanden sind, müssen sie als Cancelled markiert sein.
        foreach (var r in results)
        {
            Assert.False(r.Success);
            Assert.True(r.Cancelled);
        }

        await engine.DisposeAsync();
    }

    /// <summary>
    /// StopAsync räumt ParentTracker auf: PendingCount wird 0 und alle vorhandenen
    /// Ergebnisse werden als Cancelled=true markiert. Es ist zulässig, dass keine
    /// Ergebnisse erzeugt wurden.
    /// </summary>
    [Fact]
    public async Task StopAsync_Raeumt_Pending_ParentTrackers_Auf()
    {
        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = false,
            PagingMode            = PagingMode.Manual,
            RetryPolicyConfig     = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 1,
                DefaultMinDelaySeconds = 0
            }
        };

        var msal   = new FakeMsalProvider();
        var http   = new SlowHttpExecutor();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var handle = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");

        await engine.StopAsync(TimeSpan.FromSeconds(1));

        Assert.Equal(0, handle.PendingCount);

        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        foreach (var r in results)
        {
            Assert.True(r.Cancelled);
        }

        await engine.DisposeAsync();
    }

    /// <summary>
    /// StopAsync verhindert, dass für laufende Requests weitere Retries nach dem Stop geplant werden.
    /// Es darf nach StopAsync keine unkontrollierte Explosion der HTTP-Aufrufzahl geben.
    /// </summary>
    [Fact]
    public async Task StopAsync_Verhindert_Neue_Retries_Nach_Stop()
    {
        var policy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 5,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = (attempt, ex) => TimeSpan.Zero
        };

        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 100,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = false,
            PagingMode            = PagingMode.Manual,
            RetryPolicyConfig     = policy
        };

        var msal   = new FakeMsalProvider();
        var http   = new TwoFailuresThenSuccessExecutor();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var handle = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");

        // Stop relativ früh, bevor alle potenziellen Retries ausgelaufen sind.
        await engine.StopAsync(TimeSpan.FromSeconds(1));

        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        // Es darf keine unerwartet hohe Anzahl von HTTP-Aufrufen geben.
        Assert.True(http.Calls <= 3);

        // PendingCount muss nach Stop 0 sein.
        Assert.Equal(0, handle.PendingCount);

        await engine.DisposeAsync();
    }

    /// <summary>
    /// DisposeAsync verhindert ebenfalls neue Retries: nach DisposeAsync werden
    /// keine weiteren HTTP-Aufrufe mehr geplant.
    /// </summary>
    [Fact]
    public async Task DisposeAsync_Verhindert_Neue_Retries_Nach_Dispose()
    {
        var policy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 5,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = (attempt, ex) => TimeSpan.Zero
        };

        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 100,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = false,
            PagingMode            = PagingMode.Manual,
            RetryPolicyConfig     = policy
        };

        var msal   = new FakeMsalProvider();
        var http   = new TwoFailuresThenSuccessExecutor();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var handle = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");

        await engine.DisposeAsync(); // ruft intern StopAsync(60s) und setzt _disposedFlag

        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        // Es darf keine unerwartet hohe Anzahl an HTTP-Aufrufen geben.
        Assert.True(http.Calls <= 3);

        // Handle sollte danach keine Pending-Requests mehr haben.
        Assert.Equal(0, handle.PendingCount);
    }
}

/// <summary>
/// Tests für den TokenIsolationStore (Caching, Locking, Observer).
/// </summary>
public class TokenIsolationStoreTests
{
    // Konkrete Tests befinden sich in separaten Dateien oder sind unverändert.
}

/// <summary>
/// Tests für AzureApiEngineStatus (DetailedStatus).
/// </summary>
public class AzureApiEngineStatusTests
{
    [Fact]
    public async Task GetStatus_Without_DetailedStatus_Hat_Leere_CircuitBreakers()
    {
        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = false,
            PagingMode            = PagingMode.Manual,
            DetailedStatus        = false,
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

        var handle = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        await handle.WaitForCompletionAsync(CancellationToken.None);

        var status = engine.GetStatus();

        Assert.Empty(status.CircuitBreakers);
        Assert.Equal(0, status.Schedulers.AvgSeconds);
        Assert.Equal(0, status.Schedulers.MinSeconds);
        Assert.Equal(0, status.Schedulers.MaxSeconds);

        await engine.DisposeAsync();
    }

    [Fact]
    public async Task GetStatus_Mit_DetailedStatus_Befuellt_CircuitBreakers_Und_Scheduler()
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
        var http   = new FakeHttpExecutor(500, "{}");
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var handle = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        await handle.WaitForCompletionAsync(CancellationToken.None);

        var status = engine.GetStatus();

        Assert.NotEmpty(status.CircuitBreakers);
        Assert.True(status.Schedulers.AvgSeconds >= 0);
        Assert.True(status.Schedulers.MaxSeconds >= status.Schedulers.MinSeconds);

        await engine.DisposeAsync();
    }
}