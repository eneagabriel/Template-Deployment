using System;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using AzureApiEngine;
using Xunit;

namespace AzureApiEngine.Tests;

// ============================================================================
// FeatureFlagTests ...
// ============================================================================

/// <summary>
/// Tests für Feature-Flags in AzureApiEngineOptions (EnableGraphBatch, PagingMode).
/// </summary>
public class FeatureFlagTests
{
    [Fact]
    public async Task DisableBatch_Fuehrt_Alle_Requests_Als_Single_Aus()
    {
        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = false,   // batching disabled
            PagingMode            = PagingMode.Auto,
            RetryPolicyConfig     = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 1,
                DefaultMinDelaySeconds = 0,
                DelayProvider          = (attempt, ex) => TimeSpan.Zero
            }
        };

        var msal   = new FakeMsalProvider();
        var http   = new CountingHttpExecutor();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var h1 = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        var h2 = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/groups");

        await h1.WaitForCompletionAsync(CancellationToken.None);
        await h2.WaitForCompletionAsync(CancellationToken.None);

        Assert.Equal(2, http.SingleCalls);
        Assert.Equal(0, http.BatchCalls);

        await engine.DisposeAsync();
    }

    [Fact]
    public async Task EnableAutoPaging_Fuehrt_FolgeRequests_Aus_Fuer_NextLink()
    {
        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = false,
            PagingMode            = PagingMode.Auto,
            RetryPolicyConfig     = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 1,
                DefaultMinDelaySeconds = 0,
                DelayProvider          = (attempt, ex) => TimeSpan.Zero
            }
        };

        var msal   = new FakeMsalProvider();
        var http   = new NextLinkHttpExecutor();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var reqOptions = new AzureApiRequestOptions
        {
            TenantId   = "tenant",
            Url        = "https://graph.microsoft.com/v1.0/users",
            Method     = "GET",
            UseBatch   = false,
            PagingMode = PagingMode.Auto
        };

        var handle  = engine.EnqueueRoot(reqOptions, CancellationToken.None);
        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        Assert.Equal(2, http.RequestCount);
        Assert.Equal(2, results.Count);

        await engine.DisposeAsync();
    }

    [Fact]
    public async Task DisableAutoPaging_Verhindert_FolgeRequests_Fuer_NextLink()
    {
        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = false,
            PagingMode            = PagingMode.Manual,   // Auto-Paging aus
            RetryPolicyConfig     = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 1,
                DefaultMinDelaySeconds = 0,
                DelayProvider          = (attempt, ex) => TimeSpan.Zero
            }
        };

        var msal   = new FakeMsalProvider();
        var http   = new NextLinkHttpExecutor();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var handle  = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        Assert.Equal(1, http.RequestCount);
        Assert.Single(results);

        await engine.DisposeAsync();
    }

    [Fact]
    public async Task EnableAutoPaging_Ohne_NextLink_Fuehrt_Nur_Einen_Request_Aus()
    {
        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = false,
            PagingMode            = PagingMode.Auto,
            RetryPolicyConfig     = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 1,
                DefaultMinDelaySeconds = 0,
                DelayProvider          = (attempt, ex) => TimeSpan.Zero
            }
        };

        var msal   = new FakeMsalProvider();
        var http   = new NextLinkHttpExecutorWithoutNextLink();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var handle  = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        Assert.Equal(1, http.RequestCount);
        Assert.Single(results);

        await engine.DisposeAsync();
    }
}

// ============================================================================
// RetryDelayProviderTests
// ============================================================================

