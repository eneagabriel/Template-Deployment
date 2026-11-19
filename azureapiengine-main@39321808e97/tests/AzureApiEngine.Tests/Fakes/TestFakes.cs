using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using AzureApiEngine;
using AzureApiEngine.Logging;

namespace AzureApiEngine.Tests;

/// <summary>
/// Einfacher Fake-Provider für Tests, der immer ein gültiges Token zurückgibt
/// und keine echten MSAL-Instanzen benötigt.
/// </summary>
internal sealed class FakeMsalProvider : IMultiTenantMsalProvider
{
    public IReadOnlyCollection<string> RegisteredTenants => Array.Empty<string>();

    public void RegisterTenant(string tenantId, Microsoft.Identity.Client.IConfidentialClientApplication app) { }

    public void RegisterTenant(string tenantId, Microsoft.Identity.Client.IConfidentialClientApplication app, ApiResourceScope scopeKind) { }

    public void RegisterTenantWithClientSecret(
        string tenantId,
        string clientId,
        string clientSecret,
        ApiResourceScope scopeKind = ApiResourceScope.Default) { }

    public void RegisterTenantWithCertificate(
        string tenantId,
        string clientId,
        System.Security.Cryptography.X509Certificates.X509Certificate2 certificate,
        ApiResourceScope scopeKind = ApiResourceScope.Default) { }

    public bool CanAcquire(string tenantId, ApiResourceScope scopeKind) => true;

    public Task<TokenEntry> AcquireAsync(
        string tenantId,
        string scope,
        ApiResourceScope scopeKind,
        CancellationToken ct = default)
        => Task.FromResult(new TokenEntry("fake-token", DateTimeOffset.UtcNow.AddHours(1), tenantId));

    public Task<TokenEntry> AcquireInteractiveAsync(
        string tenantId,
        string[] scopes,
        string clientId,
        string? redirectUri,
        CancellationToken ct = default)
        => Task.FromResult(new TokenEntry("fake-interactive-token", DateTimeOffset.UtcNow.AddHours(1), tenantId));
}

/// <summary>
/// Einfacher Fake-HTTP-Executor, der einen konstanten StatusCode + Body zurückgibt.
/// </summary>
internal sealed class FakeHttpExecutor : IAzureApiHttpExecutor
{
    private readonly int    _statusCode;
    private readonly string _body;

    public FakeHttpExecutor(int statusCode, string body)
    {
        _statusCode = statusCode;
        _body       = body;
    }

    public Task<HttpResponseMessage> SendAsync(
        AzureApiRequest request,
        string apiType,
        string scope,
        ApiResourceScope scopeKind,
        CancellationToken ct)
    {
        var msg = new HttpResponseMessage((HttpStatusCode)_statusCode)
        {
            Content = new StringContent(_body)
        };
        return Task.FromResult(msg);
    }

    public Task<HttpResponseMessage> SendBatchAsync(
        string tenantId,
        string scope,
        ApiResourceScope scopeKind,
        string version,
        string batchJson,
        CancellationToken ct)
    {
        var msg = new HttpResponseMessage((HttpStatusCode)_statusCode)
        {
            Content = new StringContent(_body)
        };
        return Task.FromResult(msg);
    }
}

/// <summary>
/// HttpExecutor, der beim ersten Aufruf einen HttpRequestException wirft (transient),
/// und bei weiteren Aufrufen 200 OK zurückgibt.
/// </summary>
internal sealed class TransientErrorHttpExecutor : IAzureApiHttpExecutor
{
    private int _calls;

    public Task<HttpResponseMessage> SendAsync(
        AzureApiRequest request,
        string apiType,
        string scope,
        ApiResourceScope scopeKind,
        CancellationToken ct)
    {
        _calls++;

        if (_calls == 1)
            throw new HttpRequestException("Simulated transient error");

        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent("{}")
        });
    }

    public Task<HttpResponseMessage> SendBatchAsync(
        string tenantId,
        string scope,
        ApiResourceScope scopeKind,
        string version,
        string batchJson,
        CancellationToken ct)
    {
        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent(@"{ ""responses"": [] }")
        });
    }
}

/// <summary>
/// Executor, der zweimal 500 und danach 200 zurückgibt,
/// um Statuscode-Retries deterministisch zu testen.
/// </summary>
internal sealed class TwoFailuresThenSuccessExecutor : IAzureApiHttpExecutor
{
    private int _calls;

    public int Calls => _calls;

