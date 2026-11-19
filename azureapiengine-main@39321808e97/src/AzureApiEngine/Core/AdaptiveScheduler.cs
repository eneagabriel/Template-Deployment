using System;
using System.Threading;
using System.Threading.Tasks;

namespace AzureApiEngine;

/// <summary>
/// Kombiniert einen Concurrency-Limiter (<see cref="SemaphoreSlim"/>) mit einem
/// adaptiven Delay: Throttle-Antworten erhöhen die Pause, Erfolge senken sie.
/// Wird pro Tenant verwendet.
/// </summary>
internal sealed class AdaptiveScheduler : IDisposable
{
    private readonly SemaphoreSlim _throttle;
    private readonly object        _sync = new();

    // Start-Delay in Sekunden (untere Schranke).
    private double _currentDelay = 0.05;

    /// <summary>
    /// Erstellt einen neuen Scheduler mit der angegebenen maximalen Parallelität.
    /// </summary>
    /// <param name="concurrency">Maximale Anzahl gleichzeitiger Requests.</param>
    public AdaptiveScheduler(int concurrency)
        => _throttle = new SemaphoreSlim(concurrency, concurrency);

    /// <summary>
    /// Wartet, bis ein Slot frei ist. Führt optional vorher ein Delay aus.
    /// Gibt <c>false</c> zurück, wenn abgebrochen wurde.
    /// </summary>
    public async Task<bool> EnterAsync(CancellationToken ct)
    {
        double delay;
        lock (_sync) { delay = _currentDelay; }

        // Delay nur ausführen, wenn über Minimalwert
        if (delay > 0.05)
        {
            try
            {
                await Task.Delay(TimeSpan.FromSeconds(delay), ct).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                return false;
            }
        }

        try
        {
            // Warte bis zu 30 s auf einen Semaphoren-Slot
            return await _throttle
                .WaitAsync(TimeSpan.FromSeconds(30), ct)
                .ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            return false;
        }
    }

    /// <summary>
    /// Signalisiert das Ende eines Slots (muss zu jedem erfolgreichen <see cref="EnterAsync"/> aufgerufen werden).
    /// </summary>
    public void Exit() => _throttle.Release();

    /// <summary>
    /// Reduziert die Delay-Zeit nach einem erfolgreichen Request.
    /// </summary>
    public void OnSuccess()
    {
        lock (_sync)
            _currentDelay = Math.Max(0.05, _currentDelay * 0.9);
    }

    /// <summary>
    /// Erhöht die Delay-Zeit nach einem Throttling-Ereignis (z. B. HTTP 429).
    /// </summary>
    public void OnThrottle()
    {
        lock (_sync)
            _currentDelay = Math.Min(5.0, _currentDelay * 1.5);
    }

    /// <summary>
    /// Aktuell verwendetes Delay (in Sekunden).
    /// </summary>
    public double CurrentDelay
    {
        get { lock (_sync) return _currentDelay; }
    }

    /// <inheritdoc />
    public void Dispose() => _throttle.Dispose();
}