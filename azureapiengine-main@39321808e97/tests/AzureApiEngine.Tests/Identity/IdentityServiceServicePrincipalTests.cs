using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Threading;
using System.Threading.Tasks;
using AzureApiEngine;
using AzureApiEngine.Logging;
using Xunit;

namespace AzureApiEngine.Tests.Identity;

/// <summary>
/// Tests für ServicePrincipal-bezogene Funktionen des AzureApiIdentityService:
/// - GetServicePrincipalsByDisplayNameSmartAsync (Pattern & Filter),
/// - TenantDomainHelper.DomainMatches für Entry und Info.
/// </summary>
public sealed class IdentityServiceServicePrincipalTests
{
    private sealed class DummyObserver : IAzureApiObserver
    {
        public void Log(
            AzureApiLogLevel     level,
            AzureApiLogEventKind kind,
            string               message,
            string?              requestId = null,
            Exception?           exception = null,
            string?              subSource = null,
            string?              tenantId  = null)
        {
        }
    }

    private sealed class DummyMsalProvider : IMultiTenantMsalProvider
    {
        public System.Collections.Generic.IReadOnlyCollection<string> RegisteredTenants
            => Array.Empty<string>();

        public void RegisterTenant(string tenantId, Microsoft.Identity.Client.IConfidentialClientApplication app) { }

        public void RegisterTenant(string tenantId, Microsoft.Identity.Client.IConfidentialClientApplication app, ApiResourceScope scopeKind) { }

        public void RegisterTenantWithClientSecret(
            string tenantId,
            string clientId,
            string clientSecret,
            ApiResourceScope scopeKind = ApiResourceScope.Default)
        {
        }

        public void RegisterTenantWithCertificate(
            string tenantId,
            string clientId,
            System.Security.Cryptography.X509Certificates.X509Certificate2 certificate,
            ApiResourceScope scopeKind = ApiResourceScope.Default)
        {
        }

        /// <summary>
        /// Für Tests immer true: es ist „möglich“, ein Token zu erwerben.
        /// </summary>
        public bool CanAcquire(string tenantId, ApiResourceScope scopeKind) => true;

        public Task<TokenEntry> AcquireAsync(
            string tenantId,
            string scope,
            ApiResourceScope scopeKind,
            CancellationToken ct = default)
            => Task.FromResult(new TokenEntry("dummy-token", DateTimeOffset.UtcNow.AddHours(1), tenantId));

        public Task<TokenEntry> AcquireInteractiveAsync(
            string tenantId,
            string[] scopes,
            string clientId,
            string? redirectUri,
            CancellationToken ct = default)
            => Task.FromResult(new TokenEntry("dummy-token", DateTimeOffset.UtcNow.AddHours(1), tenantId));
    }

    /// <summary>
    /// Erstellt eine Engine mit einem vorbereiteten ServicePrincipalCatalog,
    /// um IdentityService-Funktionen ohne echte Storage-Calls testen zu können.
    /// </summary>
    private static (AzureApiEngine Engine, ServicePrincipalCatalog Catalog) CreateEngineWithCatalog()
    {
        var baseOptions = AzureApiEngineOptions.ForProfile(AzureApiEngineProfile.Default);

        var options = new AzureApiEngineOptions
        {
            Concurrency                    = baseOptions.Concurrency,
            MaxQueueSize                   = baseOptions.MaxQueueSize,
            RequestTimeout                 = baseOptions.RequestTimeout,
            DefaultResultBodyType          = baseOptions.DefaultResultBodyType,
            ValueFlattening                = baseOptions.ValueFlattening,
            ThrottleStrongThresholdSeconds = baseOptions.ThrottleStrongThresholdSeconds,
            UseFullErrorSummaryParsing     = baseOptions.UseFullErrorSummaryParsing,
            EnableGraphBatch               = baseOptions.EnableGraphBatch,
            PagingMode                     = baseOptions.PagingMode,
            DetailedStatus                 = baseOptions.DetailedStatus,
            RetryPolicyConfig              = baseOptions.RetryPolicyConfig,
            StorageTableConfig              = new StorageTableConfig
            {
                ConfigTenantId     = Guid.NewGuid(),
                ClientId           = Guid.NewGuid(),
                CertThumb          = "0123456789ABCDEF0123456789ABCDEF01234567",
                StorageAccountName = "dummyaccount",
                TableName          = "dummytable"
            },
            DefaultServicePrincipalName     = "GraphReader",
            DefaultServicePrincipalClientId = null,
            EnableTenantDiscoveryFallback   = baseOptions.EnableTenantDiscoveryFallback
        };

        var msal     = new DummyMsalProvider();
        var observer = new DummyObserver();

        var engine  = new AzureApiEngine(options, msal, observer);
        var catalog = engine.ServicePrincipalCatalog;

        Assert.NotNull(catalog);
        Assert.IsType<ServicePrincipalCatalog>(catalog);

        return (engine, catalog!);
    }

