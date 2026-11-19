using System;
using System.Management.Automation;

namespace AzureApiEngine.Commands;

/// <summary>
/// Registriert eine App-Registrierung (Client Credentials) für einen Tenant im MSAL-Provider
/// der <see cref="AzureApiEngine"/>.
/// </summary>
/// <remarks>
/// <para>
/// Es werden drei Szenarien unterstützt:
/// </para>
/// <list type="bullet">
///   <item><description>
///     <b>Secret</b>: Es werden TenantId, ClientId und ClientSecret angegeben. Das Cmdlet
///     erstellt eine MSAL-Confidential-Client-App und registriert sie für den angegebenen
///     Tenant und optionalen ApiResourceScope.
///   </description></item>
///   <item><description>
///     <b>Certificate</b>: Es werden TenantId, ClientId und CertificateThumbprint angegeben.
///     Das Cmdlet lädt das Zertifikat aus dem Zertifikatspeicher des aktuellen Benutzers,
///     erstellt eine Confidential-Client-App und registriert diese.
///   </description></item>
///   <item><description>
///     <b>FromCatalog</b> (Storage-Table-basiert): Es werden TenantId und entweder
///     ServicePrincipalDisplayName oder ClientId angegeben. Die Engine muss eine
///     <see cref="StorageTableConfig"/> besitzen; das Cmdlet nutzt dann den
///     <see cref="ServicePrincipalCatalog"/>, um für den Tenant einen passenden
///     Service Principal zu finden (inkl. ClientId, Zertifikats-Thumbprint) und
///     registriert diesen automatisiert im MSAL-Provider der Engine.
///   </description></item>
/// </list>
/// <para>
/// Der Parameter <see cref="ApiResourceScopeName"/> steht in allen ParameterSets optional zur Verfügung
/// und steuert, für welche Ressource (Graph/Arm/KeyVault/Storage oder Default) die App-Registrierung
/// verwendet werden soll. Im FromCatalog-Szenario dient er zusätzlich als Präferenz für den Scope:
/// </para>
/// <list type="number">
///   <item><description>
///     Wenn ein Eintrag im Katalog mit passendem ScopeKind (z. B. Graph) existiert, wird dieser bevorzugt.
///   </description></item>
///   <item><description>
///     Wenn kein passender ScopeKind-Eintrag vorhanden ist, wird ein beliebiger passender Eintrag
///     gewählt, aber mit dem vom Anwender gewünschten ScopeKind registriert.
///   </description></item>
/// </list>
/// <para>
/// Das Cmdlet gibt ein typisiertes Objekt vom Typ <see cref="AzureApiTenantRegistrationInfo"/> zurück,
/// das die wichtigsten Registrierungsdetails enthält (Tenant, ClientId, AuthKind, ApiResourceScope usw.).
/// Dabei werden <see cref="AzureApiTenantRegistrationInfo.AuthorityTenant"/> und
/// <see cref="AzureApiTenantRegistrationInfo.EffectiveTenant"/> ausschließlich aus den tatsächlichen
/// MSAL-/Token-Informationen abgeleitet:
/// </para>
/// <list type="bullet">
///   <item><description>
///     <b>AuthorityTenant</b> – der Wert, der als TenantKey/Authority an MSAL übergeben wurde
///     (GUID-String oder Domain, z. B. <c>contoso.com</c>).
///   </description></item>
///   <item><description>
///     <b>EffectiveTenant</b> – die Tenant-GUID aus dem Token (AuthenticationResult.TenantId),
///     sofern vorhanden, andernfalls der AuthorityTenant.
///   </description></item>
/// </list>
/// <para>
/// Zusätzlich wird die GUID des Tenants im <see cref="TenantIdentityResolver"/> der Engine
/// mit den bekannten Domänen/Authority-Werten gemappt, sodass spätere Requests mit
/// unterschiedlichen, aber gültigen Bezeichnern (GUID, Domain, Name) konsistent auf
/// denselben Tenant abgebildet werden.
/// </para>
/// <para>
/// Dieses Cmdlet unterstützt Abbruch durch den Benutzer: bei <c>Ctrl+C</c> oder
/// <c>Stop-Job</c> wird der interne <see cref="CancellationTokenSource"/> abgebrochen
/// und laufende MSAL-Tokenakquisitionen werden sauber beendet.
/// </para>
/// </remarks>
[Cmdlet(VerbsLifecycle.Register, "AzureApiTenant")]
[OutputType(typeof(AzureApiTenantRegistrationInfo))]
public sealed class RegisterAzureApiTenantCommand : PSCmdlet
{
    private readonly CancellationTokenSource _cts = new();

