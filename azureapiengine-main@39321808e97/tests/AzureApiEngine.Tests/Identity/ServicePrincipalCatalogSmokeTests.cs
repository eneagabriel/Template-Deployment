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
/// Smoke-Tests für den ServicePrincipalCatalog, um sicherzustellen,
/// dass er von der AzureApiEngine korrekt angelegt und nutzbar ist.
/// </summary>
public sealed class ServicePrincipalCatalogSmokeTests
{
    /// <summary>
    /// Dummy-Observer für Tests (unterdrückt Ausgabe).
    /// </summary>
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

    /// <summary>
    /// Dummy-MSAL-Provider für Tests.
    /// </summary>
    private sealed class DummyMsalProvider : IMultiTenantMsalProvider
    {
        public IReadOnlyCollection<string> RegisteredTenants => Array.Empty<string>();

        public void RegisterTenant(string tenantId, Microsoft.Identity.Client.IConfidentialClientApplication app) { }
        public void RegisterTenant(string tenantId, Microsoft.Identity.Client.IConfidentialClientApplication app, ApiResourceScope scopeKind) { }
        public void RegisterTenantWithClientSecret(string tenantId, string clientId, string clientSecret, ApiResourceScope scopeKind = ApiResourceScope.Default) { }
        public void RegisterTenantWithCertificate(string tenantId, string clientId, System.Security.Cryptography.X509Certificates.X509Certificate2 certificate, ApiResourceScope scopeKind = ApiResourceScope.Default) { }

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
            => throw new NotImplementedException();

        public bool CanAcquire(string tenantId, ApiResourceScope scopeKind) => true;
    }

    /// <summary>
    /// Erstellt eine Options-Instanz für Tests auf Basis eines Profils
    /// und ergänzt StorageTableConfig + DefaultServicePrincipalName.
    /// </summary>
    private static AzureApiEngineOptions CreateOptionsWithStorage()
    {
        var baseOptions = AzureApiEngineOptions.ForProfile(AzureApiEngineProfile.LowLatency);

        return new AzureApiEngineOptions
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
            StorageTableConfig = new StorageTableConfig
            {
                ConfigTenantId     = Guid.NewGuid(),
                ClientId           = Guid.NewGuid(),
                CertThumb          = "0123456789ABCDEF0123456789ABCDEF01234567",
                StorageAccountName = "dummyaccount",
                TableName          = "dummytable"
            },
            DefaultServicePrincipalName     = "SPNCLOUDIDENTITYREPORTING",
            DefaultServicePrincipalClientId = null,
            EnableTenantDiscoveryFallback   = baseOptions.EnableTenantDiscoveryFallback
        };
    }

    /// <summary>
    /// Prüft, dass die Engine bei gesetzter StorageTableConfig einen ServicePrincipalCatalog anlegt.
    /// </summary>
    [Fact]
    public void Engine_Creates_ServicePrincipalCatalog_When_StorageTableConfig_Is_Set()
    {
        var options  = CreateOptionsWithStorage();
        var msal     = new DummyMsalProvider();
        var observer = new DummyObserver();

        var engine = new AzureApiEngine(options, msal, observer);

        Assert.NotNull(engine.ServicePrincipalCatalog);
    }

    /// <summary>
    /// Prüft, dass der ServicePrincipalCatalog nach Initialisierung Lookup-Operationen erlaubt.
    /// </summary>
    [Fact]
    public void ServicePrincipalCatalog_Allows_Lookups_Once_Initialized()
    {
        var options  = CreateOptionsWithStorage();
        var msal     = new DummyMsalProvider();
        var observer = new DummyObserver();

        var engine  = new AzureApiEngine(options, msal, observer);
        var catalog = engine.ServicePrincipalCatalog;

        Assert.NotNull(catalog);
        Assert.IsType<ServicePrincipalCatalog>(catalog);

        var tenantId = Guid.Parse("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee");

        var entry = new ServicePrincipalEntry
        {
            TenantId              = tenantId,
            TenantInitialDomain   = "contoso.onmicrosoft.com",
            TenantDefaultDomain   = "contoso.com",
            TenantVerifiedDomains = new[] { "corp.contoso.com" },
            DisplayName           = "GraphReader",
            ClientId              = Guid.Parse("11111111-2222-3333-4444-555555555555"),
            CertificateThumbprint = "THUMB",
            ScopeKind             = ApiResourceScope.Graph
        };

        var list = new List<ServicePrincipalEntry> { entry };

        var byTenantField = typeof(ServicePrincipalCatalog)
            .GetField("_byTenantId", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)!;
        var byDomainField = typeof(ServicePrincipalCatalog)
            .GetField("_byDomain", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)!;

        var byTenant = (ConcurrentDictionary<Guid, List<ServicePrincipalEntry>>)byTenantField.GetValue(catalog)!;
        var byDomain = (ConcurrentDictionary<string, List<ServicePrincipalEntry>>)byDomainField.GetValue(catalog)!;

        byTenant[tenantId] = list;

        // Alle bekannten Domänen manuell indizieren
        byDomain[entry.TenantInitialDomain!] = list;
        byDomain[entry.TenantDefaultDomain]  = list;
        foreach (var d in entry.TenantVerifiedDomains)
        {
            byDomain[d] = list;
        }

        var identity = new TenantIdentity(tenantId, entry.TenantDefaultDomain, entry.TenantDefaultDomain);

        var allEntries   = catalog!.GetAllEntries();
        var byTenantId   = catalog.FindByTenantId(tenantId);
        var byDomainName = catalog.FindByTenantDomain(entry.TenantDefaultDomain);
        var selected     = catalog.TrySelectServicePrincipal(identity, ApiResourceScope.Graph, null, null);

        Assert.Single(allEntries);
        Assert.Single(byTenantId);
        Assert.Single(byDomainName);
        Assert.NotNull(selected);
        Assert.Equal("GraphReader", selected!.DisplayName);
        Assert.Equal(ApiResourceScope.Graph, selected.ScopeKind);
    }
}