    /// <summary>
    /// Hilfsmethode: füllt den Catalog mit einigen Beispiel-Einträgen.
    /// </summary>
    private static void SeedCatalog(ServicePrincipalCatalog catalog, Guid tenantId)
    {
        var entries = new List<ServicePrincipalEntry>
        {
            new ServicePrincipalEntry
            {
                TenantId              = tenantId,
                TenantInitialDomain   = "contoso.onmicrosoft.com",
                TenantDefaultDomain   = "contoso.com",
                TenantVerifiedDomains = new[] { "corp.contoso.com" },
                DisplayName           = "GraphReader",
                ClientId              = Guid.Parse("11111111-1111-1111-1111-111111111111"),
                CertificateThumbprint = "THUMB1",
                ScopeKind             = ApiResourceScope.Graph
            },
            new ServicePrincipalEntry
            {
                TenantId              = tenantId,
                TenantInitialDomain   = "contoso.onmicrosoft.com",
                TenantDefaultDomain   = "contoso.com",
                TenantVerifiedDomains = new[] { "corp.contoso.com" },
                DisplayName           = "DefaultSp",
                ClientId              = Guid.Parse("22222222-2222-2222-2222-222222222222"),
                CertificateThumbprint = "THUMB2",
                ScopeKind             = ApiResourceScope.Default
            },
            new ServicePrincipalEntry
            {
                TenantId              = tenantId,
                TenantInitialDomain   = "contoso.onmicrosoft.com",
                TenantDefaultDomain   = "contoso.com",
                TenantVerifiedDomains = new[] { "corp.contoso.com" },
                DisplayName           = "Reader-App",
                ClientId              = Guid.Parse("33333333-3333-3333-3333-333333333333"),
                CertificateThumbprint = "THUMB3",
                ScopeKind             = ApiResourceScope.Graph
            }
        };

        var byTenantField = typeof(ServicePrincipalCatalog)
            .GetField("_byTenantId", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)!;
        var byDomainField = typeof(ServicePrincipalCatalog)
            .GetField("_byDomain", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)!;

        var byTenant = (ConcurrentDictionary<Guid, List<ServicePrincipalEntry>>)byTenantField.GetValue(catalog)!;
        var byDomain = (ConcurrentDictionary<string, List<ServicePrincipalEntry>>)byDomainField.GetValue(catalog)!;

        byTenant[tenantId] = entries;

        foreach (var e in entries)
        {
            if (!string.IsNullOrWhiteSpace(e.TenantInitialDomain))
                byDomain[e.TenantInitialDomain!] = entries;

            byDomain[e.TenantDefaultDomain] = entries;

            if (e.TenantVerifiedDomains is { Length: > 0 })
            {
                foreach (var d in e.TenantVerifiedDomains)
                {
                    if (!string.IsNullOrWhiteSpace(d))
                        byDomain[d] = entries;
                }
            }
        }
    }

    /// <summary>
    /// Smart-DisplayName-Logik: ohne Wildcards werden zuerst exakte Treffer bevorzugt,
    /// sonst Wildcard-Suche. Hier: "GraphReader" muss den gleichnamigen Eintrag liefern,
    /// nicht z.B. "Reader-App".
    /// </summary>
    [Fact]
    public async Task GetServicePrincipalsByDisplayNameSmartAsync_Prefers_Exact_Match_Without_Wildcards()
    {
        var (engine, catalog) = CreateEngineWithCatalog();
        var tenantId          = Guid.Parse("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee");

        SeedCatalog(catalog, tenantId);

        var identityService = engine.CreateIdentityService();

        var infos = await identityService.GetServicePrincipalsByDisplayNameSmartAsync(
            displayName: "GraphReader",
            tenantIdFilter: tenantId,
            tenantDomain: null,
            scopeKindFilter: null,
            ct: CancellationToken.None);

        Assert.Single(infos);
        Assert.Equal("GraphReader", infos[0].DisplayName);

        await engine.DisposeAsync();
    }

