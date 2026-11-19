using System;
using System.Collections.Concurrent;
using System.Collections.Generic;

namespace AzureApiEngine;

/// <summary>
/// Kapselt die Auswertung von Throttling-Ereignissen pro Schlüssel (z.B. Tenant+ApiType).
/// Hält ein Zeitfenster pro Key und zählt, wie viele Throttles dort aufgetreten sind.
/// </summary>
internal sealed class ThrottlePolicy
{
    private readonly ConcurrentDictionary<string, List<DateTimeOffset>> _history = new();
    private readonly int _windowSeconds;
    private readonly int _countThreshold;

    /// <summary>
    /// Erstellt eine neue ThrottlePolicy.
    /// </summary>
    /// <param name="windowSeconds">Größe des Zeitfensters (Sekunden).</param>
    /// <param name="countThreshold">Anzahl Throttles im Fenster, ab der ein Key als „stark gedrosselt“ gilt.</param>
    public ThrottlePolicy(int windowSeconds = 300, int countThreshold = 5)
    {
        if (windowSeconds <= 0) throw new ArgumentOutOfRangeException(nameof(windowSeconds));
        if (countThreshold <= 0) throw new ArgumentOutOfRangeException(nameof(countThreshold));

        _windowSeconds  = windowSeconds;
        _countThreshold = countThreshold;
    }

    /// <summary>
    /// Registriert ein Throttling-Ereignis für einen Schlüssel.
    /// </summary>
    public void RecordThrottle(string key)
    {
        var now   = DateTimeOffset.UtcNow;
        var list  = _history.GetOrAdd(key, _ => new List<DateTimeOffset>());

        lock (list)
        {
            list.Add(now);
            var cutoff = now.AddSeconds(-_windowSeconds);
            list.RemoveAll(t => t < cutoff);
        }
    }

    /// <summary>
    /// Prüft, ob der Schlüssel im aktuellen Fenster als stark gedrosselt gilt.
    /// </summary>
    public bool IsHeavilyThrottled(string key)
    {
        if (!_history.TryGetValue(key, out var list))
            return false;

        lock (list)
        {
            var now    = DateTimeOffset.UtcNow;
            var cutoff = now.AddSeconds(-_windowSeconds);
            var count  = 0;

            for (int i = list.Count - 1; i >= 0; i--)
            {
                if (list[i] >= cutoff)
                    count++;
                else
                    break;
            }

            return count >= _countThreshold;
        }
    }
}