    /// <summary>
    /// Engine, in der der Tenant registriert werden soll.
    /// </summary>
    [Parameter(Mandatory = true, ValueFromPipeline = true)]
    [ValidateNotNull]
    public AzureApiEngine Engine { get; set; } = null!;

    /// <summary>
    /// Azure AD Tenant-Id (GUID oder Domain oder Tenantname).
    /// Beispiele: <c>aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee</c>, <c>contoso.com</c>, <c>contoso</c>.
    /// Im FromCatalog-Szenario und bei Secret/Certificate wird dieser Wert zunächst über den
    /// <see cref="TenantIdentityResolver"/> der Engine normalisiert.
    /// </summary>
    [Parameter(Mandatory = true, ParameterSetName = "Secret")]
    [Parameter(Mandatory = true, ParameterSetName = "Certificate")]
    [Parameter(Mandatory = true, ParameterSetName = "FromCatalogByClientId")]
    [Parameter(Mandatory = true, ParameterSetName = "FromCatalogByDisplayName")]
    [ValidateNotNullOrEmpty]
    public string TenantId { get; set; } = null!;

    /// <summary>
    /// ClientId der App-Registrierung.
    /// <list type="bullet">
    ///   <item><description>
    ///     In den ParameterSets <c>Secret</c> und <c>Certificate</c> ist dies die explizit
    ///     anzugebende ClientId der App-Registrierung.
    ///   </description></item>
    ///   <item><description>
    ///     Im ParameterSet <c>FromCatalogByClientId</c> dient dieser Parameter als Filter,
    ///     um einen Service Principal mit dieser ClientId aus der Storage Table zu wählen.
    ///   </description></item>
    /// </list>
    /// </summary>
    [Parameter(Mandatory = true, ParameterSetName = "Secret")]
    [Parameter(Mandatory = true, ParameterSetName = "Certificate")]
    [Parameter(Mandatory = true, ParameterSetName = "FromCatalogByClientId")]
    [ValidateNotNullOrEmpty]
    public string ClientId { get; set; } = null!;

    /// <summary>
    /// Client-Secret als Klartext (für Test/Dev).
    /// Für Produktion wird Zertifikats-Authentifizierung empfohlen.
    /// </summary>
    [Parameter(Mandatory = true, ParameterSetName = "Secret")]
    public string ClientSecret { get; set; } = null!;

    /// <summary>
    /// Thumbprint eines Zertifikats im lokalen Zertifikatspeicher
    /// (ParameterSet "Certificate").
    /// </summary>
    [Parameter(Mandatory = true, ParameterSetName = "Certificate")]
    public string CertificateThumbprint { get; set; } = null!;

    /// <summary>
    /// Dienstprinzipal-Anzeigename, der im Storage-Table-Katalog verwendet werden soll,
    /// um einen Service Principal auszuwählen (ParameterSet "FromCatalogByDisplayName").
    /// </summary>
    [Parameter(Mandatory = true, ParameterSetName = "FromCatalogByDisplayName")]
    [ValidateNotNullOrEmpty]
    public string ServicePrincipalDisplayName { get; set; } = null!;

    /// <summary>
    /// Ressource/Scope, für die diese App verwendet werden soll:
    /// Default, Graph, Arm, KeyVault oder Storage.
    /// Optional in allen ParameterSets.
    /// </summary>
    [Parameter(Mandatory = false, HelpMessage = "Ressourcen-Scope: Default, Graph, Arm, KeyVault oder Storage")]
    [ValidateSet("Default", "Graph", "Arm", "KeyVault", "Storage", IgnoreCase = true)]
    public string ApiResourceScopeName { get; set; } = "Default";

    /// <summary>
    /// Wird aufgerufen, wenn die Pipeline/der Nutzer das Cmdlet abbricht.
    /// </summary>
    protected override void StopProcessing()
        => _cts.Cancel();

