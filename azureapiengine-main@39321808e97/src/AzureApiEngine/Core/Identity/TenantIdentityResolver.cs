using System;
using System.Collections.Concurrent;

namespace AzureApiEngine;

/// <summary>
/// Normalisiert Tenant-Input (GUID, Domain oder Tenantname) in eine
/// <see cref="TenantIdentity"/>. Zusätzlich wird ein interner Cache
/// von bekannten TenantIds und -Domänen geführt, damit einmal bekannte
/// Zuordnungen wiederverwendet werden können.
/// </summary>
internal sealed class TenantIdentityResolver
{
    private readonly ConcurrentDictionary<Guid, string> _tenantIdToDomain = new();
    private readonly ConcurrentDictionary<string, Guid> _domainToTenantId =
        new(StringComparer.OrdinalIgnoreCase);

    /// <summary>
    /// Registriert eine bekannte Zuordnung aus TenantId und Tenant-Domäne.
    /// Wird z. B. nach erfolgreicher Tokenakquise oder beim Laden des
    /// <see cref="ServicePrincipalCatalog"/> verwendet, um spätere
    /// Auflösungen ohne zusätzliche Discovery durchführen zu können.
    /// </summary>
    /// <param name="tenantId">TenantId (GUID) des Tenants.</param>
    /// <param name="tenantDomain">Default- oder verifizierte Domäne des Tenants.</param>
    public void RegisterMapping(Guid tenantId, string tenantDomain)
    {
        if (tenantId == Guid.Empty)
            return;
        if (string.IsNullOrWhiteSpace(tenantDomain))
            return;

        var normalizedDomain = tenantDomain.Trim();

        // Domain → TenantId immer registrieren
        _domainToTenantId[normalizedDomain] = tenantId;

        // TenantId → Domain nur setzen, wenn noch keine bevorzugte Domäne bekannt ist.
        // Auf diese Weise kann z. B. die Default-Domäne aus der Storage Table oder
        // eine andere zuverlässige Quelle als erste/primäre Domäne etabliert werden.
        _tenantIdToDomain.TryAdd(tenantId, normalizedDomain);
    }

    /// <summary>
    /// Prüft, ob für eine TenantId bereits eine bevorzugte Domäne registriert ist.
    /// </summary>
    /// <param name="tenantId">TenantId (GUID) des Tenants.</param>
    /// <returns>
    /// true, wenn eine Zuordnung existiert; andernfalls false.
    /// </returns>
    public bool HasDomainMapping(Guid tenantId)
    {
        if (tenantId == Guid.Empty)
            return false;

        return _tenantIdToDomain.ContainsKey(tenantId);
    }

    /// <summary>
    /// Versucht, aus einem Input (GUID, Domain oder Name) eine
    /// <see cref="TenantIdentity"/> ausschließlich anhand des internen
    /// Caches zu ermitteln. Gibt null zurück, wenn keine Zuordnung
    /// bekannt ist.
    /// </summary>
    /// <param name="input">Tenant-Input (GUID, Domain oder Name).</param>
    public TenantIdentity? TryResolveFromCache(string input)
    {
        if (string.IsNullOrWhiteSpace(input))
            return null;

        var trimmed = input.Trim();

        // GUID → direkt TenantId nutzen, Domäne ggf. aus Cache
        if (Guid.TryParse(trimmed, out var guid))
        {
            if (_tenantIdToDomain.TryGetValue(guid, out var domain))
            {
                return new TenantIdentity(guid, domain, trimmed);
            }

            // keine bekannte Domäne → keine Cache-Auflösung
            return null;
        }

        // Domäne → versuchen, GUID aus Cache zu holen
        if (trimmed.Contains('.', StringComparison.Ordinal))
        {
            if (_domainToTenantId.TryGetValue(trimmed, out var tid))
            {
                return new TenantIdentity(tid, trimmed, trimmed);
            }

            return null;
        }

        // Name ohne Punkt → Cache kann hier nichts tun
        return null;
    }

    /// <summary>
    /// Normalisiert einen Benutzerinput (GUID, Domain, URL oder Tenantname)
    /// in eine <see cref="TenantIdentity"/>. Verwendet zunächst den
    /// internen Cache und fällt bei Unbekanntheit auf eine einheitliche
    /// Domänen-Normalisierung über <see cref="TenantInputNormalizer"/>
    /// zurück.
    /// </summary>
    /// <param name="input">
    /// Tenant-Input (GUID, Domain, URL oder Tenantname).
    /// Beispiele: "contoso", "contoso.com", "https://contoso.com",
    /// "contoso.onmicrosoft.com", "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee".
    /// </param>
    public TenantIdentity Resolve(string input)
    {
        if (string.IsNullOrWhiteSpace(input))
            throw new ArgumentException("Tenant input must not be null or empty.", nameof(input));

        var trimmed = input.Trim();

        // 1) Versuchen, aus Cache zu lesen
        var cached = TryResolveFromCache(trimmed);
        if (cached is not null)
            return cached;

        // 2) GUID → TenantId bekannt, aber keine Domäne bekannt
        if (Guid.TryParse(trimmed, out var guid))
        {
            // Domäne bleibt null, bis sie aus verlässlichen Quellen (Storage Table, Token)
            // gelernt wurde.
            return new TenantIdentity(guid, tenantDomain: null, trimmed);
        }

        // 3) Für alle Nicht-GUID-Inputs (Domäne, URL, Name) eine Domäne über
        // TenantInputNormalizer ableiten (z.B. URI.Host, Domain oder Name+".onmicrosoft.com").
        var tenantDomain = TenantInputNormalizer.GetTenantDomain(trimmed);
        return new TenantIdentity(tenantId: null, tenantDomain, trimmed);
    }
}