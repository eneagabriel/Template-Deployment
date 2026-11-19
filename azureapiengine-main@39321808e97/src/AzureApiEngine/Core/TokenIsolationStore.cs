using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Thread-sicherer Token-Cache mit Isolation pro Tenant+Scope.
/// Nutzt Double-Checked Locking mit einem <see cref="SemaphoreSlim"/> pro Entry.
/// </summary>
public sealed class TokenIsolationStore
{
    private sealed class CacheEntry
    {
        public readonly SemaphoreSlim Semaphore = new(1, 1);
        public TokenEntry? Token;
        public long        AcquisitionCount;
    }

    private readonly ConcurrentDictionary<string, CacheEntry> _store = new();

    private readonly int _maxEntries;
    private IAzureApiObserver? _observer;

    private long _globalAcquisitions;
    private long _globalCacheHits;

    /// <summary>
    /// Erstellt einen neuen Token-Cache.
    /// </summary>
    /// <param name="observer">Optionaler Observer für Token-Events (Log).</param>
    /// <param name="maxEntries">
    /// Maximale Anzahl an Cache-Entries. Bei Überschreitung werden Einträge
    /// ohne Token (nie oder nicht mehr genutzt) entfernt.
    /// </param>
    public TokenIsolationStore(IAzureApiObserver? observer = null, int maxEntries = 10_000)
    {
        if (maxEntries <= 0) throw new ArgumentOutOfRangeException(nameof(maxEntries));
        _observer   = observer;
        _maxEntries = maxEntries;
    }

    /// <summary>
    /// Aktualisiert den Observer dieses Stores.
    /// </summary>
    internal void SetObserver(IAzureApiObserver? observer)
        => _observer = observer;

    private static string BuildKey(string tenantId, string scope)
        => $"{tenantId}::{scope}";

    /// <summary>
    /// Anzahl aktuell vorhandener Cache-Entries.
    /// </summary>
    public int EntryCount => _store.Count;

    /// <summary>
    /// Gesamtanzahl erfolgreicher Token-Akquisitionen.
    /// </summary>
    public long GlobalAcquisitions => Interlocked.Read(ref _globalAcquisitions);

    /// <summary>
    /// Gesamtanzahl von Cache-Hits (Token wiederverwendet).
    /// </summary>
    public long GlobalCacheHits    => Interlocked.Read(ref _globalCacheHits);

    /// <summary>
    /// Liefert eine Auflistung aller Einträge (Key, Ablaufzeit, Acquisition-Count).
    /// Nützlich für Diagnose/Monitoring.
    /// </summary>
    public IEnumerable<(string Key, DateTimeOffset? ExpiresAt, long Acquisitions)> GetEntries()
        => _store.Select(kv =>
        (
            kv.Key,
            Volatile.Read(ref kv.Value.Token)?.ExpiresAt,
            Interlocked.Read(ref kv.Value.AcquisitionCount)
        ));

    /// <summary>
    /// Leert den Token-Store vollständig, gibt alle Semaphore frei
    /// und setzt die globalen Zähler zurück.
    /// </summary>
    public void Clear()
    {
        foreach (var kv in _store)
        {
            if (_store.TryRemove(kv.Key, out var entry))
            {
                entry.Semaphore.Dispose();
            }
        }

        Interlocked.Exchange(ref _globalAcquisitions, 0);
        Interlocked.Exchange(ref _globalCacheHits, 0);

        _observer?.Debug(
            AzureApiLogEventKind.Identity,
            "Token store cleared (all entries removed).",
            subSource: "TokenStore");
    }

