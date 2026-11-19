using System;
using System.Threading;
using System.Threading.Tasks;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Koordiniert Tenantauflösung, Service-Principal-Auswahl, MSAL-Registrierungen
/// und Tokenakquise für die AzureApiEngine.
/// </summary>
/// <remarks>
/// <para>
/// Der <see cref="IdentityCoordinator"/> ist die zentrale Schicht für alle
/// Identitäts- und Token-bezogenen Entscheidungen:
/// </para>
/// <list type="bullet">
///   <item><description>
///     Normalisierung von Tenant-Input (GUID, Domain, Tenantname) in eine
///     <see cref="TenantIdentity"/> über den <see cref="TenantIdentityResolver"/>.
///   </description></item>
///   <item><description>
///     Auswahl von Service Principals aus dem <see cref="ServicePrincipalCatalog"/>
///     (Storage Table), inkl. Zertifikats-Handling über <see cref="CertificateCache"/>.
///   </description></item>
///   <item><description>
///     Tokenakquise über den <see cref="IMultiTenantMsalProvider"/> und Caching im
///     <see cref="TokenIsolationStore"/> mit Isolation pro Tenant+Scope.
///   </description></item>
///   <item><description>
///     Pflege eines konsistenten Mappings zwischen Tenant-GUIDs und bekannten Domänen
///     (z. B. <c>contoso.onmicrosoft.com</c>, <c>contoso.com</c>) über den
///     <see cref="TenantIdentityResolver"/>. Dieses Mapping wird sowohl von
///     <c>Register-AzureApiTenant</c> als auch von <c>Connect-AzureApiEngine</c>
///     und laufender Tokenakquise genutzt, sodass spätere Requests mit
///     unterschiedlichen, aber gültigen Bezeichnern auf denselben Tenant
///     abgebildet werden.
///   </description></item>
/// </list>
/// <para>
/// Die einzige „Quelle der Wahrheit“ für die Tenant-Identität ist die GUID,
/// die aus Tokenakquisen (AuthenticationResult.TenantId) gewonnen wird.
/// Domänen und Authority-Werte werden als alternative Schlüssel auf diese GUID
/// gemappt und dienen hauptsächlich der Wiedererkennung von Benutzerinput.
/// </para>
/// </remarks>
internal sealed class IdentityCoordinator : IDisposable
{
    private readonly AzureApiEngine           _engine;
    private readonly TenantIdentityResolver   _tenantResolver;
    private readonly CertificateCache         _certificateCache;
    private readonly ServicePrincipalCatalog? _catalog;
    private readonly IMultiTenantMsalProvider _msal;
    private readonly TokenIsolationStore      _tokenStore;
    private readonly IAzureApiObserver?       _observer;

    private readonly string? _defaultServicePrincipalName;
    private readonly Guid?   _defaultServicePrincipalClientId;
    private readonly bool    _enableTenantDiscoveryFallback;

