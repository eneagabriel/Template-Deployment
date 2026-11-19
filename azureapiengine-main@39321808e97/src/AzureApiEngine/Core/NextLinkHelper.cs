using System;
using System.Text.Json;

namespace AzureApiEngine;

/// <summary>
/// Hilfsfunktionen zum Auslesen von NextLinks aus JSON-Antworten.
/// </summary>
internal static class NextLinkHelper
{
    /// <summary>
    /// Versucht, @odata.nextLink aus einem JSON-Body zu extrahieren.
    /// </summary>
    public static string? TryGetNextLink(string json)
        => TryGetNextLink(json, "@odata.nextLink");

    /// <summary>
    /// Versucht, eine beliebige NextLink-Property aus einem JSON-Body zu extrahieren
    /// (z.B. "@odata.nextLink", "nextLink").
    /// </summary>
    public static string? TryGetNextLink(string json, string propertyName)
    {
        if (string.IsNullOrWhiteSpace(json))
            return null;

        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;

            if (root.TryGetProperty(propertyName, out var nextEl) &&
                nextEl.ValueKind == JsonValueKind.String)
            {
                return nextEl.GetString();
            }
        }
        catch (JsonException)
        {
        }

        return null;
    }
}