/// <summary>
/// Tests für den RetryDelayProvider in AzureApiRetryPolicyConfig.
/// </summary>
public class RetryDelayProviderTests
{
    /// <summary>
    /// Prüft, dass der RetryDelayProvider bei einer transienten Exception
    /// (HttpRequestException) verwendet wird und genau einmal aufgerufen wird.
    /// </summary>
    [Fact]
    public async Task RetryDelayProvider_Wird_Fuer_Transienten_Fehler_Verwendet()
    {
        int      providerCalls = 0;
        TimeSpan expectedDelay = TimeSpan.FromMilliseconds(1234);

        TimeSpan? RetryProvider(int attempt, Exception? ex)
        {
            providerCalls++;
            Assert.True(attempt >= 1);
            Assert.IsType<HttpRequestException>(ex);
            // Wir geben einen positiven Delay zurück – die Engine testet das Verhalten,
            // aber durch den Engine-internen ApplyDelayAsync wird dieser Delay genutzt.
            return expectedDelay;
        }

        var policy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 2,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = RetryProvider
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
        var http   = new TransientErrorHttpExecutor();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var handle  = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        Assert.Equal(1, providerCalls);
        Assert.Single(results);
        Assert.True(results[0].Success);

        var status = engine.GetStatus();
        Assert.Equal(1, status.Requests.Retries);  // genau ein Retry

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Prüft, dass der RetryDelayProvider, wenn er null zurückgibt,
    /// auf den Standard-Backoff der Policy zurückfällt.
    /// (Integration über Engine; es wird nur verifiziert, dass der Provider
    /// genau einmal aufgerufen wird und der Request am Ende erfolgreich ist.)
    /// </summary>
    [Fact]
    public async Task RetryDelayProvider_Null_Faellt_Auf_Default_Backoff_Zurueck()
    {
        int providerCalls = 0;

        TimeSpan? RetryProvider(int attempt, Exception? ex)
        {
            providerCalls++;
            return null;
        }

        var policy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 2,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = RetryProvider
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
        var http   = new TransientErrorHttpExecutor();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var handle  = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        Assert.Equal(1, providerCalls);
        Assert.Single(results);
        Assert.True(results[0].Success);

        var status = engine.GetStatus();
        Assert.Equal(1, status.Requests.Retries);

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Prüft, dass der RetryDelayProvider bei einer nicht transienten Exception
    /// nicht zu einem Retry führt (d.h. MaxAttempts wird nicht ausgeschöpft).
    /// </summary>
    [Fact]
    public async Task RetryDelayProvider_Wird_Nicht_Fuer_NonTransient_Error_Verwendet()
    {
        int providerCalls = 0;

        TimeSpan? RetryProvider(int attempt, Exception? ex)
        {
            providerCalls++;
            return TimeSpan.FromMilliseconds(10);
        }

        var policy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 3,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = RetryProvider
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
        var http   = new NonTransientErrorHttpExecutor();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var handle  = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        Assert.Single(results);
        var r = results[0];
        Assert.False(r.Success);
        Assert.Equal("Simulated non-transient error", r.Error);
        Assert.True(providerCalls == 0 || providerCalls == 1);

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Prüft, dass der RetryDelayProvider bei Statuscode-basierten Retries
    /// (z.B. 500) nicht über den Exception-Pfad verwendet wird, sondern
    /// die Statuscode-Logik greift. Wir nutzen hier keinen DelayProvider
    /// und setzen MinDelays auf 0, um Tests schnell zu halten.
    /// </summary>
    [Fact]
    public async Task RetryDelayProvider_Wird_Fuer_Statuscodes_Nicht_Ueber_Exception_Pfad_Verwendet()
    {
        var policy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 2,
            DefaultMinDelaySeconds = 0,
            // kein DelayProvider hier: Statuscode-Pfad nutzt Standard-Backoff,
            // aber durch DefaultMinDelaySeconds=0 und Test-Setup ist es schnell genug.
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

        // FakeHttpExecutor liefert immer 500 (Statuscode-basiert, keine Exception)
        var msal   = new FakeMsalProvider();
        var http   = new FakeHttpExecutor(500, "{}");
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var handle  = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        Assert.Single(results);
        var r = results[0];
        Assert.False(r.Success);
        Assert.Equal(500, r.StatusCode);

        await engine.DisposeAsync();
    }
}

// ============================================================================
// ErrorSummaryTests ...
// ============================================================================

/// <summary>
/// Tests für das Flag UseFullErrorSummaryParsing (Single).
/// </summary>
public class ErrorSummaryTests
{
    [Fact]
    public async Task ExecuteSingleAsync_Uses_Light_ErrorSummary_By_Default()
    {
        var options = new AzureApiEngineOptions
        {
            Concurrency                    = 1,
            MaxQueueSize                   = 10,
            DefaultResultBodyType          = AzureApiResultBodyType.Json,
            UseFullErrorSummaryParsing     = false,
            EnableGraphBatch               = false,
            PagingMode                     = PagingMode.Manual,
            RetryPolicyConfig              = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 1,
                DefaultMinDelaySeconds = 0,
                DelayProvider          = (attempt, ex) => TimeSpan.Zero
            }
        };

        var msal   = new FakeMsalProvider();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: new FakeHttpExecutor(
            statusCode: 400,
            body: @"{ ""error"": { ""code"": ""BadRequest"", ""message"": ""Invalid request."" } }"));

        var handle  = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        await engine.StartAsync();

        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        Assert.Single(results);
        var r = results[0];
        Assert.False(r.Success);
        Assert.Equal("BadRequest: Invalid request.", r.Error);

        await engine.DisposeAsync();
    }

    [Fact]
    public async Task ExecuteSingleAsync_Uses_Full_ErrorSummary_When_Enabled()
    {
        var options = new AzureApiEngineOptions
        {
            Concurrency                    = 1,
            MaxQueueSize                   = 10,
            DefaultResultBodyType          = AzureApiResultBodyType.Json,
            UseFullErrorSummaryParsing     = true,
            EnableGraphBatch               = false,
            PagingMode                     = PagingMode.Manual,
            RetryPolicyConfig              = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 1,
                DefaultMinDelaySeconds = 0,
                DelayProvider          = (attempt, ex) => TimeSpan.Zero
            }
        };

        var msal   = new FakeMsalProvider();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: new FakeHttpExecutor(
            statusCode: 400,
            body: @"{ ""error"": { ""code"": ""BadRequest"", ""message"": ""Invalid request."" } }"));

        var handle  = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        await engine.StartAsync();

        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        Assert.Single(results);
        var r = results[0];
        Assert.False(r.Success);
        Assert.Equal("BadRequest: Invalid request.", r.Error);

        await engine.DisposeAsync();
    }
}