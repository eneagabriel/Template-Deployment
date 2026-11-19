using System;
using System.Collections.Generic;
using System.Threading;
using System.Threading.Channels;
using System.Threading.Tasks;

namespace AzureApiEngine;

/// <summary>
/// Priority-basierte RequestQueue:
/// kleinere Priority-Werte werden zuerst gelesen.
/// Basiert auf einem Signal-Channel + interner in-memory Priority-Queue.
/// </summary>
internal sealed class PriorityRequestQueue : IAzureApiRequestSource
{
    /// <summary>
    /// Channel dient nur als Signal, DASS Requests vorhanden sind – die eigentlichen
    /// Daten liegen in der Priority-Struktur (_queues).
    /// </summary>
    private readonly Channel<bool> _signalChannel;

    private readonly object _sync = new();

    /// <summary>
    /// Key: Priority (kleiner = höhere Priorität), Value: FIFO-Queue für diese Priority.
    /// </summary>
    private readonly SortedDictionary<int, Queue<AzureApiRequest>> _queues = new();

    private readonly int _maxQueueSize;
    private int _count;

    /// <summary>
    /// Erstellt eine neue Queue mit der angegebenen maximalen Queuegröße.
    /// </summary>
    /// <param name="maxQueueSize">Maximale Anzahl Requests in der Queue.</param>
    public PriorityRequestQueue(int maxQueueSize)
    {
        if (maxQueueSize <= 0) throw new ArgumentOutOfRangeException(nameof(maxQueueSize));

        _maxQueueSize = maxQueueSize;

        // Channel dient als Backpressure-Signal: ist er voll, blockiert Enqueue,
        // bis ein Reader ein Token konsumiert hat.
        _signalChannel = Channel.CreateBounded<bool>(new BoundedChannelOptions(maxQueueSize)
        {
            FullMode     = BoundedChannelFullMode.Wait,
            SingleWriter = false,
            SingleReader = false
        });
    }

    /// <summary>
    /// Enqueued einen Request in die Priority-Queue.
    /// </summary>
    /// <param name="request">Zu enqueuender Request.</param>
    /// <param name="ct">CancellationToken für den Enqueue-Vorgang.</param>
    public void Enqueue(AzureApiRequest request, CancellationToken ct)
    {
        if (request is null) throw new ArgumentNullException(nameof(request));

        // 1) Sicherstellen, dass die Maximalgröße nicht überschritten wird – via Signal-Channel.
        //    Fast-Path: TryWrite, um Task-Allocations zu vermeiden; Fallback: WriteAsync + Wait.
        if (!_signalChannel.Writer.TryWrite(true))
        {
            _signalChannel.Writer.WriteAsync(true, ct).AsTask().GetAwaiter().GetResult();
        }

        // 2) Request in Priority-Struktur einfügen.
        lock (_sync)
        {
            if (!_queues.TryGetValue(request.Priority, out var q))
            {
                q = new Queue<AzureApiRequest>();
                _queues[request.Priority] = q;
            }

            q.Enqueue(request);
            _count++;
        }
    }

    /// <summary>
    /// Markiert die Queue als abgeschlossen; es werden keine neuen Requests mehr angenommen.
    /// </summary>
    public void Complete()
    {
        _signalChannel.Writer.TryComplete();
    }

    /// <summary>
    /// Wartet, bis Requests zum Lesen verfügbar sind.
    /// </summary>
    /// <param name="ct">CancellationToken für den Wartevorgang.</param>
    /// <returns>
    /// true, wenn Daten gelesen werden können; false, wenn die Quelle beendet wurde.
    /// </returns>
    public ValueTask<bool> WaitToReadAsync(CancellationToken ct)
        => _signalChannel.Reader.WaitToReadAsync(ct);