    /// <summary>
    /// Erstellt einen neuen <see cref="IdentityCoordinator"/>.
    /// </summary>
    /// <param name="engine">Zugehörige Engine-Instanz.</param>
    /// <param name="tenantResolver">Resolver für Tenant-Input.</param>
    /// <param name="certificateCache">Zertifikats-Cache.</param>
    /// <param name="catalog">Optionaler Service-Principal-Katalog.</param>
    /// <param name="msal">MSAL-Provider der Engine.</param>
    /// <param name="tokenStore">Token-Store der Engine.</param>
    /// <param name="observer">Optionaler Observer für Identity-bezogene Logs.</param>
    /// <param name="defaultServicePrincipalName">
    /// Optionaler Default-ServicePrincipalName (exklusive zu <paramref name="defaultServicePrincipalClientId"/>).
    /// </param>
    /// <param name="defaultServicePrincipalClientId">
    /// Optionale Default-ClientId (exklusive zu <paramref name="defaultServicePrincipalName"/>).
    /// </param>
    /// <param name="enableTenantDiscoveryFallback">
    /// Wenn true, wird als letzter Fallback eine Tenant-Discovery über den öffentlichen Endpunkt versucht.
    /// </param>
    public IdentityCoordinator(
        AzureApiEngine           engine,
        TenantIdentityResolver   tenantResolver,
        CertificateCache         certificateCache,
        ServicePrincipalCatalog? catalog,
        IMultiTenantMsalProvider msal,
        TokenIsolationStore      tokenStore,
        IAzureApiObserver?       observer,
        string?                  defaultServicePrincipalName,
        Guid?                    defaultServicePrincipalClientId,
        bool                     enableTenantDiscoveryFallback)
    {
        _engine         = engine ?? throw new ArgumentNullException(nameof(engine));
        _tenantResolver = tenantResolver ?? throw new ArgumentNullException(nameof(tenantResolver));
        _certificateCache = certificateCache ?? throw new ArgumentNullException(nameof(certificateCache));
        _catalog          = catalog;
        _msal             = msal ?? throw new ArgumentNullException(nameof(msal));
        _tokenStore       = tokenStore ?? throw new ArgumentNullException(nameof(tokenStore));
        _observer         = observer;

        if (!string.IsNullOrWhiteSpace(defaultServicePrincipalName) &&
            defaultServicePrincipalClientId.HasValue)
        {
            throw new ArgumentException(
                "Only one of defaultServicePrincipalName or defaultServicePrincipalClientId may be specified.");
        }

        _defaultServicePrincipalName     = defaultServicePrincipalName;
        _defaultServicePrincipalClientId = defaultServicePrincipalClientId;
        _enableTenantDiscoveryFallback   = enableTenantDiscoveryFallback;
    }

    /// <summary>
    /// Normalisiert einen Tenant-Input in eine <see cref="TenantIdentity"/>.
    /// </summary>
    /// <param name="tenantInput">Benutzerinput (GUID, Domain oder Name).</param>
    public TenantIdentity ResolveTenant(string tenantInput)
        => _tenantResolver.Resolve(tenantInput);

    /// <summary>
    /// Liefert ein gültiges Access Token für einen Request. Berücksichtigt TokenStore,
    /// manuelle Registrierungen, Storage-Table-basierten ServicePrincipal-Katalog und
    /// optional Tenant-Discovery als Fallback.
    /// </summary>
    /// <param name="tenantInput">Tenant-Input (GUID, Domain oder Name).</param>
    /// <param name="scope">Ressourcen-Scope (z. B. https://graph.microsoft.com/.default).</param>
    /// <param name="scopeKind">ScopeKind (Graph/Arm/KeyVault/Storage/Default).</param>
    /// <param name="perRequestSpName">Optionaler ServicePrincipalName für diesen Request.</param>
    /// <param name="perRequestSpClientId">Optionale ClientId für diesen Request.</param>
    /// <param name="ct">CancellationToken.</param>
    /// <returns>Ein gültiges Access Token.</returns>
    public async Task<string> GetTokenAsync(
        string tenantInput,
        string scope,
        ApiResourceScope scopeKind,
        string? perRequestSpName,
        Guid?   perRequestSpClientId,
        CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(scope))
            throw new ArgumentException("Scope must not be null or empty.", nameof(scope));

        // EngineToken immer berücksichtigen: alle Identity-Operationen müssen auf
        // Engine-Stop/Dispose reagieren. Gleichzeitig kann der Aufrufer ein
        // eigenes Token (z.B. Cmdlet-Timeout) übergeben.
        using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(_engine.EngineToken, ct);
        var effectiveCt     = linkedCts.Token;

        if (effectiveCt.IsCancellationRequested)
            throw new OperationCanceledException(effectiveCt);

