using System;
using System.Threading;
using System.Threading.Tasks;
using AzureApiEngine;
using AzureApiEngine.Logging;
using Xunit;

namespace AzureApiEngine.Tests.Identity;

/// <summary>
/// Tests für <see cref="AzureApiIdentityService"/>:
/// - TryResolveTenantIdAsync (GUID, Cache, Discovery-Fallback),
/// - ResolveTenant-Wrapper.
/// </summary>
public sealed class AzureApiIdentityServiceTests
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
    /// Dummy-MSAL-Provider für Tests (liefert ein Dummy-Token,
    /// ohne echte MSAL-Instanzen zu verwenden).
    /// </summary>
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

    private static AzureApiEngine CreateEngine()
    {
        var options = AzureApiEngineOptions.ForProfile(AzureApiEngineProfile.Default);

        var msal     = new DummyMsalProvider();
        var observer = new DummyObserver();

        return new AzureApiEngine(options, msal, observer);
    }

    /// <summary>
    /// TryResolveTenantIdAsync gibt GUID direkt zurück, wenn der Input
    /// eine gültige GUID ist (ohne Discovery oder Cache).
    /// </summary>
    [Fact]
    public async Task TryResolveTenantIdAsync_Returns_Guid_Directly_For_Guid_Input()
    {
        using var engine = CreateEngine();
        var identityService = engine.CreateIdentityService();

        var guidText = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";

        var result = await identityService.TryResolveTenantIdAsync(
            guidText,
            useAnonymousDiscovery: true,
            timeout: TimeSpan.FromSeconds(5),
            ct: CancellationToken.None);

        Assert.NotNull(result);
        Assert.Equal(Guid.Parse(guidText), result!.Value);
    }

    /// <summary>
    /// TryResolveTenantIdAsync nutzt den internen Cache, wenn für eine
    /// bekannte Domäne zuvor ein Mapping registriert wurde.
    /// </summary>
    [Fact]
    public async Task TryResolveTenantIdAsync_Uses_Cache_When_Mapping_Is_Registered()
    {
        using var engine = CreateEngine();
        var identityService = engine.CreateIdentityService();

        var tid    = Guid.NewGuid();
        var domain = "contoso.com";

        engine.TenantResolver.RegisterMapping(tid, domain);

        var result = await identityService.TryResolveTenantIdAsync(
            domain,
            useAnonymousDiscovery: true,
            timeout: TimeSpan.FromSeconds(5),
            ct: CancellationToken.None);

        Assert.NotNull(result);
        Assert.Equal(tid, result!.Value);
    }

    /// <summary>
    /// TryResolveTenantIdAsync gibt null zurück, wenn useAnonymousDiscovery=false
    /// und weder GUID noch Cache-Treffer vorhanden sind.
    /// </summary>
    [Fact]
    public async Task TryResolveTenantIdAsync_Returns_Null_When_Discovery_Is_Disabled_And_No_Cache()
    {
        using var engine = CreateEngine();
        var identityService = engine.CreateIdentityService();

        var input = "this-domain-should-not-exist-123.example.invalid";

        var result = await identityService.TryResolveTenantIdAsync(
            input,
            useAnonymousDiscovery: false,     // Discovery explizit deaktiviert
            timeout: TimeSpan.FromSeconds(5),
            ct: CancellationToken.None);

        Assert.Null(result);
    }

    /// <summary>
    /// ResolveTenant gibt eine TenantIdentityInfo zurück, die die
    /// interne Resolve-Logik von TenantIdentityResolver widerspiegelt.
    /// </summary>
    [Fact]
    public void ResolveTenant_Wraps_Internal_Resolver()
    {
        using var engine = CreateEngine();
        var identityService = engine.CreateIdentityService();

        var info = identityService.ResolveTenant("contoso");

        Assert.Null(info.TenantId);
        Assert.Equal("contoso.onmicrosoft.com", info.TenantDomain);
        Assert.Equal("contoso", info.Input);
    }
}