    /// <summary>
    /// Wartet mit einem Timeout darauf, dass Requests zum Lesen verfügbar sind.
    /// </summary>
    /// <param name="timeout">
    /// Maximale Wartezeit. Ist der Timeout abgelaufen, ohne dass neue Requests
    /// verfügbar wurden, wird false zurückgegeben.
    /// </param>
    /// <param name="ct">CancellationToken für den Wartevorgang.</param>
    /// <returns>
    /// true, wenn innerhalb des Timeouts Requests verfügbar wurden; false,
    /// wenn entweder der Timeout abgelaufen ist oder der Channel abgeschlossen wurde.
    /// </returns>
    public async ValueTask<bool> WaitToReadAsync(TimeSpan timeout, CancellationToken ct)
    {
        if (timeout <= TimeSpan.Zero)
        {
            // Kein Warten gewünscht – sofort prüfen, ob Daten vorhanden sind.
            return !_signalChannel.Reader.Completion.IsCompleted && _signalChannel.Reader.TryPeek(out _);
        }

        using var timeoutCts = new CancellationTokenSource(timeout);
        using var linkedCts  = CancellationTokenSource.CreateLinkedTokenSource(ct, timeoutCts.Token);

        try
        {
            return await _signalChannel.Reader.WaitToReadAsync(linkedCts.Token).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (timeoutCts.IsCancellationRequested && !ct.IsCancellationRequested)
        {
            // Timeout ist abgelaufen, ohne dass neue Daten verfügbar wurden.
            return false;
        }
    }

    /// <summary>
    /// Versucht, den nächsten Request mit höchster Priorität aus der Quelle zu entnehmen.
    /// </summary>
    /// <param name="request">Ausgegebener Request.</param>
    /// <returns>true, wenn ein Request geliefert werden konnte; andernfalls false.</returns>
    public bool TryDequeue(out AzureApiRequest request)
    {
        AzureApiRequest? local = null;

        lock (_sync)
        {
            if (_count == 0)
            {
                request = null!;
                return false;
            }

            // Kleinste Priority (höchste „Wichtigkeit“) wählen.
            // Da SortedDictionary die Keys sortiert hält, können wir
            // über die Keys iterieren und die erste nicht-leere Queue nehmen.
            int? selectedPriority = null;
            Queue<AzureApiRequest>? selectedQueue = null;

            foreach (var kv in _queues)
            {
                if (kv.Value.Count > 0)
                {
                    selectedPriority = kv.Key;
                    selectedQueue    = kv.Value;
                    break;
                }
            }

            if (selectedQueue is null || selectedPriority is null)
            {
                // Inkonsistenter Zustand – Count > 0, aber keine Queue hat Einträge.
                // Defensive Rückgabe: kein Request.
                request = null!;
                return false;
            }

            local = selectedQueue.Dequeue();
            _count--;

            // Leere Queue entfernen, NACHDEM der Enumerator bereits verlassen ist.
            if (selectedQueue.Count == 0)
            {
                _queues.Remove(selectedPriority.Value);
            }
        }

        if (local is null)
        {
            request = null!;
            return false;
        }

        request = local;

        // Ein Item wurde aus der Struktur entfernt → ein Signal-Token vom Channel konsumieren,
        // damit Producer wieder Platz bekommen.
        _signalChannel.Reader.TryRead(out _);

        return true;
    }

    /// <summary>
    /// Versucht, den nächsten Request nur zu inspizieren, ohne ihn zu entfernen.
    /// </summary>
    /// <param name="request">Peek-Request.</param>
    /// <returns>true, wenn ein Request verfügbar ist; andernfalls false.</returns>
    public bool TryPeek(out AzureApiRequest request)
    {
        lock (_sync)
        {
            if (_count == 0)
            {
                request = null!;
                return false;
            }

            // Erste nicht-leere Queue mit kleinster Priority finden und dort peeken.
            foreach (var kv in _queues)
            {
                var q = kv.Value;
                if (q.Count == 0)
                    continue;

                request = q.Peek();
                return true;
            }

            request = null!;
            return false;
        }
    }

    /// <summary>
    /// Aktuelle Anzahl der Requests in der Queue (inklusive gepufferter Elemente).
    /// </summary>
    public int Count
    {
        get
        {
            lock (_sync)
                return _count;
        }
    }
}