        // Flags für Diagnostik
        bool hadCacheKeyTenant   = false;
        bool hadMsalApp          = false;
        bool hadCatalog          = _catalog is not null;
        bool hadSpEntryForTenant = false;
        bool discoveryAttempted  = false;
        bool discoverySucceeded  = false;

        // 1) TenantInput normalisieren (GUID/Domain/Name).
        var tenant         = ResolveTenant(tenantInput);
        var tenantGuidText = tenant.TenantId?.ToString("D");

        // 2) Key für TokenStore/MSAL bestimmen:
        //    bevorzugt Tenant-GUID, wenn bereits bekannt, sonst Domäne (falls vorhanden).
        var cacheKeyTenant = tenant.TenantId?.ToString("D") ?? tenant.TenantDomain;

        if (!string.IsNullOrWhiteSpace(cacheKeyTenant))
        {
            hadCacheKeyTenant = true;
        }
        else
        {
            _observer?.Warn(
                AzureApiLogEventKind.Identity,
                $"No cache key available for tenant input '{tenantInput}' (Scope={scope}). TenantId={tenantGuidText ?? "<none>"}, TenantDomain=<none>.",
                tenantId: tenantGuidText,
                subSource: "IdentityCoordinator");
        }

        // 3) Fast-Path: vorhandenes, gültiges Token aus dem TokenStore.
        if (hadCacheKeyTenant &&
            _tokenStore.HasValidToken(cacheKeyTenant!, scope))
        {
            _observer?.Debug(
                AzureApiLogEventKind.Identity,
                $"Using cached token (TenantKey={cacheKeyTenant}, Scope={scope}).",
                tenantId: tenantGuidText,
                subSource: "IdentityCoordinator");

            var token = await _tokenStore.GetTokenAsync(
                    cacheKeyTenant!,
                    scope,
                    () => Task.FromResult(new TokenEntry(string.Empty, DateTimeOffset.UtcNow)),
                    effectiveCt)
                .ConfigureAwait(false);

            return token;
        }

        // 4) Bereits explizit registrierte MSAL-App (Register-AzureApiTenant).
        if (hadCacheKeyTenant &&
            _msal.CanAcquire(cacheKeyTenant!, scopeKind))
        {
            hadMsalApp = true;

            _observer?.Debug(
                AzureApiLogEventKind.Identity,
                $"Acquiring token via existing MSAL app (TenantKey={cacheKeyTenant}, Scope={scope}, ScopeKind={scopeKind}).",
                tenantId: tenantGuidText,
                subSource: "IdentityCoordinator");

            var entry = await _msal.AcquireAsync(cacheKeyTenant!, scope, scopeKind, effectiveCt).ConfigureAwait(false);
            var effectiveTenantKey = entry.TenantId ?? cacheKeyTenant!;

            // Tenant-GUID aus dem Token lernen und mit bekannten Domänen verknüpfen.
            RegisterTenantMappingFromToken(entry, tenant);

            if (!string.IsNullOrWhiteSpace(effectiveTenantKey))
                _tokenStore.SetToken(effectiveTenantKey, scope, entry);

            _observer?.Debug(
                AzureApiLogEventKind.Identity,
                $"Token acquired via existing MSAL app (TenantKey={cacheKeyTenant}, EffectiveTenant={entry.TenantId}, Scope={scope}).",
                tenantId: entry.TenantId,
                subSource: "IdentityCoordinator");

            return entry.Token;
        }

