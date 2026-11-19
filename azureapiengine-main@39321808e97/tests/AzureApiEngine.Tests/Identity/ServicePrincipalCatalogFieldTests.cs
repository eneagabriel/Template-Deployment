using System;
using System.Reflection;
using System.Threading;
using AzureApiEngine;
using AzureApiEngine.Logging;
using Xunit;

namespace AzureApiEngine.Tests.Identity;

/// <summary>
/// Tests, die prüfen, ob der ServicePrincipalCatalog im Konstruktor
/// der AzureApiEngine angelegt wird, wenn StorageTableConfig gesetzt ist.
/// </summary>
public sealed class ServicePrincipalCatalogFieldTests
{
    /// <summary>
    /// Dummy-Observer (keine Ausgabe).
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
        public System.Collections.Generic.IReadOnlyCollection<string> RegisteredTenants
            => Array.Empty<string>();

        public void RegisterTenant(string tenantId, Microsoft.Identity.Client.IConfidentialClientApplication app) { }
        public void RegisterTenant(string tenantId, Microsoft.Identity.Client.IConfidentialClientApplication app, ApiResourceScope scopeKind) { }
        public void RegisterTenantWithClientSecret(string tenantId, string clientId, string clientSecret, ApiResourceScope scopeKind = ApiResourceScope.Default) { }
        public void RegisterTenantWithCertificate(string tenantId, string clientId, System.Security.Cryptography.X509Certificates.X509Certificate2 certificate, ApiResourceScope scopeKind = ApiResourceScope.Default) { }

        public System.Threading.Tasks.Task<TokenEntry> AcquireAsync(
            string tenantId,
            string scope,
            ApiResourceScope scopeKind,
            CancellationToken ct = default)
            => System.Threading.Tasks.Task.FromResult(new TokenEntry("dummy-token", DateTimeOffset.UtcNow.AddHours(1), tenantId));

        public System.Threading.Tasks.Task<TokenEntry> AcquireInteractiveAsync(
            string tenantId,
            string[] scopes,
            string clientId,
            string? redirectUri,
            CancellationToken ct = default)
            => throw new NotImplementedException();

        public bool CanAcquire(string tenantId, ApiResourceScope scopeKind) => true;
    }

    [Fact]
    public void Constructor_sets_ServicePrincipalCatalog_backing_field_when_StorageTableConfig_is_set()
    {
        var baseOptions = AzureApiEngineOptions.ForProfile(AzureApiEngineProfile.LowLatency);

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
            StorageTableConfig             = new StorageTableConfig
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

        var msal     = new DummyMsalProvider();
        var observer = new DummyObserver();

        var engine = new AzureApiEngine(options, msal, observer);

        var field = typeof(AzureApiEngine).GetField(
            "<ServicePrincipalCatalog>k__BackingField",
            BindingFlags.NonPublic | BindingFlags.Instance);

        Assert.NotNull(field);

        var catalog = field!.GetValue(engine);

        Assert.NotNull(catalog);
    }
}