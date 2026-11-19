using System;
using System.Collections.Generic;
using System.Threading;
using System.Threading.Tasks;

namespace AzureApiEngine;

/// <summary>
/// Konkrete Implementierung von <see cref="IAzureApiIdentityService"/>,
/// die direkt auf einer <see cref="AzureApiEngine"/>-Instanz aufsetzt.
/// <para>
/// Sie bietet anderen C#-Projekten einen stabilen Einstiegspunkt in die
/// Tenant- und Service-Principal-Funktionen der Engine, ohne dass interne
/// Typen (z.B. <see cref="TenantIdentity"/> oder
/// <see cref="ServicePrincipalEntry"/>) exponiert werden.
/// </para>
/// </summary>
public sealed class AzureApiIdentityService : IAzureApiIdentityService
{
    /// <summary>
    /// Zugehörige <see cref="AzureApiEngine"/>-Instanz.
    /// </summary>
    public AzureApiEngine Engine { get; }

    /// <summary>
    /// Erstellt eine neue <see cref="AzureApiIdentityService"/>-Instanz.
    /// </summary>
    /// <param name="engine">
    /// Engine, deren Identity-Funktionalität gekapselt werden soll.
    /// </param>
    public AzureApiIdentityService(AzureApiEngine engine)
    {
        Engine = engine ?? throw new ArgumentNullException(nameof(engine));
    }

    /// <inheritdoc />
    public TenantIdentityInfo ResolveTenant(string input)
    {
        var ti = Engine.TenantResolver.Resolve(input);
        return new TenantIdentityInfo(ti.TenantId, ti.TenantDomain, ti.Input);
    }

    /// <inheritdoc />
    public async Task<Guid?> TryResolveTenantIdAsync(
        string   input,
        bool     useAnonymousDiscovery = true,
        TimeSpan? timeout              = null,
        CancellationToken ct           = default)
    {
        if (string.IsNullOrWhiteSpace(input))
            throw new ArgumentException("Input must not be null or empty.", nameof(input));

        var trimmed = input.Trim();

        // 1) GUID direkt zurückgeben (zentraler Helper)
        if (TenantInputNormalizer.TryParseGuid(trimmed, out var guid))
            return guid;

        // 2) Versuchen, über den internen Cache zu lösen
        var resolver = Engine.TenantResolver;
        var cached   = resolver.TryResolveFromCache(trimmed);
        if (cached is not null && cached.TenantId is Guid cachedGuid)
            return cachedGuid;

        // 3) Optionaler Discovery-Fallback, global über useAnonymousDiscovery gesteuert
        if (!useAnonymousDiscovery)
            return null;

        var tenantDomain     = TenantInputNormalizer.GetTenantDomain(trimmed);
        var effectiveTimeout = timeout ?? TimeSpan.FromSeconds(15);

        return await TenantDiscoveryHelper
            .TryResolveTenantIdFromDomainAsync(tenantDomain, effectiveTimeout, ct)
            .ConfigureAwait(false);
    }

    /// <inheritdoc />
    public bool HasServicePrincipalCatalog
        => Engine.ServicePrincipalCatalog is not null &&
           Engine.Options.StorageTableConfig is not null;

    /// <inheritdoc />
    public async Task<IReadOnlyList<ServicePrincipalInfo>> GetAllServicePrincipalsAsync(
        CancellationToken ct = default)
    {
        var catalog = EnsureCatalogAvailable();
        await catalog.EnsureLoadedAsync(ct).ConfigureAwait(false);

        var entries = catalog.GetAllEntries();
        return ProjectToInfo(entries);
    }

    /// <inheritdoc />
    public async Task<IReadOnlyList<ServicePrincipalInfo>> GetServicePrincipalsForTenantAsync(
        string tenant,
        CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(tenant))
            throw new ArgumentException("Tenant must not be null or empty.", nameof(tenant));

        var catalog = EnsureCatalogAvailable();
        await catalog.EnsureLoadedAsync(ct).ConfigureAwait(false);

        // TenantInput normalisieren
        var identity = Engine.TenantResolver.Resolve(tenant);
        var entries  = catalog.FindEntriesForTenant(identity);