        // 5) Storage-Table-Katalog (wenn vorhanden) → ServicePrincipal anhand ScopeKind/Name/ClientId auswählen.
        if (_catalog is not null)
        {
            await _catalog.EnsureLoadedAsync(effectiveCt).ConfigureAwait(false);

            var spEntry = _catalog.TrySelectServicePrincipal(
                tenant,
                scopeKind,
                perRequestSpName ?? _defaultServicePrincipalName,
                perRequestSpClientId ?? _defaultServicePrincipalClientId);

            if (spEntry is not null)
            {
                hadSpEntryForTenant = true;

                _observer?.Debug(
                    AzureApiLogEventKind.Identity,
                    $"Using ServicePrincipal '{spEntry.DisplayName}' (ClientId={spEntry.ClientId}, ScopeKind={spEntry.ScopeKind}, Scope={scope}).",
                    tenantId: spEntry.TenantId.ToString("D"),
                    subSource: "IdentityCoordinator");

                var cert = _certificateCache.GetCertificate(spEntry.CertificateThumbprint);

                var msalTenantKey = spEntry.TenantId != Guid.Empty
                    ? spEntry.TenantId.ToString("D")
                    : tenant.TenantDomain ?? tenant.Input;

                _msal.RegisterTenantWithCertificate(
                    msalTenantKey,
                    spEntry.ClientId.ToString("D"),
                    cert,
                    spEntry.ScopeKind);

                var entry = await _msal.AcquireAsync(msalTenantKey, scope, spEntry.ScopeKind, effectiveCt).ConfigureAwait(false);
                var effectiveTenantKey = entry.TenantId ?? msalTenantKey;

                RegisterTenantMappingFromToken(entry, tenant, spEntry.TenantDefaultDomain);

                if (!string.IsNullOrWhiteSpace(effectiveTenantKey))
                    _tokenStore.SetToken(effectiveTenantKey, scope, entry);

                _observer?.Debug(
                    AzureApiLogEventKind.Identity,
                    $"Token acquired via ServicePrincipal '{spEntry.DisplayName}' (TenantKey={msalTenantKey}, EffectiveTenant={entry.TenantId}, Scope={scope}).",
                    tenantId: entry.TenantId,
                    subSource: "IdentityCoordinator");

                return entry.Token;
            }
        }