    /// <summary>
    /// Smart-DisplayName-Logik: mit Wildcards wird direkt Wildcard-Suche verwendet.
    /// Pattern "*Reader*" soll sowohl "GraphReader" als auch "Reader-App" finden,
    /// optional gefiltert nach TenantId und ScopeKind.
    /// </summary>
    [Fact]
    public async Task GetServicePrincipalsByDisplayNameSmartAsync_Uses_Wildcard_When_Pattern_Contains_Wildcards()
    {
        var (engine, catalog) = CreateEngineWithCatalog();
        var tenantId          = Guid.Parse("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee");

        SeedCatalog(catalog, tenantId);

        var identityService = engine.CreateIdentityService();

        var infos = await identityService.GetServicePrincipalsByDisplayNameSmartAsync(
            displayName: "*Reader*",
            tenantIdFilter: tenantId,
            tenantDomain: null,
            scopeKindFilter: ApiResourceScope.Graph,
            ct: CancellationToken.None);

        Assert.Equal(2, infos.Count);
        Assert.All(infos, i => Assert.Equal(ApiResourceScope.Graph, i.ScopeKind));
        Assert.Contains(infos, i => i.DisplayName == "GraphReader");
        Assert.Contains(infos, i => i.DisplayName == "Reader-App");

        await engine.DisposeAsync();
    }

    /// <summary>
    /// TenantDomainHelper.DomainMatches für ServicePrincipalEntry:
    /// InitialDomain, DefaultDomain und VerifiedDomains werden geprüft.
    /// </summary>
    [Fact]
    public void TenantDomainHelper_Matches_For_Entry()
    {
        var entry = new ServicePrincipalEntry
        {
            TenantId              = Guid.NewGuid(),
            TenantInitialDomain   = "contoso.onmicrosoft.com",
            TenantDefaultDomain   = "contoso.com",
            TenantVerifiedDomains = new[] { "corp.contoso.com" },
            DisplayName           = "GraphReader",
            ClientId              = Guid.NewGuid(),
            CertificateThumbprint = "THUMB",
            ScopeKind             = ApiResourceScope.Graph
        };

        Assert.True(TenantDomainHelper.DomainMatches(entry, "contoso.onmicrosoft.com"));
        Assert.True(TenantDomainHelper.DomainMatches(entry, "contoso.com"));
        Assert.True(TenantDomainHelper.DomainMatches(entry, "corp.contoso.com"));
        Assert.False(TenantDomainHelper.DomainMatches(entry, "other.contoso.com"));
    }

    /// <summary>
    /// TenantDomainHelper.DomainMatches für ServicePrincipalInfo (DTO):
    /// gleiche Kriterien wie beim Entry.
    /// </summary>
    [Fact]
    public void TenantDomainHelper_Matches_For_Info()
    {
        var info = new ServicePrincipalInfo
        {
            TenantId              = Guid.NewGuid(),
            TenantInitialDomain   = "contoso.onmicrosoft.com",
            TenantDefaultDomain   = "contoso.com",
            TenantVerifiedDomains = new[] { "corp.contoso.com" },
            DisplayName           = "GraphReader",
            ClientId              = Guid.NewGuid(),
            CertificateThumbprint = "THUMB",
            ScopeKind             = ApiResourceScope.Graph
        };

        Assert.True(TenantDomainHelper.DomainMatches(info, "contoso.onmicrosoft.com"));
        Assert.True(TenantDomainHelper.DomainMatches(info, "contoso.com"));
        Assert.True(TenantDomainHelper.DomainMatches(info, "corp.contoso.com"));
        Assert.False(TenantDomainHelper.DomainMatches(info, "other.contoso.com"));
    }
}