    /// <summary>
    /// Baut die MSAL-App (über Convenience-Methoden im Provider), registriert
    /// sie im <see cref="MultiTenantMsalProvider"/> der Engine, testet die Registrierung
    /// durch eine Tokenakquise und gibt eine <see cref="AzureApiTenantRegistrationInfo"/>
    /// mit den wichtigsten Metadaten zurück.
    /// </summary>
    protected override void ProcessRecord()
    {
        if (Engine.Msal is not MultiTenantMsalProvider provider)
            throw new InvalidOperationException("Engine.Msal is not a MultiTenantMsalProvider.");

        var scopeKind = ParseScopeKind(ApiResourceScopeName);

        switch (ParameterSetName)
        {
            case "Secret":
                RegisterWithClientSecret(provider, scopeKind);
                break;

            case "Certificate":
                RegisterWithCertificate(provider, scopeKind);
                break;

            case "FromCatalogByClientId":
                RegisterFromCatalogByClientId(provider, scopeKind);
                break;

            case "FromCatalogByDisplayName":
                RegisterFromCatalogByDisplayName(provider, scopeKind);
                break;

            default:
                throw new InvalidOperationException($"Unsupported parameter set: {ParameterSetName}");
        }
    }

    /// <summary>
    /// Registriert eine App-Registrierung mit Client-Secret im MSAL-Provider,
    /// testet sie mit einer Tokenakquise und aktualisiert das Tenant-Mapping.
    /// </summary>
    /// <param name="provider">MultiTenantMsalProvider der Engine.</param>
    /// <param name="scopeKind">ScopeKind, für den die App verwendet werden soll.</param>
    private void RegisterWithClientSecret(MultiTenantMsalProvider provider, ApiResourceScope scopeKind)
    {
        // TenantInput normalisieren
        var tenantIdentity = Engine.TenantResolver.Resolve(TenantId);

        // AuthorityTenantKey: bevorzugt Tenant-GUID, sonst Domäne oder Input
        var authorityTenantKey = tenantIdentity.TenantId.HasValue
            ? tenantIdentity.TenantId.Value.ToString("D")
            : tenantIdentity.TenantDomain ?? tenantIdentity.Input;

        var clientId = ClientId;

        provider.RegisterTenantWithClientSecret(authorityTenantKey, clientId, ClientSecret, scopeKind);

        // Testtoken holen, um effektiven Tenant (GUID) zu bestimmen
        var scope      = GetScopeForScopeKind(scopeKind);
        var tokenEntry = provider.AcquireAsync(authorityTenantKey, scope, scopeKind, _cts.Token).GetAwaiter().GetResult();
        var effective  = !string.IsNullOrWhiteSpace(tokenEntry.TenantId) ? tokenEntry.TenantId! : authorityTenantKey;
        var effectiveId = TryParseGuid(tokenEntry.TenantId);

        if (effectiveId is Guid effGuid)
        {
            var resolver = Engine.TenantResolver;

            var hasMapping = resolver.HasDomainMapping(effGuid);

            if (!hasMapping && !string.IsNullOrWhiteSpace(tenantIdentity.TenantDomain))
            {
                resolver.RegisterMapping(effGuid, tenantIdentity.TenantDomain);
                hasMapping = true;
            }

            if (!hasMapping &&
                !string.IsNullOrWhiteSpace(TenantId) &&
                TenantId.Contains('.', StringComparison.Ordinal) &&
                !string.Equals(TenantId, tenantIdentity.TenantDomain, StringComparison.OrdinalIgnoreCase))
            {
                resolver.RegisterMapping(effGuid, TenantId);
            }
        }

        WriteVerbose($"AzureApiEngine: Tenant [{authorityTenantKey}] registered with client secret (ApiResourceScope={scopeKind}), EffectiveTenant={effective}.");

        var info = new AzureApiTenantRegistrationInfo
        {
            AuthorityTenant       = authorityTenantKey,
            EffectiveTenant       = effective,
            ClientId              = clientId,
            AuthKind              = "Secret",
            CertificateThumbprint = null,
            ApiResourceScope      = scopeKind.ToString(),
            Scopes                = Array.Empty<string>(),
            ExpiresAt             = tokenEntry.ExpiresAt,
            RegisteredAt          = DateTimeOffset.UtcNow
        };

        WriteObject(info);
    }