    public Task<HttpResponseMessage> SendAsync(
        AzureApiRequest request,
        string apiType,
        string scope,
        ApiResourceScope scopeKind,
        CancellationToken ct)
    {
        _calls++;

        if (_calls <= 2)
        {
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.InternalServerError)
            {
                Content = new StringContent("{}")
            });
        }

        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent("{}")
        });
    }

    public Task<HttpResponseMessage> SendBatchAsync(
        string tenantId,
        string scope,
        ApiResourceScope scopeKind,
        string version,
        string batchJson,
        CancellationToken ct)
    {
        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent(@"{ ""responses"": [] }")
        });
    }
}

/// <summary>
/// HttpExecutor, der immer 429 mit Retry-After zurückgibt (für Throttling-Tests).
/// </summary>
internal sealed class ThrottlingHttpExecutor : IAzureApiHttpExecutor
{
    private readonly int _retryAfterSeconds;

    public ThrottlingHttpExecutor(int retryAfterSeconds)
    {
        _retryAfterSeconds = retryAfterSeconds;
    }

    public Task<HttpResponseMessage> SendAsync(
        AzureApiRequest request,
        string apiType,
        string scope,
        ApiResourceScope scopeKind,
        CancellationToken ct)
    {
        var msg = new HttpResponseMessage(HttpStatusCode.TooManyRequests);
        msg.Headers.RetryAfter =
            new System.Net.Http.Headers.RetryConditionHeaderValue(TimeSpan.FromSeconds(_retryAfterSeconds));
        msg.Content = new StringContent(@"{
        ""error"": {
        ""code"": ""TooManyRequests"",
        ""message"": ""Simulated 429"" }
    }");
        return Task.FromResult(msg);
    }

    public Task<HttpResponseMessage> SendBatchAsync(
        string tenantId,
        string scope,
        ApiResourceScope scopeKind,
        string version,
        string batchJson,
        CancellationToken ct)
    {
        var msg = new HttpResponseMessage(HttpStatusCode.TooManyRequests);
        msg.Headers.RetryAfter =
            new System.Net.Http.Headers.RetryConditionHeaderValue(TimeSpan.FromSeconds(_retryAfterSeconds));
        msg.Content = new StringContent(@"{ ""responses"": [] }");
        return Task.FromResult(msg);
    }
}

/// <summary>
/// Einfacher Test-Observer, der alle Log-Events in einer Liste sammelt.
/// </summary>
internal sealed class TestObserver : IAzureApiObserver
{
    public List<AzureApiLogEvent> Events { get; } = new();

    public void Log(
        AzureApiLogLevel     level,
        AzureApiLogEventKind kind,
        string               message,
        string?              requestId = null,
        Exception?           exception = null,
        string?              subSource = null,
        string?              tenantId  = null)
    {
        Events.Add(new AzureApiLogEvent(
            Timestamp: DateTimeOffset.UtcNow,
            Level: level,
            Kind: kind,
            Message: message,
            RequestId: requestId,
            Exception: exception,
            SubSource: subSource,
            TenantId: tenantId));
    }
}

/// <summary>
/// Executor, der für den ersten Request einen NextLink zurückgibt
/// und für den zweiten die letzte Seite ohne NextLink.
/// </summary>
internal sealed class NextLinkHttpExecutor : IAzureApiHttpExecutor
{
    public int RequestCount { get; private set; }

    public Task<HttpResponseMessage> SendAsync(
        AzureApiRequest request,
        string apiType,
        string scope,
        ApiResourceScope scopeKind,
        CancellationToken ct)
    {
        RequestCount++;

        string body = RequestCount == 1
            ? @"{ ""value"": [], ""@odata.nextLink"": ""https://graph.microsoft.com/v1.0/users?$skiptoken=abc"" }"
            : @"{ ""value"": [] }";

        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent(body)
        });
    }

    public Task<HttpResponseMessage> SendBatchAsync(
        string tenantId,
        string scope,
        ApiResourceScope scopeKind,
        string version,
        string batchJson,
        CancellationToken ct)
    {
        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent(@"{ ""responses"": [] }")
        });
    }
}

internal sealed class NextLinkHttpExecutorWithoutNextLink : IAzureApiHttpExecutor
{
    public int RequestCount { get; private set; }

    public Task<HttpResponseMessage> SendAsync(
        AzureApiRequest request,
        string apiType,
        string scope,
        ApiResourceScope scopeKind,
        CancellationToken ct)
    {
        RequestCount++;
        var body = @"{ ""value"": [] }";

        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent(body)
        });
    }

    public Task<HttpResponseMessage> SendBatchAsync(
        string tenantId,
        string scope,
        ApiResourceScope scopeKind,
        string version,
        string batchJson,
        CancellationToken ct)
    {
        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent(@"{ ""responses"": [] }")
        });
    }
}

