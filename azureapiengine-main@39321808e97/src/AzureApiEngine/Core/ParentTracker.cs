using System;
using System.Collections.Generic;
using System.Threading;
using System.Threading.Channels;
using System.Threading.Tasks;

namespace AzureApiEngine;

/// <summary>
/// Verfolgt alle <b>logischen</b> Requests und Ergebnisse für eine ParentRequestId.
/// <para>
/// Ein logischer Request wird über seine <see cref="AzureApiResult.RequestId"/> identifiziert.
/// Für jeden logischen Request gibt es am Ende genau ein finales <see cref="AzureApiResult"/>.
/// Interne Retries (mehrere physische HTTP-Versuche) führen nicht zu zusätzlichen
/// Pending-Einträgen; sie werden in genau einem Ergebnis zusammengefasst.
/// </para>
/// <para>
/// Der Tracker stellt zwei Sichten bereit:
/// </para>
/// <list type="bullet">
///   <item><description>
///     Eine vollständige Ergebnisliste über <see cref="Completion"/>.
///   </description></item>
///   <item><description>
///     Einen Streaming-Zugriff über <see cref="ResultsAsync"/>.
///   </description></item>
/// </list>
/// </summary>
internal sealed class ParentTracker
{
    /// <summary>
    /// Anzahl aktuell noch ausstehender <b>logischer</b> Requests für diesen Parent.
    /// </summary>
    private int _pendingLogical;

    /// <summary>
    /// Thread-sicher gepflegte Liste aller Ergebnisse für diesen Parent.
    /// </summary>
    private readonly List<AzureApiResult> _results = new();
    private readonly object               _resultsSync = new();

    /// <summary>
    /// Hält den Abschlusszustand pro logischer RequestId:
    /// true = für diese RequestId wurde bereits ein finales Ergebnis gespeichert.
    /// </summary>
    private readonly Dictionary<string, bool> _requestCompletion =
        new(StringComparer.OrdinalIgnoreCase);

    private readonly TaskCompletionSource<IReadOnlyList<AzureApiResult>> _tcs =
        new(TaskCreationOptions.RunContinuationsAsynchronously);

    private readonly Channel<AzureApiResult> _channel =
        Channel.CreateUnbounded<AzureApiResult>(new UnboundedChannelOptions
        {
            SingleReader = false,
            SingleWriter = false
        });

    /// <summary>
    /// ParentRequestId, für die dieser Tracker zuständig ist.
    /// </summary>
    public string ParentRequestId { get; }

    /// <summary>
    /// Gibt an, ob Ergebnisse für diesen Parent in die globale Result-Queue
    /// geschrieben werden sollen oder nur im ParentTracker bleiben.
    /// </summary>
    public bool SkipGlobalResultQueue { get; }

    /// <summary>
    /// Anzahl aktuell noch ausstehender <b>logischer</b> Requests für diesen Parent.
    /// </summary>
    public int PendingCount => _pendingLogical;

    /// <summary>
    /// Task, der abgeschlossen wird, wenn alle logischen Requests für diesen Parent
    /// beendet sind (oder der Tracker via <see cref="ForceComplete"/> geschlossen wurde).
    /// </summary>
    public Task<IReadOnlyList<AzureApiResult>> Completion => _tcs.Task;

    /// <summary>
    /// Asynchroner Stream aller Ergebnisse zu diesem Parent (inkl. Paging).
    /// Der Stream endet, wenn alle Ergebnisse geliefert wurden oder der
    /// Tracker via <see cref="ForceComplete"/> geschlossen wurde.
    /// </summary>
    public IAsyncEnumerable<AzureApiResult> ResultsAsync => _channel.Reader.ReadAllAsync();

    /// <summary>
    /// Erstellt einen neuen ParentTracker für eine ParentRequestId.
    /// </summary>
    /// <param name="parentRequestId">ParentRequestId der Request-Gruppe.</param>
    /// <param name="skipGlobalResultQueue">
    /// Wenn true, werden Ergebnisse nicht in die globale Result-Queue der Engine
    /// geschrieben, sondern nur über diesen Tracker verfügbar gemacht.
    /// </param>
    public ParentTracker(string parentRequestId, bool skipGlobalResultQueue = false)
    {
        ParentRequestId       = parentRequestId ?? throw new ArgumentNullException(nameof(parentRequestId));
        SkipGlobalResultQueue = skipGlobalResultQueue;
    }

