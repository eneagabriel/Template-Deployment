using System;
using System.Net.Http;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace AzureApiEngine;

/// <summary>
/// Hilfsfunktionen zur anonymen Auflösung von TenantIds (GUID) über den
/// öffentlichen OpenID-Discovery-Endpunkt von Azure AD.
/// </summary>
internal static class TenantDiscoveryHelper
{
    private static readonly Regex TenantIdRegex = new(
        @"https://[^/]+/(?<tenantid>[0-9a-fA-F-]+)/",
        RegexOptions.CultureInvariant | RegexOptions.Compiled);

    /// <summary>
    /// Versucht, aus einer Tenant-Domain (z.B. "contoso.com" oder "contoso.onmicrosoft.com")
    /// eine TenantId (GUID) anonym über den OpenID-Discovery-Endpunkt zu ermitteln.
    /// </summary>
    /// <param name="tenantDomain">Tenant-Domain, z.B. "contoso.com".</param>
    /// <param name="timeout">Timeout für die HTTP-Anfrage.</param>
    /// <param name="ct">CancellationToken.</param>
    /// <returns>
    /// Eine TenantId (GUID) oder <c>null</c>, wenn keine konkrete GUID ermittelt werden konnte
    /// oder der Endpunkt keinen Issuer mit GUID zurückliefert.
    /// </returns>
    public static async Task<Guid?> TryResolveTenantIdFromDomainAsync(
        string tenantDomain,
        TimeSpan timeout,
        CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(tenantDomain))
            throw new ArgumentException("Tenant domain must not be null or empty.", nameof(tenantDomain));

        var url = $"https://login.microsoftonline.com/{tenantDomain}/v2.0/.well-known/openid-configuration";

        using var http = new HttpClient
        {
            Timeout = timeout
        };

        HttpResponseMessage response;
        try
        {
            response = await http.GetAsync(url, ct).ConfigureAwait(false);
        }
        catch
        {
            return null;
        }

        if (!response.IsSuccessStatusCode)
            return null;

        var json = await response.Content.ReadAsStringAsync(ct).ConfigureAwait(false);

        try
        {
            using var doc = JsonDocument.Parse(json);

            if (!doc.RootElement.TryGetProperty("issuer", out var issuerEl) ||
                issuerEl.ValueKind != JsonValueKind.String)
            {
                return null;
            }

            var issuer = issuerEl.GetString() ?? string.Empty;
            var m      = TenantIdRegex.Match(issuer);
            if (!m.Success)
                return null;

            var value = m.Groups["tenantid"].Value;
            return Guid.TryParse(value, out var guid) ? guid : null;
        }
        catch (JsonException)
        {
            return null;
        }
    }
}