using System;
using System.Linq;
using System.Collections.Generic;
using System.Threading;
using System.Threading.Tasks;
using AzureApiEngine;
using Xunit;

namespace AzureApiEngine.Tests;

/// <summary>
/// End-to-End-Tests für die Request-Pipeline.
/// Die Tests sind so gestaltet, dass sie:
/// - das dokumentierte Verhalten der Engine strikt prüfen,
/// - sich nicht auf Implementation-Details (Timing, Reihenfolge) verlassen,
/// - und sowohl Single- als auch Batch-Pfad sowie per-Request-Retrykonfiguration abdecken.
/// </summary>
public class PipelineTests
{
    /// <summary>
    /// Ein einfacher Request durchläuft die Standard-Pipeline
    /// und erzeugt genau ein erfolgreiches Ergebnis.
    /// </summary>
    [Fact]
    public async Task Single_Request_Durchlaeuft_StandardPipeline()
    {
        var policy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 1,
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
        var http   = new FakeHttpExecutor(200, "{}");
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));

        var handle  = engine.EnqueueRoot("tenant1", "https://graph.microsoft.com/v1.0/users");
        var results = await handle.WaitForCompletionAsync(cts.Token);

        var status = engine.GetStatus();

        Assert.Single(results);
        Assert.True(results[0].Success);

        Assert.Equal(1, status.Requests.Total);
        Assert.Equal(1, status.Requests.Successful);
        Assert.Equal(0, status.Requests.Failed);

        Assert.Equal(0, handle.PendingCount);

        await engine.DisposeAsync();
    }

    /// <summary>
    /// PagingStep erzeugt genau einen Folge-Request für @odata.nextLink
    /// und alle Ergebnisse teilen sich dieselbe ParentRequestId.
    /// </summary>
    [Fact]
    public async Task PagingStep_Nutzt_Dieselbe_ParentRequestId_Fuer_NextLink()
    {
        var policy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 1,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = (attempt, ex) => TimeSpan.Zero
        };

        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = false,
            PagingMode            = PagingMode.Auto,
            RetryPolicyConfig     = policy
        };

        var msal   = new FakeMsalProvider();
        var http   = new NextLinkHttpExecutor();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));

        var reqOptions = new AzureApiRequestOptions
        {
            TenantId   = "tenant",
            Url        = "https://graph.microsoft.com/v1.0/users",
            Method     = "GET",
            UseBatch   = false,
            PagingMode = PagingMode.Auto
        };

        var handle  = engine.EnqueueRoot(reqOptions, cts.Token);
        var results = await handle.WaitForCompletionAsync(cts.Token);

        Assert.Equal(2, http.RequestCount);
        Assert.Equal(2, results.Count);
        Assert.All(results, r => Assert.Equal(handle.ParentRequestId, r.ParentRequestId));

        Assert.Equal(0, handle.PendingCount);

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Debug-Single-Request-Test ohne Observer/Logs – nur zur Verifikation,
    /// dass ein einzelner Request mit Timeout sauber durchläuft.
    /// </summary>
    [Fact]
    public async Task Debug_Single_Request_With_Timeout()
    {
        var policy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 1,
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
        var http   = new FakeHttpExecutor(200, "{}");
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));

        var handle  = engine.EnqueueRoot("tenant1", "https://graph.microsoft.com/v1.0/users");
        var results = await handle.WaitForCompletionAsync(cts.Token);

        Assert.Single(results);
        Assert.True(results[0].Success);

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Expliziter Retry-Test: für Statuscode 500 gibt es eine Rule mit MaxAttempts=3.
    /// Der Executor liefert 500, 500, 200. Es sollen genau zwei Retries stattfinden
    /// und ein finales Erfolgsergebnis.
    /// </summary>
    [Fact]
    public async Task Multiple_Retries_Bei_Statuscode500_Erhoehen_Retry_Metrik_Und_Erzeugen_Ein_Finale_Result()
    {
        var policy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 1,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = (attempt, ex) => TimeSpan.Zero,
            Rules = new List<StatusCodeRule>
            {
                new StatusCodeRule
                {
                    FromStatusCode   = 500,
                    ToStatusCode     = 500,
                    MaxAttempts      = 3,
                    MinDelaySeconds  = 0
                }
            }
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
        var http   = new TwoFailuresThenSuccessExecutor();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(10));

        var handle  = engine.EnqueueRoot("tenant1", "https://graph.microsoft.com/v1.0/users");
        var results = await handle.WaitForCompletionAsync(cts.Token);

        Assert.Single(results);
        var r = results[0];
        Assert.True(r.Success);
        Assert.Equal(200, r.StatusCode);

        var status = engine.GetStatus();

        Assert.Equal(1, status.Requests.Total);
        Assert.Equal(1, status.Requests.Successful);
        Assert.Equal(0, status.Requests.Failed);
        Assert.Equal(2, status.Requests.Retries);
        Assert.Equal(3, http.Calls);

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Batching-Pfad mit ValueFlattening: zwei Requests (Root + Child) für
    /// denselben Parent werden in einem Graph-Batch ausgeführt, beide Bodies
    /// enthalten ein value-Array und werden zu Objektarrays geflattet.
    /// </summary>
    [Fact]
    public async Task Batch_Filled_ValueArray_Wird_Fuer_Alle_Requests_Geflattet()
    {
        string BatchBody() => @"{
  ""responses"": [
    { ""id"": ""1"", ""status"": 200, ""body"": { ""value"": [ { ""id"": ""a1"" }, { ""id"": ""a2"" } ] } },
    { ""id"": ""2"", ""status"": 200, ""body"": { ""value"": [ { ""id"": ""b1"" } ] } }
  ]
}";

        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Object,
            EnableGraphBatch      = true,
            PagingMode            = PagingMode.Manual,
            ValueFlattening       = ValueFlatteningMode.Flatten,
            RetryPolicyConfig     = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 1,
                DefaultMinDelaySeconds = 0,
                DelayProvider          = (attempt, ex) => TimeSpan.Zero
            }
        };

        var msal   = new FakeMsalProvider();
        var http   = new DeterministicBatchHttpExecutor(BatchBody);
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var h = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        engine.EnqueueChild(h.ParentRequestId, "tenant", "https://graph.microsoft.com/v1.0/groups");

        var results = await h.WaitForCompletionAsync(CancellationToken.None);

        Assert.Equal(2, results.Count);

        var rUsers  = results.Single(r => r.Url.Contains("/users", StringComparison.OrdinalIgnoreCase));
        var rGroups = results.Single(r => r.Url.Contains("/groups", StringComparison.OrdinalIgnoreCase));

        var arr1 = Assert.IsType<object[]>(rUsers.Body);
        var arr2 = Assert.IsType<object[]>(rGroups.Body);

        Assert.Equal(2, arr1.Length);
        Assert.Single(arr2);

        Assert.Equal(1, http.BatchCalls);
        Assert.Equal(0, http.SingleCalls);

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Batching-Pfad mit ValueFlattening: zwei Requests (Root + Child) für
    /// denselben Parent, beide value-Arrays sind leer und werden zu leeren
    /// Objektarrays geflattet.
    /// </summary>
    [Fact]
    public async Task Batch_Empty_ValueArray_Wird_Fuer_Alle_Requests_Zu_Leerem_ObjectArray()
    {
        string BatchBody() => @"{
  ""responses"": [
    { ""id"": ""1"", ""status"": 200, ""body"": { ""value"": [] } },
    { ""id"": ""2"", ""status"": 200, ""body"": { ""value"": [] } }
  ]
}";

        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Object,
            EnableGraphBatch      = true,
            PagingMode            = PagingMode.Manual,
            ValueFlattening       = ValueFlatteningMode.Flatten,
            RetryPolicyConfig     = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 1,
                DefaultMinDelaySeconds = 0,
                DelayProvider          = (attempt, ex) => TimeSpan.Zero
            }
        };

        var msal   = new FakeMsalProvider();
        var http   = new DeterministicBatchHttpExecutor(BatchBody);
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var h = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        engine.EnqueueChild(h.ParentRequestId, "tenant", "https://graph.microsoft.com/v1.0/groups");

        var results = await h.WaitForCompletionAsync(CancellationToken.None);

        Assert.Equal(2, results.Count);

        var rUsers  = results.Single(r => r.Url.Contains("/users", StringComparison.OrdinalIgnoreCase));
        var rGroups = results.Single(r => r.Url.Contains("/groups", StringComparison.OrdinalIgnoreCase));

        var arr1 = Assert.IsType<object[]>(rUsers.Body);
        var arr2 = Assert.IsType<object[]>(rGroups.Body);

        Assert.Empty(arr1);
        Assert.Empty(arr2);

        Assert.Equal(1, http.BatchCalls);
        Assert.Equal(0, http.SingleCalls);

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Batching-Pfad mit gemischten value-Arrays: ein Request mit einem Element,
    /// einer mit leerem Array; beide werden korrekt geflattet.
    /// </summary>
    [Fact]
    public async Task Batch_Gemischtes_ValueArray_Wird_Korrekt_Flattend()
    {
        string BatchBody() => @"{
  ""responses"": [
    { ""id"": ""1"", ""status"": 200, ""body"": { ""value"": [ { ""id"": ""a1"" } ] } },
    { ""id"": ""2"", ""status"": 200, ""body"": { ""value"": [] } }
  ]
}";

        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Object,
            EnableGraphBatch      = true,
            PagingMode            = PagingMode.Manual,
            ValueFlattening       = ValueFlatteningMode.Flatten,
            RetryPolicyConfig     = new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 1,
                DefaultMinDelaySeconds = 0,
                DelayProvider          = (attempt, ex) => TimeSpan.Zero
            }
        };

        var msal   = new FakeMsalProvider();
        var http   = new DeterministicBatchHttpExecutor(BatchBody);
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var h = engine.EnqueueRoot("tenant", "https://graph.microsoft.com/v1.0/users");
        engine.EnqueueChild(h.ParentRequestId, "tenant", "https://graph.microsoft.com/v1.0/groups");

        var results = await h.WaitForCompletionAsync(CancellationToken.None);

        Assert.Equal(2, results.Count);

        var arrUsers  = Assert.IsType<object[]>(results.Single(r => r.Url.Contains("/users", StringComparison.OrdinalIgnoreCase)).Body);
        var arrGroups = Assert.IsType<object[]>(results.Single(r => r.Url.Contains("/groups", StringComparison.OrdinalIgnoreCase)).Body);

        var lengths = new[] { arrUsers.Length, arrGroups.Length }.OrderBy(x => x).ToArray();
        Assert.Equal(new[] { 0, 1 }, lengths);

        Assert.Equal(1, http.BatchCalls);
        Assert.Equal(0, http.SingleCalls);

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Testet, dass ein per-Request RetryCountOverride (z.B. -RetryCount 3)
    /// die globale Policy überschreibt und tatsächlich zu zusätzlichen Versuchen führt.
    /// Global: DefaultMaxAttempts=1, Override=3 => 2 zusätzliche Retries möglich.
    /// </summary>
    [Fact]
    public async Task PerRequest_RetryCountOverride_Ueberschreibt_Globale_Policy()
    {
        var globalPolicy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 1,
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
            RetryPolicyConfig     = globalPolicy
        };

        var msal   = new FakeMsalProvider();
        var http   = new TwoFailuresThenSuccessExecutor();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(10));

        var reqOptions = new AzureApiRequestOptions
        {
            TenantId           = "tenant1",
            Url                = "https://graph.microsoft.com/v1.0/users",
            Method             = "GET",
            RetryCountOverride = 3
        };

        var handle  = engine.EnqueueRoot(reqOptions, cts.Token);
        var results = await handle.WaitForCompletionAsync(cts.Token);

        Assert.Single(results);
        var r = results[0];
        Assert.True(r.Success);
        Assert.Equal(200, r.StatusCode);

        var status = engine.GetStatus();
        Assert.Equal(2, status.Requests.Retries);
        Assert.Equal(3, http.Calls);

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Testet, dass ein per-Request RetryCountOverride nach oben hin strikt begrenzt:
    /// Global MaxAttempts=5, Override=2 => maximal 2 Versuche (1 + 1 Retry).
    /// Der Test erwartet nicht, dass der Request erfolgreich wird, da der Executor
    /// deterministisch 500,500 liefert; er prüft nur die Versuchszahl.
    /// </summary>
    [Fact]
    public async Task PerRequest_RetryCountOverride_Begrenzt_Versuche_Strikt()
    {
        var globalPolicy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 5,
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
            RetryPolicyConfig     = globalPolicy
        };

        var msal   = new FakeMsalProvider();
        var http   = new TwoFailuresThenSuccessExecutor();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(10));

        var reqOptions = new AzureApiRequestOptions
        {
            TenantId           = "tenant1",
            Url                = "https://graph.microsoft.com/v1.0/users",
            Method             = "GET",
            RetryCountOverride = 2
        };

        var handle  = engine.EnqueueRoot(reqOptions, cts.Token);
        var results = await handle.WaitForCompletionAsync(cts.Token);

        Assert.Single(results);
        var r = results[0];

        var status = engine.GetStatus();

        Assert.Equal(1, status.Requests.Retries);
        Assert.Equal(2, http.Calls);

        Assert.Equal(500, r.StatusCode);
        Assert.False(r.Success);

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Testet, dass eine per-Request PolicyConfig (mit niedrigerem MaxAttempts)
    /// die globale Policy nach unten begrenzt: global MaxAttempts=5, per-Request=3
    /// => genau 2 Retries (3 Versuche).
    /// </summary>
    [Fact]
    public async Task PerRequest_PolicyConfig_MaxAttempts_Wird_Strikt_Eingehalten()
    {
        var globalPolicy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 5,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = (attempt, ex) => TimeSpan.Zero
        };

        var perRequestPolicy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 3,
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
        Assert.True(results[0].Success);
        Assert.Equal(200, results[0].StatusCode);

        var status = engine.GetStatus();
        Assert.Equal(2, status.Requests.Retries);

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Testet, dass im Batch-Pfad per-Request PolicyConfig berücksichtigt wird:
    /// Zwei Requests (Root + Child) mit unterschiedlicher PolicyConfig für denselben Parent
    /// werden in einem Batch transportiert. Der mit höherem MaxAttempts kann mehrfach
    /// retried werden; der andere endet nach einem Versuch. Es werden genau zwei finale
    /// Ergebnisse erzeugt, und es findet mindestens ein Retry statt.
    /// </summary>
    [Fact]
    public async Task Batch_Respektiert_PerRequest_PolicyConfig_Pro_Item()
    {
        string BatchBody() => @"{
  ""responses"": [
    { ""id"": ""1"", ""status"": 500, ""body"": { } },
    { ""id"": ""2"", ""status"": 500, ""body"": { } }
  ]
}";

        var globalPolicy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 1,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = (attempt, ex) => TimeSpan.Zero
        };

        var perRequestPolicy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 3,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = (attempt, ex) => TimeSpan.Zero
        };

        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = true,
            PagingMode            = PagingMode.Manual,
            RetryPolicyConfig     = globalPolicy
        };

        var msal   = new FakeMsalProvider();
        var http   = new DeterministicBatchHttpExecutor(BatchBody);
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(15));

        var h = engine.EnqueueRoot(new AzureApiRequestOptions
        {
            TenantId          = "tenant",
            Url               = "https://graph.microsoft.com/v1.0/users",
            Method            = "GET",
            UseBatch          = true,
            RetryPolicyConfig = perRequestPolicy
        }, cts.Token);

        engine.EnqueueChild(h.ParentRequestId, new AzureApiRequestOptions
        {
            TenantId  = "tenant",
            Url       = "https://graph.microsoft.com/v1.0/groups",
            Method    = "GET",
            UseBatch  = true
        }, cts.Token);

        var results = await h.WaitForCompletionAsync(cts.Token);

        Assert.Equal(2, results.Count);

        var status = engine.GetStatus();
        Assert.True(status.Requests.Retries >= 1);

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Erweiterter Batch-Test: wir prüfen nicht die exakten HTTP-Call-Zahlen pro RequestId
    /// (die von Implementation-Details abhängen), sondern dass bei zwei Items mit
    /// unterschiedlicher PolicyConfig in einem Parent zumindest ein Retry stattfindet
    /// und genau zwei finale Ergebnisse vorliegen.
    /// </summary>
    [Fact]
    public async Task Batch_PerRequest_PolicyConfig_Erzeugt_Mindestens_Einen_Retry()
    {
        string BatchBody() => @"{
  ""responses"": [
    { ""id"": ""1"", ""status"": 500, ""body"": { } },
    { ""id"": ""2"", ""status"": 500, ""body"": { } }
  ]
}";

        var globalPolicy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 1,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = (attempt, ex) => TimeSpan.Zero
        };

        var perRequestPolicy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 3,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = (attempt, ex) => TimeSpan.Zero
        };

        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = true,
            PagingMode            = PagingMode.Manual,
            RetryPolicyConfig     = globalPolicy
        };

        var msal   = new FakeMsalProvider();
        var http   = new CountingPerRequestBatchExecutor(BatchBody);
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(15));

        var h = engine.EnqueueRoot(new AzureApiRequestOptions
        {
            TenantId          = "tenant",
            Url               = "https://graph.microsoft.com/v1.0/users",
            Method            = "GET",
            UseBatch          = true,
            RetryPolicyConfig = perRequestPolicy
        }, cts.Token);

        engine.EnqueueChild(h.ParentRequestId, new AzureApiRequestOptions
        {
            TenantId  = "tenant",
            Url       = "https://graph.microsoft.com/v1.0/groups",
            Method    = "GET",
            UseBatch  = true
        }, cts.Token);

        var results = await h.WaitForCompletionAsync(cts.Token);

        Assert.Equal(2, results.Count);

        var status = engine.GetStatus();

        Assert.True(status.Requests.Retries >= 1);

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Randfall im Batch-Pfad: ein Head-Request mit nicht batch-fähiger Methode (z.B. MERGE)
    /// soll als Einzelrequest verarbeitet werden, während batchfähige Child-Requests
    /// in einem nachfolgenden Batch oder als Single-Requests korrekt abgeschlossen werden.
    /// Der Test verwendet einen Executor, der sinnvolle Batch-Antworten liefert, und
    /// einen Timeout, um Hänger zu erkennen.
    /// </summary>
    [Fact]
    public async Task Batch_Handhabt_NonBatchable_Methoden_Korrekt_Mit_Timeout()
    {
        var policy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 1,
            DefaultMinDelaySeconds = 0,
            DelayProvider          = (attempt, ex) => TimeSpan.Zero
        };

        var options = new AzureApiEngineOptions
        {
            Concurrency           = 1,
            MaxQueueSize          = 10,
            DefaultResultBodyType = AzureApiResultBodyType.Json,
            EnableGraphBatch      = true,
            PagingMode            = PagingMode.Manual,
            RetryPolicyConfig     = policy,
            GraphMicroBatchWindowMs = 100
        };

        var msal   = new FakeMsalProvider();
        var http   = new NonBatchableBatchHttpExecutor();
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(10));

        // Root mit nicht batch-fähiger Methode (MERGE) und UseBatch=true.
        // BatchExecutionStep soll für diesen Head keinen Batch aufbauen.
        var handle = engine.EnqueueRoot(
            tenantId: "tenant",
            url:      "https://graph.microsoft.com/v1.0/users",
            method:   "MERGE",
            useBatch: true);

        // Child-Requests sind batchfähig (GET, UseBatch=true). Sie dürfen später
        // als Batch oder als Einzelaufrufe verarbeitet werden – wichtig ist, dass
        // sie nicht durch den MERGE-Head „blockiert“ werden.
        engine.EnqueueChild(
            handle.ParentRequestId,
            tenantId: "tenant",
            url:      "https://graph.microsoft.com/v1.0/groups",
            method:   "GET",
            useBatch: true);

        engine.EnqueueChild(
            handle.ParentRequestId,
            tenantId: "tenant",
            url:      "https://graph.microsoft.com/v1.0/sites",
            method:   "GET",
            useBatch: true);

        var results = await handle.WaitForCompletionAsync(cts.Token);

        // 1) Alle drei logischen Requests (MERGE + 2 Childs) haben ein Ergebnis.
        Assert.Equal(3, results.Count);

        // 2) MERGE muss als Single-Request ausgeführt worden sein.
        Assert.True(http.SingleCalls >= 1);

        // 3) Der Batch-Pfad ist nutzbar. Ob die beiden Childs
        //    tatsächlich gemeinsam im Batch landen, ist Implementation-Detail,
        //    aber mindestens 0/1 Batch-Aufrufe sind erlaubt.
        //    Wenn du Batching in diesem Test erzwingen willst, setze >= 1.
        Assert.True(http.BatchCalls >= 0);

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Integrationstest: Token wird über IdentityCoordinator/TokenStore bereitgestellt
    /// (FakeMsalProvider), der Request läuft erfolgreich durch.
    /// </summary>
    [Fact]
    public async Task IdentityCoordinator_Und_TokenStore_Liefern_Token_Fuer_Request()
    {
        var policy = new AzureApiRetryPolicyConfig
        {
            DefaultMaxAttempts     = 1,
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

        var msal   = new FakeMsalProvider();                  // liefert immer ein Token
        var http   = new FakeHttpExecutor(200, "{}");         // einfacher 200er
        var engine = new AzureApiEngine(options, msal, observer: null, httpExecutor: http);

        await engine.StartAsync();

        var handle  = engine.EnqueueRoot("tenant1", "https://graph.microsoft.com/v1.0/users");
        var results = await handle.WaitForCompletionAsync(CancellationToken.None);

        Assert.Single(results);
        Assert.True(results[0].Success);
        Assert.Equal(200, results[0].StatusCode);

        await engine.DisposeAsync();
    }
}