    /// <summary>
    /// Registriert einen neuen <b>logischen</b> Request für diesen Parent.
    /// <para>
    /// Diese Methode muss genau einmal pro RequestId aufgerufen werden, bevor
    /// für diese RequestId ein finales Ergebnis erzeugt wird. Weitere physische
    /// Versuche (Retries) desselben logischen Requests dürfen die Pending-Zahl
    /// nicht erneut erhöhen.
    /// </para>
    /// </summary>
    /// <param name="requestId">Logische RequestId des Requests.</param>
    public void RegisterRequest(string requestId)
    {
        if (string.IsNullOrWhiteSpace(requestId))
            throw new ArgumentException("RequestId must not be null or empty.", nameof(requestId));

        lock (_resultsSync)
        {
            if (_requestCompletion.ContainsKey(requestId))
            {
                // Bereits bekannt → keinen weiteren Pending-Slot erzeugen.
                return;
            }

            _requestCompletion[requestId] = false;
            //Interlocked.Increment(ref _pendingLogical);
            var pendingAfter = Interlocked.Increment(ref _pendingLogical);
        }
    }

    /// <summary>
    /// Fügt ein Ergebnis hinzu, markiert den zugehörigen logischen Request
    /// als abgeschlossen (falls noch nicht geschehen) und signalisiert Completion,
    /// wenn alle logischen Requests fertig sind.
    /// <para>
    /// Das Ergebnis wird sowohl in der internen Liste als auch im Channel abgelegt.
    /// Mehrere Ergebnisse für dieselbe RequestId werden zwar in der Liste gespeichert,
    /// beeinflussen den Pending-Zähler jedoch nur beim ersten Abschluss.
    /// </para>
    /// </summary>
    /// <param name="result">Das neue Ergebnis.</param>
    /// <returns>
    /// Die Anzahl der verbleibenden Pending-Requests nach Hinzufügen dieses Ergebnisses.
    /// </returns>
    public int AddResult(AzureApiResult result)
    {
        if (result is null)
            throw new ArgumentNullException(nameof(result));

        bool completedThisRequest = false;

        lock (_resultsSync)
        {
            _results.Add(result);

            if (_requestCompletion.TryGetValue(result.RequestId, out var alreadyCompleted))
            {
                if (!alreadyCompleted)
                {
                    _requestCompletion[result.RequestId] = true;
                    completedThisRequest = true;
                }
            }
            else
            {
                // Defensive: Ergebnis für eine unbekannte RequestId.
                // Wir registrieren diese Id ad hoc und betrachten sie als sofort abgeschlossen.
                _requestCompletion[result.RequestId] = true;
                completedThisRequest = true;
            }
        }

        _channel.Writer.TryWrite(result);

        int pendingAfter = _pendingLogical;

        if (completedThisRequest)
        {
            pendingAfter = Interlocked.Decrement(ref _pendingLogical);
        }

        if (pendingAfter == 0)
        {
            _channel.Writer.TryComplete();

            IReadOnlyList<AzureApiResult> snapshot;
            lock (_resultsSync)
            {
                snapshot = _results.AsReadOnly();
            }

            _tcs.TrySetResult(snapshot);
        }

        return pendingAfter;
    }

    /// <summary>
    /// Erzwingt eine Completion dieses Trackers nach einem Engine-Stop.
    /// Alle bereits vorhandenen Ergebnisse werden als Cancelled markiert,
    /// es werden keine neuen Ergebnisse erzeugt und keine Exceptions geworfen.
    /// Alle logischen Requests gelten danach als abgeschlossen.
    /// </summary>
    public void ForceComplete()
    {
        // Channel schließen, damit Streams enden.
        _channel.Writer.TryComplete();

        IReadOnlyList<AzureApiResult> snapshot;
        lock (_resultsSync)
        {
            // vorhandene Ergebnisse als Cancelled markieren
            for (int i = 0; i < _results.Count; i++)
            {
                var r = _results[i];

                if (!r.Cancelled)
                {
                    _results[i] = new AzureApiResult
                    {
                        ParentRequestId = r.ParentRequestId,
                        RequestId       = r.RequestId,
                        TenantId        = r.TenantId,
                        Url             = r.Url,
                        Method          = r.Method,
                        StatusCode      = r.StatusCode,
                        Success         = r.Success,
                        Error           = r.Error,
                        Body            = r.Body,
                        Duration        = r.Duration,
                        Headers         = r.Headers,
                        HasMoreInParent = r.HasMoreInParent,
                        Timestamp       = r.Timestamp,
                        Cancelled       = true
                    };
                }
            }

            snapshot = _results.AsReadOnly();

            // Alle bekannten RequestIds als abgeschlossen markieren.
            var keys = new List<string>(_requestCompletion.Keys);
            foreach (var key in keys)
            {
                _requestCompletion[key] = true;
            }
        }

        if (!_tcs.Task.IsCompleted)
        {
            // "Stille" Completion mit den bis dahin vorhandenen Ergebnissen.
            _tcs.TrySetResult(snapshot);
        }

        // Pending-Zähler logisch auf 0 setzen.
        Interlocked.Exchange(ref _pendingLogical, 0);
    }
}