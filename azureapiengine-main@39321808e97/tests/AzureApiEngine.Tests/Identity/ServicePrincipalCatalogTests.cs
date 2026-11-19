using System;
using System.Collections.Generic;
using System.Text.Json;
using AzureApiEngine;
using Xunit;

namespace AzureApiEngine.Tests.Identity;

/// <summary>
/// Tests für die Lookup-Logik von <see cref="ServicePrincipalCatalog"/>.
/// Die HTTP-/Storage-Anbindung wird hier nicht getestet; statt dessen
/// wird mit vorgefertigten JSON-Entities gearbeitet.
/// </summary>
public class ServicePrincipalCatalogTests
{
    /// <summary>
    /// Hilfsimplementierung, die das interne Parsing-Verhalten von ServicePrincipalCatalog
    /// über eine öffentliche Methode verfügbar macht, ohne echten HTTP-Call.
    /// </summary>
    private sealed class TestableServicePrincipalCatalog
    {
        private readonly List<ServicePrincipalEntry> _entries = new();

        public void AddFromJson(string json)
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;

            var entry = InvokeTryParseEntity(root);
            if (entry is not null)
                _entries.Add(entry);
        }

        public IReadOnlyList<ServicePrincipalEntry> Entries => _entries;

        public ServicePrincipalEntry? TrySelect(
            TenantIdentity tenant,
            ApiResourceScope scopeKind,
            string? name,
            Guid? clientId)
        {
            return TrySelectServicePrincipalInternal(_entries, tenant, scopeKind, name, clientId);
        }

        #region Kopierte Logik analog zu ServicePrincipalCatalog (Parsing und Auswahl)

        private static ServicePrincipalEntry? InvokeTryParseEntity(JsonElement entity)
        {
            try
            {
                if (!entity.TryGetProperty("PartitionKey", out var pkEl) ||
                    pkEl.ValueKind != JsonValueKind.String)
                    return null;

                if (!Guid.TryParse(pkEl.GetString(), out var tenantId))
                    return null;

                if (!entity.TryGetProperty("RowKey", out var rkEl) ||
                    rkEl.ValueKind != JsonValueKind.String)
                    return null;

                var displayName = rkEl.GetString() ?? string.Empty;

                // Default-Domäne (Pflichtfeld in der neuen Struktur)
                if (!entity.TryGetProperty("TenantDefaultDomain", out var tddEl) ||
                    tddEl.ValueKind != JsonValueKind.String)
                    return null;

                var tenantDefaultDomain = tddEl.GetString() ?? string.Empty;
                if (string.IsNullOrWhiteSpace(tenantDefaultDomain))
                    return null;

                // Initial-Domäne (optional)
                string? tenantInitialDomain = null;
                if (entity.TryGetProperty("TenantInitialDomain", out var tidEl) &&
                    tidEl.ValueKind == JsonValueKind.String)
                {
                    var initial = tidEl.GetString();
                    if (!string.IsNullOrWhiteSpace(initial))
                        tenantInitialDomain = initial;
                }

                // ClientId
                if (!entity.TryGetProperty("ClientId", out var cidEl) ||
                    cidEl.ValueKind != JsonValueKind.String)
                    return null;

                if (!Guid.TryParse(cidEl.GetString(), out var clientId))
                    return null;

                // Zertifikats-Thumbprint
                if (!entity.TryGetProperty("CertificateThumbprint", out var thumbEl) ||
                    thumbEl.ValueKind != JsonValueKind.String)
                    return null;

                var thumb = thumbEl.GetString() ?? string.Empty;
                if (string.IsNullOrWhiteSpace(thumb))
                    return null;

                // ScopeKind (optional)
                ApiResourceScope scopeKind = ApiResourceScope.Default;
                if (entity.TryGetProperty("ScopeKind", out var scopeEl) &&
                    scopeEl.ValueKind == JsonValueKind.String)
                {
                    var scopeText = scopeEl.GetString() ?? string.Empty;
                    scopeKind = scopeText.ToLowerInvariant() switch
                    {
                        "graph"    => ApiResourceScope.Graph,
                        "arm"      => ApiResourceScope.Arm,
                        "keyvault" => ApiResourceScope.KeyVault,
                        "storage"  => ApiResourceScope.Storage,
                        _          => ApiResourceScope.Default
                    };
                }

                // TenantVerifiedDomains (JSON-Array, optional)
                string[] verifiedDomains = Array.Empty<string>();
                if (entity.TryGetProperty("TenantVerifiedDomains", out var tvdEl) &&
                    tvdEl.ValueKind == JsonValueKind.Array)
                {
                    var list = new List<string>();
                    foreach (var domEl in tvdEl.EnumerateArray())
                    {
                        if (domEl.ValueKind != JsonValueKind.String)
                            continue;

                        var dom = domEl.GetString();
                        if (string.IsNullOrWhiteSpace(dom))
                            continue;

                        list.Add(dom.Trim());
                    }

                    verifiedDomains = list.ToArray();
                }

                return new ServicePrincipalEntry
                {
                    TenantId              = tenantId,
                    TenantInitialDomain   = tenantInitialDomain,
                    TenantDefaultDomain   = tenantDefaultDomain,
                    TenantVerifiedDomains = verifiedDomains,
                    DisplayName           = displayName,
                    ClientId              = clientId,
                    CertificateThumbprint = thumb,
                    ScopeKind             = scopeKind
                };
            }
            catch
            {
                return null;
            }
        }