    /// <summary>
    /// Registriert eine App-Registrierung mit Zertifikat im MSAL-Provider,
    /// testet sie mit einer Tokenakquise und aktualisiert das Tenant-Mapping.
    /// </summary>
    /// <param name="provider">MultiTenantMsalProvider der Engine.</param>
    /// <param name="scopeKind">ScopeKind, für den die App verwendet werden soll.</param>
    private void RegisterWithCertificate(MultiTenantMsalProvider provider, ApiResourceScope scopeKind)
    {
        var tenantIdentity = Engine.TenantResolver.Resolve(TenantId);

        var authorityTenantKey = tenantIdentity.TenantId.HasValue
            ? tenantIdentity.TenantId.Value.ToString("D")
            : tenantIdentity.TenantDomain ?? tenantIdentity.Input;

        var clientId = ClientId;

        var cert = FindCertificateByThumbprint(CertificateThumbprint);
        provider.RegisterTenantWithCertificate(authorityTenantKey, clientId, cert, scopeKind);

        var scope      = GetScopeForScopeKind(scopeKind);
        var tokenEntry = provider.AcquireAsync(authorityTenantKey, scope, scopeKind, _cts.Token).GetAwaiter().GetResult();
        var effective  = !string.IsNullOrWhiteSpace(tokenEntry.TenantId) ? tokenEntry.TenantId! : authorityTenantKey;
        var effectiveId = TryParseGuid(tokenEntry.TenantId);

        if (effectiveId is Guid effGuid)
        {
            var resolver = Engine.TenantResolver;

            var hasMapping = resolver.HasDomainMapping(effGuid);

            if (!hasMapping && !string.IsNullOrWhiteSpace(tenantIdentity.TenantDomain))
            {
                resolver.RegisterMapping(effGuid, tenantIdentity.TenantDomain);
                hasMapping = true;
            }

            if (!hasMapping &&
                !string.IsNullOrWhiteSpace(TenantId) &&
                TenantId.Contains('.', StringComparison.Ordinal) &&
                !string.Equals(TenantId, tenantIdentity.TenantDomain, StringComparison.OrdinalIgnoreCase))
            {
                resolver.RegisterMapping(effGuid, TenantId);
            }
        }

        WriteVerbose($"AzureApiEngine: Tenant [{authorityTenantKey}] registered with certificate (ApiResourceScope={scopeKind}), EffectiveTenant={effective}.");

        var info = new AzureApiTenantRegistrationInfo
        {
            AuthorityTenant       = authorityTenantKey,
            EffectiveTenant       = effective,
            ClientId              = clientId,
            AuthKind              = "Certificate",
            CertificateThumbprint = CertificateThumbprint,
            ApiResourceScope      = scopeKind.ToString(),
            Scopes                = Array.Empty<string>(),
            ExpiresAt             = tokenEntry.ExpiresAt,
            RegisteredAt          = DateTimeOffset.UtcNow
        };

        WriteObject(info);
    }

    /// <summary>
    /// Registriert einen Tenant auf Basis des Storage-Table-Katalogs,
    /// gefiltert nach ClientId (ParameterSet "FromCatalogByClientId").
    /// </summary>
    /// <param name="provider">MultiTenantMsalProvider der Engine.</param>
    /// <param name="requestedScopeKind">
    /// Vom Anwender gewünschter ScopeKind. Wenn kein ScopeKind im Katalog
    /// passt, wird dieser Wert als effektiver ScopeKind verwendet.
    /// </param>
    private void RegisterFromCatalogByClientId(MultiTenantMsalProvider provider, ApiResourceScope requestedScopeKind)
    {
        var (selected, identity, effectiveScopeKind) = SelectCatalogEntry(
            clientIdFilter: ClientId,
            displayNameFilter: null,
            requestedScopeKind: requestedScopeKind);

        RegisterCatalogEntry(provider, selected, identity, effectiveScopeKind);
    }

    /// <summary>
    /// Registriert einen Tenant auf Basis des Storage-Table-Katalogs,
    /// gefiltert nach ServicePrincipalDisplayName (ParameterSet "FromCatalogByDisplayName").
    /// </summary>
    /// <param name="provider">MultiTenantMsalProvider der Engine.</param>
    /// <param name="requestedScopeKind">
    /// Vom Anwender gewünschter ScopeKind. Wenn kein ScopeKind im Katalog
    /// passt, wird dieser Wert als effektiver ScopeKind verwendet.
    /// </param>
    private void RegisterFromCatalogByDisplayName(MultiTenantMsalProvider provider, ApiResourceScope requestedScopeKind)
    {
        var (selected, identity, effectiveScopeKind) = SelectCatalogEntry(
            clientIdFilter: null,
            displayNameFilter: ServicePrincipalDisplayName,
            requestedScopeKind: requestedScopeKind);

        RegisterCatalogEntry(provider, selected, identity, effectiveScopeKind);
    }

