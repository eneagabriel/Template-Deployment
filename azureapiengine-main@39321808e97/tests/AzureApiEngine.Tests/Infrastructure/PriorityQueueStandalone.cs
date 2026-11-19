using System;
using System.Collections.Generic;
using System.Threading;
using System.Threading.Tasks;
using AzureApiEngine;
using Xunit;

namespace AzureApiEngine.Tests;

/// <summary>
/// Standalone-Prioritätsqueue für Tests:
/// kleinere Priority-Werte werden zuerst verarbeitet.
/// Diese Klasse wird nur in Tests verwendet, um das
/// Prioritätsverhalten zu verifizieren.
/// </summary>
internal sealed class PriorityQueueStandalone
{
    private readonly SortedDictionary<int, Queue<AzureApiRequest>> _buckets =
        new();
    private readonly SemaphoreSlim _items = new(0);
    private readonly object        _sync  = new();

    private bool _completed;

    /// <summary>
    /// Fügt einen Request in die Queue ein.
    /// </summary>
    public void Enqueue(AzureApiRequest request)
    {
        if (request is null) throw new ArgumentNullException(nameof(request));

        lock (_sync)
        {
            if (_completed)
                throw new InvalidOperationException("Queue completed.");

            if (!_buckets.TryGetValue(request.Priority, out var q))
            {
                q = new Queue<AzureApiRequest>();
                _buckets[request.Priority] = q;
            }

            q.Enqueue(request);
        }

        _items.Release();
    }

    /// <summary>
    /// Markiert die Queue als abgeschlossen; es werden keine neuen Requests mehr angenommen.
    /// </summary>
    public void Complete()
    {
        lock (_sync)
        {
            _completed = true;
        }
    }

    /// <summary>
    /// Liest den nächsten Request asynchron, respektiert Priorität und Cancellation.
    /// Gibt null zurück, wenn die Queue abgeschlossen und leer ist.
    /// </summary>
    public async Task<AzureApiRequest?> DequeueAsync(CancellationToken ct)
    {
        while (true)
        {
            AzureApiRequest? req;

            lock (_sync)
            {
                if (TryDequeueLocked(out req))
                    return req;

                if (_completed)
                    return null;
            }

            await _items.WaitAsync(ct).ConfigureAwait(false);
        }
    }

    private bool TryDequeueLocked(out AzureApiRequest? request)
    {
        foreach (var kv in _buckets)
        {
            var bucket = kv.Value;
            if (bucket.Count == 0)
                continue;

            request = bucket.Dequeue();
            if (bucket.Count == 0)
                _buckets.Remove(kv.Key);
            return true;
        }

        request = null;
        return false;
    }

    /// <summary>
    /// Aktuelle Anzahl der enthaltenen Requests.
    /// </summary>
    public int Count
    {
        get
        {
            lock (_sync)
            {
                var total = 0;
                foreach (var kv in _buckets)
                    total += kv.Value.Count;
                return total;
            }
        }
    }
}

/// <summary>
/// Tests für die standalone Priority-Queue (ohne Engine).
/// </summary>
public class PriorityQueueStandaloneTests
{
    [Fact]
    public async Task DequeueAsync_Liefert_Niedrigere_Prio_Zuerst()
    {
        var queue = new PriorityQueueStandalone();

        var r1 = new AzureApiRequest("parent") { TenantId = "t1", Url = "u1", Priority = 0 };
        var r2 = new AzureApiRequest("parent") { TenantId = "t1", Url = "u2", Priority = -5 };
        var r3 = new AzureApiRequest("parent") { TenantId = "t1", Url = "u3", Priority = 10 };

        // in beliebiger Reihenfolge enqueuen
        queue.Enqueue(r1);
        queue.Enqueue(r3);
        queue.Enqueue(r2);

        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(2));

        var first  = await queue.DequeueAsync(cts.Token);
        var second = await queue.DequeueAsync(cts.Token);
        var third  = await queue.DequeueAsync(cts.Token);

        Assert.Equal(r2, first);   // Priority -5
        Assert.Equal(r1, second);  // Priority 0
        Assert.Equal(r3, third);   // Priority 10
    }

    [Fact]
    public async Task DequeueAsync_Returns_Null_Nach_Complete()
    {
        var queue = new PriorityQueueStandalone();

        var r1 = new AzureApiRequest("parent") { TenantId = "t1", Url = "u1", Priority = 0 };
        queue.Enqueue(r1);

        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(2));

        var first = await queue.DequeueAsync(cts.Token);
        Assert.NotNull(first);

        queue.Complete();
        var second = await queue.DequeueAsync(cts.Token);

        Assert.Null(second);
    }
}