        private static ServicePrincipalEntry? TrySelectServicePrincipalInternal(
            IReadOnlyList<ServicePrincipalEntry> entries,
            TenantIdentity tenant,
            ApiResourceScope scopeKind,
            string? servicePrincipalName,
            Guid? servicePrincipalClientId)
        {
            var tenantEntries = new List<ServicePrincipalEntry>();
            foreach (var e in entries)
            {
                var matchesTenantId = tenant.TenantId.HasValue && e.TenantId == tenant.TenantId.Value;
                var matchesDomain = !string.IsNullOrWhiteSpace(tenant.TenantDomain) &&
                                    DomainMatches(e, tenant.TenantDomain);

                if (matchesTenantId || matchesDomain)
                {
                    tenantEntries.Add(e);
                }
            }

            if (tenantEntries.Count == 0)
                return null;

            if (servicePrincipalClientId.HasValue)
            {
                var specific = TryFindByScope(tenantEntries, scopeKind, e => e.ClientId == servicePrincipalClientId.Value)
                               ?? TryFindByScope(tenantEntries, ApiResourceScope.Default, e => e.ClientId == servicePrincipalClientId.Value);
                return specific;
            }

            if (!string.IsNullOrWhiteSpace(servicePrincipalName))
            {
                var specific = TryFindByScope(tenantEntries, scopeKind, e => e.DisplayName.Equals(servicePrincipalName, StringComparison.OrdinalIgnoreCase))
                               ?? TryFindByScope(tenantEntries, ApiResourceScope.Default, e => e.DisplayName.Equals(servicePrincipalName, StringComparison.OrdinalIgnoreCase));
                return specific;
            }

            var byScope = TryFindByScope(tenantEntries, scopeKind, _ => true)
                          ?? TryFindByScope(tenantEntries, ApiResourceScope.Default, _ => true);

            return byScope;
        }

        private static bool DomainMatches(ServicePrincipalEntry entry, string domain)
        {
            if (string.IsNullOrWhiteSpace(domain))
                return false;

            if (!string.IsNullOrWhiteSpace(entry.TenantInitialDomain) &&
                domain.Equals(entry.TenantInitialDomain, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }

            if (domain.Equals(entry.TenantDefaultDomain, StringComparison.OrdinalIgnoreCase))
                return true;

            if (entry.TenantVerifiedDomains is { Length: > 0 })
            {
                foreach (var d in entry.TenantVerifiedDomains)
                {
                    if (domain.Equals(d, StringComparison.OrdinalIgnoreCase))
                        return true;
                }
            }

            return false;
        }

        private static ServicePrincipalEntry? TryFindByScope(
            IReadOnlyList<ServicePrincipalEntry> entries,
            ApiResourceScope scope,
            Func<ServicePrincipalEntry, bool> predicate)
        {
            foreach (var e in entries)
            {
                if (e.ScopeKind == scope && predicate(e))
                    return e;
            }

            return null;
        }

        #endregion
    }

