using System;
using System.Collections.Concurrent;
using System.Security.Cryptography.X509Certificates;

namespace AzureApiEngine;

/// <summary>
/// Kapselt das Caching von X509-Zertifikaten anhand ihres Thumbprints.
/// Verwendet den aktuellen Benutzerzertifikatspeicher (StoreLocation.CurrentUser, StoreName.My)
/// und stellt sicher, dass Thumbprints nur einmal aufgelöst werden.
/// </summary>
internal sealed class CertificateCache : IDisposable
{
    private readonly ConcurrentDictionary<string, X509Certificate2> _cache = new();

    /// <summary>
    /// Sucht ein Zertifikat anhand seines Thumbprints. Verwendet den Cache,
    /// um mehrfaches Öffnen des Zertifikatspeichers zu vermeiden.
    /// </summary>
    /// <param name="thumbprint">Zertifikats-Thumbprint (hexadezimal, Groß/Kleinschreibung egal).</param>
    /// <returns>Gefundenes Zertifikat.</returns>
    /// <exception cref="InvalidOperationException">
    /// Wird geworfen, wenn kein Zertifikat mit diesem Thumbprint gefunden wird.
    /// </exception>
    public X509Certificate2 GetCertificate(string thumbprint)
    {
        if (string.IsNullOrWhiteSpace(thumbprint))
            throw new ArgumentException("Thumbprint must not be null or empty.", nameof(thumbprint));

        var normalized = NormalizeThumbprint(thumbprint);

        return _cache.GetOrAdd(normalized, tp =>
        {
            using var store = new X509Store(StoreName.My, StoreLocation.CurrentUser);
            store.Open(OpenFlags.ReadOnly);

            var found = store.Certificates.Find(
                X509FindType.FindByThumbprint,
                tp,
                validOnly: true);

            if (found.Count == 0)
            {
                throw new InvalidOperationException(
                    $"No valid certificate with thumbprint [{tp}] found in CurrentUser/My store.");
            }

            // Klonen, um den Store gefahrlos schließen zu können
            return new X509Certificate2(found[0]);
        });
    }

    /// <summary>
    /// Normalisiert einen Thumbprint (entfernt Leerzeichen, macht Großbuchstaben).
    /// </summary>
    private static string NormalizeThumbprint(string thumbprint)
        => thumbprint.Replace(" ", string.Empty, StringComparison.Ordinal)
                     .ToUpperInvariant();

    /// <summary>
    /// Gibt alle gecachten Zertifikate frei.
    /// </summary>
    public void Dispose()
    {
        foreach (var kv in _cache)
        {
            kv.Value.Dispose();
        }

        _cache.Clear();
    }
}