        return ProjectToInfo(entries);
    }

    /// <inheritdoc />
    public async Task<IReadOnlyList<ServicePrincipalInfo>> GetServicePrincipalsByClientIdAsync(
        Guid clientId,
        CancellationToken ct = default)
    {
        if (clientId == Guid.Empty)
            throw new ArgumentException("ClientId must not be empty.", nameof(clientId));

        var catalog = EnsureCatalogAvailable();
        await catalog.EnsureLoadedAsync(ct).ConfigureAwait(false);

        var entries = catalog.FindByClientId(clientId);
        return ProjectToInfo(entries);
    }

    /// <inheritdoc />
    public async Task<IReadOnlyList<ServicePrincipalInfo>> GetServicePrincipalsByDisplayNameAsync(
        string displayName,
        CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(displayName))
            throw new ArgumentException("DisplayName must not be null or empty.", nameof(displayName));

        var catalog = EnsureCatalogAvailable();
        await catalog.EnsureLoadedAsync(ct).ConfigureAwait(false);

        var entries = catalog.FindByDisplayName(displayName);
        return ProjectToInfo(entries);
    }

    /// <inheritdoc />
    public async Task<IReadOnlyList<ServicePrincipalInfo>> GetServicePrincipalsByDisplayNameLikeAsync(
        string pattern,
        CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(pattern))
            throw new ArgumentException("Pattern must not be null or empty.", nameof(pattern));

        var catalog = EnsureCatalogAvailable();
        await catalog.EnsureLoadedAsync(ct).ConfigureAwait(false);

        var entries = catalog.FindByDisplayNameLike(pattern);
        return ProjectToInfo(entries);
    }

    /// <inheritdoc />
    public async Task<IReadOnlyList<ServicePrincipalInfo>> GetServicePrincipalsByScopeKindAsync(
        ApiResourceScope scopeKind,
        CancellationToken ct = default)
    {
        var catalog = EnsureCatalogAvailable();
        await catalog.EnsureLoadedAsync(ct).ConfigureAwait(false);

        var entries = catalog.FindByScopeKind(scopeKind);
        return ProjectToInfo(entries);
    }

    /// <inheritdoc />
    public async Task<IReadOnlyList<ServicePrincipalInfo>> GetServicePrincipalsByDisplayNameSmartAsync(
        string          displayName,
        Guid?           tenantIdFilter   = null,
        string?         tenantDomain     = null,
        ApiResourceScope? scopeKindFilter = null,
        CancellationToken ct             = default)
    {
        if (string.IsNullOrWhiteSpace(displayName))
            throw new ArgumentException("DisplayName must not be null or empty.", nameof(displayName));

        var catalog = EnsureCatalogAvailable();
        await catalog.EnsureLoadedAsync(ct).ConfigureAwait(false);

        var pattern     = displayName ?? string.Empty;
        var hasWildcard = pattern.Contains("*", StringComparison.Ordinal) ||
                          pattern.Contains("?", StringComparison.Ordinal);

        IReadOnlyList<ServicePrincipalEntry> initial;

        if (!hasWildcard)
        {
            // Zuerst exakte Treffer
            var exact = catalog.FindByDisplayName(pattern);
            initial = exact.Count > 0
                ? exact
                : catalog.FindByDisplayNameLike(pattern);
        }
        else
        {
            initial = catalog.FindByDisplayNameLike(pattern);
        }

        var filteredEntries = FilterEntries(initial, tenantIdFilter, tenantDomain, scopeKindFilter);
        return ProjectToInfo(filteredEntries);
    }

    /// <summary>
    /// Wendet zusätzliche Filter (TenantIdFilter, TenantDomain, ScopeKind) auf eine
    /// Menge von ServicePrincipalEntry-Instanzen an. Alle gesetzten Filter werden als
    /// logisches UND interpretiert.
    /// </summary>
    /// <param name="entries">Eingangsliste von ServicePrincipalEntry.</param>
    /// <param name="tenantIdFilter">Optionaler TenantId-Filter.</param>
    /// <param name="tenantDomain">Optionale Tenant-Domäne.</param>
    /// <param name="scopeKindFilter">Optionaler ScopeKind-Filter.</param>
    private static List<ServicePrincipalEntry> FilterEntries(
        IReadOnlyList<ServicePrincipalEntry> entries,
        Guid?           tenantIdFilter,
        string?         tenantDomain,
        ApiResourceScope? scopeKindFilter)
    {
        var result = new List<ServicePrincipalEntry>(entries.Count);

        foreach (var e in entries)
        {
            if (tenantIdFilter.HasValue && e.TenantId != tenantIdFilter.Value)
                continue;

            if (!string.IsNullOrWhiteSpace(tenantDomain) &&
                !TenantDomainHelper.DomainMatches(e, tenantDomain!))
                continue;

            if (scopeKindFilter.HasValue &&
                scopeKindFilter.Value != ApiResourceScope.Default &&
                e.ScopeKind != scopeKindFilter.Value)
                continue;

            result.Add(e);
        }

        return result;
    }

    /// <summary>
    /// Stellt sicher, dass ein <see cref="ServicePrincipalCatalog"/> verfügbar ist
    /// und gibt ihn zurück. Andernfalls wird eine <see cref="InvalidOperationException"/>
    /// mit einer aussagekräftigen Fehlermeldung geworfen.
    /// </summary>
    private ServicePrincipalCatalog EnsureCatalogAvailable()
    {
        if (Engine.Options.StorageTableConfig is null)
        {
            throw new InvalidOperationException(
                "The AzureApiEngine has no StorageTableConfig configured. " +
                "Service principal information from a Storage Table is not available. " +
                "Create the engine with StorageTableConfig/IdentityConfig to enable this feature.");
        }

        if (Engine.ServicePrincipalCatalog is null)
        {
            throw new InvalidOperationException(
                "The AzureApiEngine did not initialize a ServicePrincipalCatalog. " +
                "Ensure the engine was created with a valid StorageTableConfig.");
        }

        return Engine.ServicePrincipalCatalog;
    }

    /// <summary>
    /// Projiziert interne <see cref="ServicePrincipalEntry"/>-Instanzen in
    /// öffentliche <see cref="ServicePrincipalInfo"/>-DTOs.
    /// </summary>
    private static IReadOnlyList<ServicePrincipalInfo> ProjectToInfo(
        IReadOnlyList<ServicePrincipalEntry> entries)
    {
        if (entries.Count == 0)
            return Array.Empty<ServicePrincipalInfo>();

        var result = new List<ServicePrincipalInfo>(entries.Count);

        foreach (var e in entries)
        {
            var info = new ServicePrincipalInfo
            {
                TenantId              = e.TenantId,
                TenantInitialDomain   = e.TenantInitialDomain,
                TenantDefaultDomain   = e.TenantDefaultDomain,
                TenantVerifiedDomains = e.TenantVerifiedDomains,
                DisplayName           = e.DisplayName,
                ClientId              = e.ClientId,
                CertificateThumbprint = e.CertificateThumbprint,
                ScopeKind             = e.ScopeKind
            };

            result.Add(info);
        }

        return result;
    }
}