internal sealed class SlowHttpExecutor : IAzureApiHttpExecutor
{
    public async Task<HttpResponseMessage> SendAsync(
        AzureApiRequest request,
        string apiType,
        string scope,
        ApiResourceScope scopeKind,
        CancellationToken ct)
    {
        await Task.Delay(100, ct);
        return new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent("{}")
        };
    }

    public Task<HttpResponseMessage> SendBatchAsync(
        string tenantId,
        string scope,
        ApiResourceScope scopeKind,
        string version,
        string batchJson,
        CancellationToken ct)
    {
        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent("{}")
        });
    }
}

internal sealed class CountingHttpExecutor : IAzureApiHttpExecutor
{
    public int SingleCalls { get; private set; }
    public int BatchCalls  { get; private set; }

    public Task<HttpResponseMessage> SendAsync(
        AzureApiRequest request,
        string apiType,
        string scope,
        ApiResourceScope scopeKind,
        CancellationToken ct)
    {
        SingleCalls++;
        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent("{}")
        });
    }

    public Task<HttpResponseMessage> SendBatchAsync(
        string tenantId,
        string scope,
        ApiResourceScope scopeKind,
        string version,
        string batchJson,
        CancellationToken ct)
    {
        BatchCalls++;
        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent(@"{ ""responses"": [] }")
        });
    }
}

internal sealed class NonTransientErrorHttpExecutor : IAzureApiHttpExecutor
{
    public Task<HttpResponseMessage> SendAsync(
        AzureApiRequest request,
        string apiType,
        string scope,
        ApiResourceScope scopeKind,
        CancellationToken ct)
        => throw new InvalidOperationException("Simulated non-transient error");

    public Task<HttpResponseMessage> SendBatchAsync(
        string tenantId,
        string scope,
        ApiResourceScope scopeKind,
        string version,
        string batchJson,
        CancellationToken ct)
        => throw new InvalidOperationException("Simulated non-transient error");
}

internal sealed class CountingOnlyHttpExecutor : IAzureApiHttpExecutor
{
    public int SingleCalls { get; private set; }
    public int BatchCalls  { get; private set; }

    public Task<HttpResponseMessage> SendAsync(
        AzureApiRequest request,
        string apiType,
        string scope,
        ApiResourceScope scopeKind,
        CancellationToken ct)
    {
        SingleCalls++;
        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent("{}")
        });
    }

    public Task<HttpResponseMessage> SendBatchAsync(
        string tenantId,
        string scope,
        ApiResourceScope scopeKind,
        string version,
        string batchJson,
        CancellationToken ct)
    {
        BatchCalls++;
        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent(@"{ ""responses"": [] }")
        });
    }
}

internal sealed class FakeRequestSource : IAzureApiRequestSource
{
    private readonly Queue<AzureApiRequest> _queue;

    public FakeRequestSource(IEnumerable<AzureApiRequest> requests)
    {
        _queue = new Queue<AzureApiRequest>(requests);
    }

    /// <summary>
    /// Wartet ohne Timeout: im Test-Kontext einfach ein sofortiger Check,
    /// ob Elemente vorhanden sind. Es findet kein echtes Blockieren statt.
    /// </summary>
    public ValueTask<bool> WaitToReadAsync(CancellationToken ct)
        => new(_queue.Count > 0);

    /// <summary>
    /// Wartet mit Timeout: im Test-Kontext wird ebenfalls nicht blockiert,
    /// sondern sofort geprüft, ob Elemente in der Queue liegen. Der Timeout
    /// wird ignoriert, da diese Fake-Implementierung nur für deterministische
    /// Tests genutzt wird.
    /// </summary>
    public ValueTask<bool> WaitToReadAsync(TimeSpan timeout, CancellationToken ct)
        => new(_queue.Count > 0);

    public bool TryDequeue(out AzureApiRequest request)
    {
        if (_queue.Count > 0)
        {
            request = _queue.Dequeue();
            return true;
        }

        request = null!;
        return false;
    }

    public bool TryPeek(out AzureApiRequest request)
    {
        if (_queue.Count > 0)
        {
            request = _queue.Peek();
            return true;
        }

        request = null!;
        return false;
    }

    public int Count => _queue.Count;
}