    /// <summary>
    /// Führt die gemeinsame Auswahl-Logik gegen den ServicePrincipalCatalog aus.
    /// </summary>
    /// <param name="clientIdFilter">Optionaler ClientId-Filter (GUID-String) oder null.</param>
    /// <param name="displayNameFilter">Optionaler DisplayName-Filter oder null.</param>
    /// <param name="requestedScopeKind">
    /// Gewünschter ScopeKind (kann Default sein). Wenn kein Eintrag im Katalog diesen
    /// ScopeKind besitzt, wird bei gesetztem ScopeKind ein Default-Eintrag ausgewählt
    /// und mit dem angeforderten ScopeKind registriert.
    /// </param>
    /// <returns>
    /// Tuple aus ausgewähltem <see cref="ServicePrincipalEntry"/>, der zugehörigen
    /// normalisierten <see cref="TenantIdentity"/> sowie dem ScopeKind, der für die
    /// Registrierung verwendet werden soll.
    /// </returns>
    private (ServicePrincipalEntry Selected, TenantIdentity Identity, ApiResourceScope EffectiveScopeKind) SelectCatalogEntry(
        string? clientIdFilter,
        string? displayNameFilter,
        ApiResourceScope requestedScopeKind)
    {
        // 1) StorageTableConfig / Catalog prüfen.
        if (Engine.Options.StorageTableConfig is null)
        {
            throw new InvalidOperationException(
                "The AzureApiEngine has no StorageTableConfig configured. " +
                "Catalog-based registration is not available. " +
                "Create the engine with -StorageTableConfig to enable this feature.");
        }

        var catalog = Engine.ServicePrincipalCatalog;
        if (catalog is null)
        {
            throw new InvalidOperationException(
                "The AzureApiEngine did not initialize a ServicePrincipalCatalog. " +
                "Ensure the engine was created with a valid StorageTableConfig.");
        }

        // 2) Katalog laden.
        try
        {
            catalog.EnsureLoadedAsync(_cts.Token).GetAwaiter().GetResult();
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            throw new InvalidOperationException(
                "Failed to load the ServicePrincipalCatalog from the Storage Table. " +
                "Check StorageTableConfig, certificate and network connectivity.",
                ex);
        }

        // 3) TenantInput normalisieren.
        var identity = Engine.TenantResolver.Resolve(TenantId);

        // 4) Einträge für diesen Tenant aus dem Katalog holen.
        var entriesForTenant = catalog.FindEntriesForTenant(identity);
        if (entriesForTenant.Count == 0)
        {
            throw new InvalidOperationException(
                $"No service principal entries found in the Storage Table for tenant [{identity}]. " +
                "Ensure the configuration table contains entries for this tenant.");
        }

        // 5) Optional: nach ClientId oder DisplayName einschränken.
        var filtered = new System.Collections.Generic.List<ServicePrincipalEntry>();

        foreach (var e in entriesForTenant)
        {
            if (!string.IsNullOrWhiteSpace(clientIdFilter))
            {
                if (!Guid.TryParse(clientIdFilter, out var cidGuid))
                    throw new InvalidOperationException($"The provided ClientId [{clientIdFilter}] is not a valid GUID.");

                if (e.ClientId != cidGuid)
                    continue;
            }

            if (!string.IsNullOrWhiteSpace(displayNameFilter))
            {
                if (!e.DisplayName.Equals(displayNameFilter, StringComparison.OrdinalIgnoreCase))
                    continue;
            }

            filtered.Add(e);
        }

        if (filtered.Count == 0)
        {
            if (!string.IsNullOrWhiteSpace(clientIdFilter))
            {
                throw new InvalidOperationException(
                    $"No service principal entry in the Storage Table for tenant [{identity}] " +
                    $"matching ClientId=[{clientIdFilter}].");
            }

            throw new InvalidOperationException(
                $"No service principal entry in the Storage Table for tenant [{identity}] " +
                $"matching DisplayName=[{displayNameFilter}].");
        }

        // 6) Scope-Auswahl
        ServicePrincipalEntry selected;
        ApiResourceScope effectiveScope;

        if (requestedScopeKind == ApiResourceScope.Default)
        {
            selected       = filtered[0];
            effectiveScope = selected.ScopeKind;
        }
        else
        {
            ServicePrincipalEntry? matchRequested = null;
            foreach (var e in filtered)
            {
                if (e.ScopeKind == requestedScopeKind)
                {
                    matchRequested = e;
                    break;
                }
            }

            if (matchRequested is not null)
            {
                selected       = matchRequested;
                effectiveScope = requestedScopeKind;
            }
            else
            {
                selected       = filtered[0];
                effectiveScope = requestedScopeKind;

                WriteVerbose($"AzureApiEngine: No catalog entry with ScopeKind={requestedScopeKind} found for tenant [{identity}]. " +
                    $"Using first matching entry (DisplayName={selected.DisplayName}) with effective ScopeKind={requestedScopeKind}.");
            }
        }

        return (selected, identity, effectiveScope);
    }