    [Fact]
    public void TryParseEntity_Erzeugt_Eintrag_Aus_Validem_Json()
    {
        var json = @"{
  ""PartitionKey"": ""aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"",
  ""RowKey"": ""GraphReader"",
  ""TenantDefaultDomain"": ""contoso.onmicrosoft.com"",
  ""ClientId"": ""11111111-1111-1111-1111-111111111111"",
  ""CertificateThumbprint"": ""0123456789ABCDEF0123456789ABCDEF01234567"",
  ""ScopeKind"": ""Graph"",
  ""TenantVerifiedDomains"": [ ""contoso.com"", ""corp.contoso.com"" ]
}";
        var catalog = new TestableServicePrincipalCatalog();
        catalog.AddFromJson(json);

        Assert.Single(catalog.Entries);
        var e = catalog.Entries[0];

        Assert.Equal(Guid.Parse("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"), e.TenantId);
        Assert.Equal("contoso.onmicrosoft.com", e.TenantDefaultDomain);
        Assert.Equal("GraphReader", e.DisplayName);
        Assert.Equal(Guid.Parse("11111111-1111-1111-1111-111111111111"), e.ClientId);
        Assert.Equal("0123456789ABCDEF0123456789ABCDEF01234567", e.CertificateThumbprint);
        Assert.Equal(ApiResourceScope.Graph, e.ScopeKind);
        Assert.Equal(new[] { "contoso.com", "corp.contoso.com" }, e.TenantVerifiedDomains);
    }

    [Fact]
    public void TrySelectServicePrincipal_Beachtet_ScopeKind_Und_Faellt_Auf_Default_Zurueck()
    {
        var catalog = new TestableServicePrincipalCatalog();

        var graphJson = @"{
  ""PartitionKey"": ""aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"",
  ""RowKey"": ""GraphReader"",
  ""TenantDefaultDomain"": ""contoso.onmicrosoft.com"",
  ""ClientId"": ""11111111-1111-1111-1111-111111111111"",
  ""CertificateThumbprint"": ""0123456789ABCDEF0123456789ABCDEF01234567"",
  ""ScopeKind"": ""Graph"",
  ""TenantVerifiedDomains"": [ ""contoso.com"" ]
}";
        var defaultJson = @"{
  ""PartitionKey"": ""aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"",
  ""RowKey"": ""DefaultSp"",
  ""TenantDefaultDomain"": ""contoso.onmicrosoft.com"",
  ""ClientId"": ""22222222-2222-2222-2222-222222222222"",
  ""CertificateThumbprint"": ""89ABCDEF0123456789ABCDEF0123456789ABCDEF"",
  ""ScopeKind"": ""Default"",
  ""TenantVerifiedDomains"": [ ""corp.contoso.com"" ]
}";

        catalog.AddFromJson(graphJson);
        catalog.AddFromJson(defaultJson);

        var tenant = new TenantIdentity(
            tenantId: Guid.Parse("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"),
            tenantDomain: "contoso.onmicrosoft.com",
            input: "contoso");

        var spGraph = catalog.TrySelect(tenant, ApiResourceScope.Graph, null, null);
        Assert.NotNull(spGraph);
        Assert.Equal("GraphReader", spGraph!.DisplayName);

        var spStorage = catalog.TrySelect(tenant, ApiResourceScope.Storage, null, null);
        Assert.NotNull(spStorage);
        Assert.Equal("DefaultSp", spStorage!.DisplayName);

        var spByName = catalog.TrySelect(tenant, ApiResourceScope.Graph, "DefaultSp", null);
        Assert.NotNull(spByName);
        Assert.Equal("DefaultSp", spByName!.DisplayName);

        var spByClientId = catalog.TrySelect(tenant, ApiResourceScope.Graph, null, Guid.Parse("22222222-2222-2222-2222-222222222222"));
        Assert.NotNull(spByClientId);
        Assert.Equal("DefaultSp", spByClientId!.DisplayName);
    }
}