        // 6) Optionaler Discovery-Fallback: zentral über IdentityService,
        // gesteuert durch EnableTenantDiscoveryFallback-Option der Engine.
        if (_enableTenantDiscoveryFallback &&
            tenant.TenantId is null &&
            !string.IsNullOrWhiteSpace(tenant.TenantDomain))
        {
            discoveryAttempted = true;

            _observer?.Debug(
                AzureApiLogEventKind.Identity,
                $"Attempting tenant discovery (TenantDomain={tenant.TenantDomain}, Scope={scope}).",
                subSource: "IdentityCoordinator");

            var identityService = _engine.CreateIdentityService();
            var discovered = await identityService
                .TryResolveTenantIdAsync(
                    tenant.TenantDomain,
                    useAnonymousDiscovery: true,
                    timeout: TimeSpan.FromSeconds(15),
                    ct: effectiveCt)
                .ConfigureAwait(false);

            if (discovered.HasValue)
            {
                discoverySucceeded = true;

                tenant         = new TenantIdentity(discovered.Value, tenant.TenantDomain, tenant.Input);
                tenantGuidText = tenant.TenantId?.ToString("D");

                // Mapping zwischen GUID und Domäne registrieren.
                _tenantResolver.RegisterMapping(tenant.TenantId!.Value, tenant.TenantDomain!);

                _observer?.Info(
                    AzureApiLogEventKind.Identity,
                    $"Tenant discovery resolved domain '{tenant.TenantDomain}' to TenantId={tenantGuidText}.",
                    tenantId: tenantGuidText,
                    subSource: "IdentityCoordinator");

                var guid = tenant.TenantId ?? throw new InvalidOperationException("TenantId must not be null after discovery.");
                cacheKeyTenant     = guid.ToString("D");
                hadCacheKeyTenant  = true;

                // Nach Discovery erneut TokenStore und MSAL prüfen.
                if (_tokenStore.HasValidToken(cacheKeyTenant, scope))
                {
                    var token = await _tokenStore.GetTokenAsync(
                            cacheKeyTenant,
                            scope,
                            () => Task.FromResult(new TokenEntry(string.Empty, DateTimeOffset.UtcNow)),
                            effectiveCt)
                        .ConfigureAwait(false);

                    return token;
                }

                if (_msal.CanAcquire(cacheKeyTenant, scopeKind))
                {
                    hadMsalApp = true;

                    _observer?.Debug(
                        AzureApiLogEventKind.Identity,
                        $"Acquiring token via existing MSAL app after discovery (TenantId={cacheKeyTenant}, Scope={scope}, ScopeKind={scopeKind}).",
                        tenantId: cacheKeyTenant,
                        subSource: "IdentityCoordinator");

                    var entry = await _msal.AcquireAsync(cacheKeyTenant, scope, scopeKind, effectiveCt).ConfigureAwait(false);
                    var effectiveTenantKey = entry.TenantId ?? cacheKeyTenant;

                    RegisterTenantMappingFromToken(entry, tenant);

                    if (!string.IsNullOrWhiteSpace(effectiveTenantKey))
                        _tokenStore.SetToken(effectiveTenantKey, scope, entry);

                    _observer?.Debug(
                        AzureApiLogEventKind.Identity,
                        $"Token acquired via existing MSAL app after discovery (TenantId={effectiveTenantKey}, Scope={scope}).",
                        tenantId: entry.TenantId,
                        subSource: "IdentityCoordinator");

                    return entry.Token;
                }

                if (_catalog is not null)
                {
                    await _catalog.EnsureLoadedAsync(effectiveCt).ConfigureAwait(false);

                    var spEntry = _catalog.TrySelectServicePrincipal(
                        tenant,
                        scopeKind,
                        perRequestSpName ?? _defaultServicePrincipalName,
                        perRequestSpClientId ?? _defaultServicePrincipalClientId);

                    if (spEntry is not null)
                    {
                        hadSpEntryForTenant = true;

                        var cert = _certificateCache.GetCertificate(spEntry.CertificateThumbprint);

                        var msalTenantKey = spEntry.TenantId != Guid.Empty
                            ? spEntry.TenantId.ToString("D")
                            : tenant.TenantDomain ?? tenant.Input;

                        _msal.RegisterTenantWithCertificate(
                            msalTenantKey,
                            spEntry.ClientId.ToString("D"),
                            cert,
                            spEntry.ScopeKind);

                        var entry = await _msal.AcquireAsync(msalTenantKey, scope, spEntry.ScopeKind, effectiveCt).ConfigureAwait(false);
                        var effectiveTenantKey = entry.TenantId ?? msalTenantKey;

                        RegisterTenantMappingFromToken(entry, tenant, spEntry.TenantDefaultDomain);

                        if (!string.IsNullOrWhiteSpace(effectiveTenantKey))
                            _tokenStore.SetToken(effectiveTenantKey, scope, entry);

                        _observer?.Debug(
                            AzureApiLogEventKind.Identity,
                            $"Token acquired via ServicePrincipal '{spEntry.DisplayName}' after discovery (TenantId={effectiveTenantKey}, Scope={scope}, ScopeKind={spEntry.ScopeKind}).",
                            tenantId: entry.TenantId,
                            subSource: "IdentityCoordinator");

                        return entry.Token;
                    }
                }
            }
            else
            {
                _observer?.Warn(
                    AzureApiLogEventKind.Identity,
                    $"Tenant discovery failed for domain '{tenant.TenantDomain}' (Scope={scope}).",
                    tenantId: null,
                    subSource: "IdentityCoordinator");
            }
        }

        // 7) Kein Tokenpfad verfügbar → aussagekräftige Fehlermeldung und Warn-Log.
        var summary =
            $"TenantInput={tenantInput}, NormalizedTenantId={tenantGuidText ?? "<none>"}, " +
            $"Scope={scope}, ScopeKind={scopeKind}, CacheKeyTenantPresent={hadCacheKeyTenant}, MsalsRegistered={hadMsalApp}, " +
            $"CatalogConfigured={hadCatalog}, CatalogEntryForTenant={hadSpEntryForTenant}, " +
            $"DiscoveryEnabled={_enableTenantDiscoveryFallback}, DiscoveryAttempted={discoveryAttempted}, DiscoverySucceeded={discoverySucceeded}.";

