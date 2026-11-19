using System;

namespace AzureApiEngine;

/// <summary>
/// Hilfsfunktionen zur Normalisierung von Tenant-Input (GUID, Domäne, URL, Name)
/// für Discovery- und Auflösungsszenarien.
/// </summary>
/// <remarks>
/// <para>
/// Diese Klasse kapselt ausschließlich String-Normalisierung und enthält
/// keinerlei HTTP- oder JSON-Logik. Die eigentliche Discovery erfolgt
/// weiterhin über <see cref="TenantDiscoveryHelper"/>.
/// </para>
/// </remarks>
internal static class TenantInputNormalizer
{
    /// <summary>
    /// Versucht, aus einem Tenant-Input direkt eine Guid zu lesen.
    /// </summary>
    /// <param name="input">Tenant-Input (GUID, Domäne, URL oder Name).</param>
    /// <param name="tenantId">Ausgelesene Guid, falls der Input eine Guid ist.</param>
    /// <returns>
    /// <c>true</c>, wenn der Input eine gültige Guid war; andernfalls <c>false</c>.
    /// </returns>
    public static bool TryParseGuid(string input, out Guid tenantId)
    {
        tenantId = default;

        if (string.IsNullOrWhiteSpace(input))
            return false;

        return Guid.TryParse(input.Trim(), out tenantId);
    }

    /// <summary>
    /// Leitet aus einem allgemeinen Tenant-Input (Domäne, URL oder Name)
    /// eine Tenant-Domäne ab.
    /// </summary>
    /// <param name="input">
    /// Tenant-Input (z.B. "contoso", "contoso.com",
    /// "https://contoso.com", "contoso.onmicrosoft.com").
    /// </param>
    /// <returns>
    /// Eine abgeleitete Tenant-Domäne, z.B. "contoso.com"
    /// oder "contoso.onmicrosoft.com".
    /// </returns>
    /// <exception cref="ArgumentException">
    /// Wird geworfen, wenn <paramref name="input"/> null oder leer ist.
    /// </exception>
    public static string GetTenantDomain(string input)
    {
        if (string.IsNullOrWhiteSpace(input))
            throw new ArgumentException("Tenant input must not be null or empty.", nameof(input));

        var trimmed = input.Trim();

        // 1) URI → Host als Domäne nutzen
        if (Uri.TryCreate(trimmed, UriKind.Absolute, out var uri))
        {
            return uri.Host;
        }

        // 2) Wenn Punkt enthalten → Domäne
        if (trimmed.Contains('.', StringComparison.Ordinal))
        {
            return trimmed;
        }

        // 3) Tenantname ohne Punkt → ".onmicrosoft.com" anhängen
        return trimmed + ".onmicrosoft.com";
    }
}