    /// <summary>
    /// Liefert ein Token für Tenant+Scope. Nutzt Cache, sofern noch gültig,
    /// ansonsten wird die übergebene Acquire-Funktion aufgerufen.
    /// </summary>
    internal async Task<string> GetTokenAsync(
        string                 tenantId,
        string                 scope,
        Func<Task<TokenEntry>> acquire,
        CancellationToken      ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(tenantId);
        ArgumentException.ThrowIfNullOrWhiteSpace(scope);
        ArgumentNullException.ThrowIfNull(acquire);

        var key = BuildKey(tenantId, scope);

        // Einfache Eviction-Strategie: überzählige Einträge ohne Token entfernen.
        if (_store.Count > _maxEntries)
        {
            foreach (var kv in _store)
            {
                var entryToCheck = kv.Value;

                if (Volatile.Read(ref entryToCheck.Token) is null)
                {
                    if (_store.TryRemove(kv.Key, out var removed))
                    {
                        removed.Semaphore.Dispose();
                        break;
                    }
                }
            }
        }

        var cacheEntry = _store.GetOrAdd(key, _ => new CacheEntry());

        // Fast Path: gültiges Token ohne Lock verwenden.
        var cached = Volatile.Read(ref cacheEntry.Token);
        if (cached is not null &&
            DateTimeOffset.UtcNow < cached.ExpiresAt.AddMinutes(-5))
        {
            Interlocked.Increment(ref _globalCacheHits);
            return cached.Token;
        }

        // Slow Path: Semaphor nutzen, um parallele Acquire-Aufrufe zu serialisieren.
        if (!await cacheEntry.Semaphore.WaitAsync(Timeout.InfiniteTimeSpan, ct).ConfigureAwait(false))
        {
            throw new OperationCanceledException("Token acquisition was canceled.", ct);
        }

        try
        {
            cached = Volatile.Read(ref cacheEntry.Token);

            if (cached is not null &&
                DateTimeOffset.UtcNow < cached.ExpiresAt.AddMinutes(-5))
            {
                Interlocked.Increment(ref _globalCacheHits);
                return cached.Token;
            }

            TokenEntry newEntry;

            try
            {
                newEntry = await acquire().ConfigureAwait(false);
            }
            catch (Exception ex)
            {
                throw new InvalidOperationException(
                    $"Failed to acquire token for Tenant=[{tenantId}] Scope=[{scope}]. " +
                    "Weder ein Benutzer-Token (Connect-AzureApiEngine) noch ein App-Token " +
                    "(Register-AzureApiTenant) konnten bereitgestellt werden.",
                    ex);
            }

            Volatile.Write(ref cacheEntry.Token, newEntry);
            Interlocked.Increment(ref cacheEntry.AcquisitionCount);
            Interlocked.Increment(ref _globalAcquisitions);

            _observer?.Debug(
                AzureApiLogEventKind.Identity,
                $"Token acquired (Scope={scope}, Expires={newEntry.ExpiresAt:O}).",
                subSource: "TokenStore",
                tenantId: tenantId);

            return newEntry.Token;
        }
        finally
        {
            cacheEntry.Semaphore.Release();
        }
    }

    /// <summary>
    /// Setzt explizit ein Token für eine Tenant+Scope-Kombination in den Cache.
    /// </summary>
    /// <remarks>
    /// <para>
    /// Diese Methode ist insbesondere für interaktive Benutzer-Logins gedacht,
    /// bei denen ein Access Token außerhalb des üblichen Confidential-Client-Flows
    /// erworben wurde (z. B. über <c>AcquireTokenInteractive</c>).
    /// </para>
    /// <para>
    /// Der Eintrag wird wie ein normal erworbenes Token behandelt und von
    /// <see cref="GetTokenAsync"/> bevorzugt verwendet, solange es gültig ist.
    /// Wenn das Token abläuft, wird beim nächsten Aufruf von
    /// <see cref="GetTokenAsync"/> der übergebene <c>acquire</c>-Delegate
    /// (z. B. der Confidential-Client) wieder herangezogen.
    /// </para>
    /// </remarks>
    /// <param name="tenantId">TenantId, für die das Token gilt.</param>
    /// <param name="scope">
    /// Scope/Resource, z. B. <c>https://graph.microsoft.com/.default</c>
    /// oder ein benutzerbezogener Scope wie <c>User.Read</c>.
    /// </param>
    /// <param name="entry">Das zu setzende Token samt Ablaufzeitpunkt.</param>
    public void SetToken(string tenantId, string scope, TokenEntry entry)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(tenantId);
        ArgumentException.ThrowIfNullOrWhiteSpace(scope);
        ArgumentNullException.ThrowIfNull(entry);

        var key        = BuildKey(tenantId, scope);
        var cacheEntry = _store.GetOrAdd(key, _ => new CacheEntry());

        Volatile.Write(ref cacheEntry.Token, entry);
        Interlocked.Increment(ref cacheEntry.AcquisitionCount);
        Interlocked.Increment(ref _globalAcquisitions);

        _observer?.Info(
            AzureApiLogEventKind.Identity,
            $"Token set manually (Scope={scope}, Expires={entry.ExpiresAt:O}).",
            subSource: "TokenStore",
            tenantId: tenantId);
    }

    /// <summary>
    /// Prüft, ob für Tenant+Scope aktuell ein noch mindestens 5 Minuten gültiges Token
    /// im Cache vorhanden ist. Ruft <b>keine</b> Tokenakquise aus.
    /// </summary>
    internal bool HasValidToken(string tenantId, string scope)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(tenantId);
        ArgumentException.ThrowIfNullOrWhiteSpace(scope);

        var key = BuildKey(tenantId, scope);

        if (!_store.TryGetValue(key, out var entry))
            return false;

        var cached = Volatile.Read(ref entry.Token);
        return cached is not null &&
               DateTimeOffset.UtcNow < cached.ExpiresAt.AddMinutes(-5);
    }
}