        _observer?.Warn(
            AzureApiLogEventKind.Identity,
            $"No token path available. {summary}",
            tenantId: tenantGuidText,
            subSource: "IdentityCoordinator");

        throw new InvalidOperationException(
            $"No token path available for TenantInput={tenantInput} (NormalizedTenantId={tenantGuidText ?? "<none>"}, Scope={scope}, ScopeKind={scopeKind}). " +
            "Checked TokenStore, MSAL registrations and optional ServicePrincipal catalog. " +
            "Use Register-AzureApiTenant, configure a ServicePrincipal entry in the Storage Table, " +
            "or use Connect-AzureApiEngine for user tokens. " +
            $"Details: {summary}");
    }

    /// <summary>
    /// Registriert Mappings im <see cref="TenantIdentityResolver"/> auf Basis eines
    /// erworbenen Tokens und einer bekannten <see cref="TenantIdentity"/>.
    /// Optional kann zusätzlich eine bekannte Default-Domäne aus dem Katalog
    /// (z. B. <see cref="ServicePrincipalEntry.TenantDefaultDomain"/>) angegeben werden.
    /// </summary>
    /// <param name="entry">Tokeneintrag mit TenantId (GUID) und Ablaufzeit.</param>
    /// <param name="identity">
    /// Normalisierte TenantIdentity, z. B. aus Benutzerinput (GUID/Domain/Name).
    /// </param>
    /// <param name="additionalDomain">
    /// Optional: zusätzliche Domäne (z. B. Default-Domäne aus der Storage Table),
    /// die ebenfalls auf dieselbe GUID gemappt werden soll.
    /// </param>
    private void RegisterTenantMappingFromToken(
        TokenEntry     entry,
        TenantIdentity identity,
        string?        additionalDomain = null)
    {
        if (!Guid.TryParse(entry.TenantId, out var effGuid))
            return;

        // Bereits vorhandene Zuordnung respektieren:
        var hasMapping = _tenantResolver.HasDomainMapping(effGuid);

        // Domäne aus der normalisierten Identität (falls bekannt) registrieren,
        // wenn noch kein Mapping existiert.
        if (!hasMapping &&
            !string.IsNullOrWhiteSpace(identity.TenantDomain))
        {
            _tenantResolver.RegisterMapping(effGuid, identity.TenantDomain);
            hasMapping = true;
        }

        // Optional: zusätzliche Domäne (z. B. Default-Domäne aus der Storage Table)
        // nur dann als Mapping setzen, wenn noch keine bevorzugte Domäne existiert.
        if (!hasMapping &&
            !string.IsNullOrWhiteSpace(additionalDomain))
        {
            _tenantResolver.RegisterMapping(effGuid, additionalDomain);
            hasMapping = true;
        }

        // Bei interaktiven Logins kann der UPN aus dem Token verwendet werden, um
        // eine weitere verifizierte Domäne zu registrieren, falls noch kein Mapping existiert.
        if (!hasMapping &&
            !string.IsNullOrWhiteSpace(entry.UserPrincipalName) &&
            entry.UserPrincipalName.Contains('@', StringComparison.Ordinal))
        {
            var domain = entry.UserPrincipalName[(entry.UserPrincipalName.IndexOf('@') + 1)..].Trim();
            if (!string.IsNullOrWhiteSpace(domain))
            {
                _tenantResolver.RegisterMapping(effGuid, domain);
            }
        }
    }

    /// <summary>
    /// Gibt interne Ressourcen frei.
    /// </summary>
    public void Dispose()
    {
        _catalog?.Dispose();
        _certificateCache.Dispose();
    }
}