/// <summary>
/// HttpExecutor, der für Graph-Batches deterministische Antworten liefert,
/// um die Result-Pipeline (Deserialization + Flattening) zu testen.
/// </summary>
internal sealed class DeterministicBatchHttpExecutor : IAzureApiHttpExecutor
{
    public int SingleCalls { get; private set; }
    public int BatchCalls  { get; private set; }

    public Func<string> BatchResponseFactory { get; }

    public DeterministicBatchHttpExecutor(Func<string> batchResponseFactory)
    {
        BatchResponseFactory = batchResponseFactory ?? throw new ArgumentNullException(nameof(batchResponseFactory));
    }

    public Task<HttpResponseMessage> SendAsync(
        AzureApiRequest request,
        string apiType,
        string scope,
        ApiResourceScope scopeKind,
        CancellationToken ct)
    {
        SingleCalls++;
        throw new InvalidOperationException("DeterministicBatchHttpExecutor: SendAsync should not be used in these tests.");
    }

    public Task<HttpResponseMessage> SendBatchAsync(
        string tenantId,
        string scope,
        ApiResourceScope scopeKind,
        string version,
        string batchJson,
        CancellationToken ct)
    {
        BatchCalls++;

        var body = BatchResponseFactory();

        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent(body)
        });
    }
}

/// <summary>
/// Batch-Executor, der zusätzlich pro RequestId die Anzahl der Versuche zählt.
/// Dient dazu, per-Item-Retry-Verhalten im Batch-Pfad strikt zu prüfen.
/// </summary>
internal sealed class CountingPerRequestBatchExecutor : IAzureApiHttpExecutor
{
    private readonly Func<string> _batchBodyFactory;

    public int SingleCalls { get; private set; }
    public int BatchCalls  { get; private set; }

    public Dictionary<string, int> CallsPerRequestId { get; } = new(StringComparer.OrdinalIgnoreCase);

    public CountingPerRequestBatchExecutor(Func<string> batchBodyFactory)
    {
        _batchBodyFactory = batchBodyFactory ?? throw new ArgumentNullException(nameof(batchBodyFactory));
    }

    public Task<HttpResponseMessage> SendAsync(
        AzureApiRequest request,
        string apiType,
        string scope,
        ApiResourceScope scopeKind,
        CancellationToken ct)
    {
        SingleCalls++;

        if (!CallsPerRequestId.TryGetValue(request.RequestId, out var count))
            count = 0;
        CallsPerRequestId[request.RequestId] = count + 1;

        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.InternalServerError)
        {
            Content = new StringContent("{}")
        });
    }

    public Task<HttpResponseMessage> SendBatchAsync(
        string tenantId,
        string scope,
        ApiResourceScope scopeKind,
        string version,
        string batchJson,
        CancellationToken ct)
    {
        BatchCalls++;

        var body = _batchBodyFactory();

        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent(body)
        });
    }
}

/// <summary>
/// Executor, der für den Non-Batchable-Test sowohl Single-Requests als auch Batch-Requests
/// sinnvoll beantwortet: Single-Requests bekommen 200 "{}", Batch-Requests bekommen
/// eine Antwort mit einem "responses"-Array, dessen Länge zu den Items im Batch passt.
/// </summary>
internal sealed class NonBatchableBatchHttpExecutor : IAzureApiHttpExecutor
{
    public int SingleCalls { get; private set; }
    public int BatchCalls  { get; private set; }

    public Task<HttpResponseMessage> SendAsync(
        AzureApiRequest request,
        string apiType,
        string scope,
        ApiResourceScope scopeKind,
        CancellationToken ct)
    {
        SingleCalls++;
        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent("{}")
        });
    }

    public Task<HttpResponseMessage> SendBatchAsync(
        string tenantId,
        string scope,
        ApiResourceScope scopeKind,
        string version,
        string batchJson,
        CancellationToken ct)
    {
        BatchCalls++;

        // BatchBody: { "requests": [ { "id": "...", ... }, ... ] }
        using var doc = JsonDocument.Parse(batchJson);
        var root = doc.RootElement;

        int count = 0;
        if (root.TryGetProperty("requests", out var arr) && arr.ValueKind == JsonValueKind.Array)
            count = arr.GetArrayLength();

        var responses = new List<object>(count);
        for (int i = 1; i <= count; i++)
        {
            responses.Add(new
            {
                id     = i.ToString(),
                status = 200,
                body   = new { }
            });
        }

        var respBodyObj = new { responses };
        var respJson    = JsonSerializer.Serialize(respBodyObj);

        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent(respJson)
        });
    }
}