    /// <summary>
    /// Registriert den ausgewählten Katalog-Eintrag im MSAL-Provider,
    /// testet ihn mit einer Tokenakquise, aktualisiert das Tenant-Mapping
    /// und schreibt die resultierende AzureApiTenantRegistrationInfo in den Output.
    /// </summary>
    /// <param name="provider">MultiTenantMsalProvider der Engine.</param>
    /// <param name="selected">Ausgewählter ServicePrincipalEntry aus dem Katalog.</param>
    /// <param name="identity">Normalisierte TenantIdentity für Logging/Mappings.</param>
    /// <param name="effectiveScopeKind">
    /// ScopeKind, der bei der Registrierung verwendet werden soll (entweder aus dem Katalog
    /// oder der vom Anwender angeforderte ScopeKind).
    /// </param>
    private void RegisterCatalogEntry(
        MultiTenantMsalProvider provider,
        ServicePrincipalEntry   selected,
        TenantIdentity          identity,
        ApiResourceScope        effectiveScopeKind)
    {
        // AuthorityTenantKey: bevorzugt Tenant-GUID aus dem Katalog, sonst Domäne oder Input
        var tenantKey = selected.TenantId != Guid.Empty
            ? selected.TenantId.ToString("D")
            : identity.TenantDomain ?? identity.Input;

        var clientId = selected.ClientId.ToString("D");
        var cert     = Engine.CertificateCache.GetCertificate(selected.CertificateThumbprint);

        provider.RegisterTenantWithCertificate(tenantKey, clientId, cert, effectiveScopeKind);

        var scope      = GetScopeForScopeKind(effectiveScopeKind);
        var tokenEntry = provider.AcquireAsync(tenantKey, scope, effectiveScopeKind, _cts.Token).GetAwaiter().GetResult();
        var effective  = !string.IsNullOrWhiteSpace(tokenEntry.TenantId) ? tokenEntry.TenantId! : tenantKey;
        var effectiveId = TryParseGuid(tokenEntry.TenantId);

        if (effectiveId is Guid effGuid)
        {
            var resolver = Engine.TenantResolver;

            var hasMapping = resolver.HasDomainMapping(effGuid);

            if (!hasMapping)
            {
                // Default-Domäne aus dem Katalog bevorzugt registrieren
                resolver.RegisterMapping(effGuid, selected.TenantDefaultDomain);
                hasMapping = true;
            }

            if (!hasMapping && !string.IsNullOrWhiteSpace(selected.TenantInitialDomain))
            {
                resolver.RegisterMapping(effGuid, selected.TenantInitialDomain);
                hasMapping = true;
            }

            if (!hasMapping && selected.TenantVerifiedDomains is { Length: > 0 })
            {
                foreach (var d in selected.TenantVerifiedDomains)
                {
                    if (string.IsNullOrWhiteSpace(d))
                        continue;
                    resolver.RegisterMapping(effGuid, d);
                    hasMapping = true;
                    break;
                }
            }

            if (!hasMapping &&
                !string.IsNullOrWhiteSpace(identity.TenantDomain) &&
                !string.Equals(identity.TenantDomain, selected.TenantDefaultDomain, StringComparison.OrdinalIgnoreCase))
            {
                resolver.RegisterMapping(effGuid, identity.TenantDomain);
                hasMapping = true;
            }

            if (!hasMapping &&
                !string.IsNullOrWhiteSpace(TenantId) &&
                TenantId.Contains('.', StringComparison.Ordinal) &&
                !string.Equals(TenantId, selected.TenantDefaultDomain, StringComparison.OrdinalIgnoreCase))
            {
                resolver.RegisterMapping(effGuid, TenantId);
            }
        }

        WriteVerbose($"AzureApiEngine: Tenant [{tenantKey}] registered from catalog " +
            $"(DisplayName={selected.DisplayName}, EffectiveTenant={effective}, EffectiveScopeKind={effectiveScopeKind}).");

        var info = new AzureApiTenantRegistrationInfo
        {
            AuthorityTenant       = tenantKey,
            EffectiveTenant       = effective,
            ClientId              = clientId,
            AuthKind              = "Certificate",
            CertificateThumbprint = selected.CertificateThumbprint,
            ApiResourceScope      = effectiveScopeKind.ToString(),
            Scopes                = Array.Empty<string>(),
            ExpiresAt             = tokenEntry.ExpiresAt,
            RegisteredAt          = DateTimeOffset.UtcNow
        };

        WriteObject(info);
    }

    /// <summary>
    /// Konvertiert den Text aus <see cref="ApiResourceScopeName"/> in einen <see cref="ApiResourceScope"/>.
    /// </summary>
    /// <param name="scopeName">Textbezeichnung des ScopeKind (Default/Graph/Arm/KeyVault/Storage).</param>
    /// <returns>Passender <see cref="ApiResourceScope"/>-Wert.</returns>
    private static ApiResourceScope ParseScopeKind(string scopeName)
    {
        var scopeText = (scopeName ?? "Default").ToLowerInvariant();

        return scopeText switch
        {
            "graph"    => ApiResourceScope.Graph,
            "arm"      => ApiResourceScope.Arm,
            "keyvault" => ApiResourceScope.KeyVault,
            "storage"  => ApiResourceScope.Storage,
            _          => ApiResourceScope.Default
        };
    }

    /// <summary>
    /// Liefert den passenden Ressourcenscope (Audience) für einen ApiResourceScope.
    /// </summary>
    /// <param name="scopeKind">ScopeKind (Graph, Arm, KeyVault, Storage oder Default).</param>
    /// <returns>Scope-String wie <c>https://graph.microsoft.com/.default</c>.</returns>
    private static string GetScopeForScopeKind(ApiResourceScope scopeKind)
    {
        return scopeKind switch
        {
            ApiResourceScope.Graph    => "https://graph.microsoft.com/.default",
            ApiResourceScope.Arm      => "https://management.azure.com/.default",
            ApiResourceScope.KeyVault => "https://vault.azure.net/.default",
            ApiResourceScope.Storage  => "https://storage.azure.com/.default",
            _                         => "https://graph.microsoft.com/.default"
        };
    }

    /// <summary>
    /// Versucht, einen GUID-String in eine Guid zu konvertieren.
    /// </summary>
    /// <param name="text">Eingabetext.</param>
    /// <returns>Guid oder null, wenn der Text keine gültige Guid ist.</returns>
    private static Guid? TryParseGuid(string? text)
    {
        if (string.IsNullOrWhiteSpace(text))
            return null;

        return Guid.TryParse(text, out var guid) ? guid : null;
    }

    /// <summary>
    /// Sucht ein Zertifikat im aktuellen Benutzerzertifikatspeicher anhand des Thumbprints.
    /// </summary>
    /// <param name="thumbprint">Thumbprint des gesuchten Zertifikats.</param>
    /// <returns>Gefundenes X509-Zertifikat.</returns>
    /// <exception cref="ItemNotFoundException">
    /// Wird geworfen, wenn kein Zertifikat mit diesem Thumbprint gefunden wird.
    /// </exception>
    private static System.Security.Cryptography.X509Certificates.X509Certificate2 FindCertificateByThumbprint(string thumbprint)
    {
        using var store = new System.Security.Cryptography.X509Certificates.X509Store(
            System.Security.Cryptography.X509Certificates.StoreName.My,
            System.Security.Cryptography.X509Certificates.StoreLocation.CurrentUser);

        store.Open(System.Security.Cryptography.X509Certificates.OpenFlags.ReadOnly);

        var certs = store.Certificates.Find(
            System.Security.Cryptography.X509Certificates.X509FindType.FindByThumbprint,
            thumbprint,
            validOnly: false);

        if (certs.Count == 0)
        {
            throw new ItemNotFoundException($"No certificate with thumbprint [{thumbprint}] found.");
        }

        return certs[0];
    }

    /// <summary>
    /// Wird am Ende der Pipeline aufgerufen; gibt den internen CTS frei.
    /// </summary>
    protected override void EndProcessing()
        => _cts.Dispose();
}