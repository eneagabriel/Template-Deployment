using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Net.Http;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Lädt Service-Principal-Informationen aus einer Storage Table per REST
/// und stellt Lookup-Funktionen zur Verfügung.
/// Die Storage-Tabelle enthält pro Tenant Einträge mit TenantId (PartitionKey),
/// Domäneninformationen, ClientId, CertificateThumbprint und optional ScopeKind.
/// </summary>
internal sealed class ServicePrincipalCatalog : IDisposable
{
    private readonly StorageTableConfig _config;
    private readonly TenantIdentityResolver _tenantResolver;
    private readonly CertificateCache _certificateCache;
    private readonly IMultiTenantMsalProvider _msalForConfig;
    private readonly TokenIsolationStore _tokenStoreForConfig;
    private readonly IAzureApiObserver? _observer;

    /// <summary>
    /// Index: TenantId (GUID) → Liste der Service-Principal-Einträge.
    /// </summary>
    private readonly ConcurrentDictionary<Guid, List<ServicePrincipalEntry>> _byTenantId = new();

    /// <summary>
    /// Index: Tenant-Domäne (z. B. "contoso.onmicrosoft.com", "contoso.com") → Liste der Service-Principal-Einträge.
    /// </summary>
    private readonly ConcurrentDictionary<string, List<ServicePrincipalEntry>> _byDomain =
        new(StringComparer.OrdinalIgnoreCase);

    private readonly Task _loadTask;
    private readonly CancellationTokenSource _loadCts = new();

    private readonly HttpClient _httpClient;

    /// <summary>
    /// Task, der das asynchrone Laden der Storage Table repräsentiert.
    /// </summary>
    public Task LoadTask => _loadTask;

    /// <summary>
    /// Erstellt einen neuen <see cref="ServicePrincipalCatalog"/> und stößt
    /// das Laden der Storage Table sofort im Hintergrund an.
    /// </summary>
    /// <param name="config">Konfiguration der Storage Table.</param>
    /// <param name="tenantResolver">TenantIdentityResolver der Engine.</param>
    /// <param name="certificateCache">Gemeinsamer CertificateCache der Engine.</param>
    /// <param name="msalProvider">
    /// MSAL-Provider der Engine. Für den Config-Tenant wird intern ein eigener
    /// <see cref="MultiTenantMsalProvider"/> verwendet, um die Storage Table zu lesen.
    /// </param>
    /// <param name="observer">Optionaler Observer für Identity-bezogene Logs.</param>
    public ServicePrincipalCatalog(
        StorageTableConfig       config,
        TenantIdentityResolver   tenantResolver,
        CertificateCache         certificateCache,
        IMultiTenantMsalProvider msalProvider,
        IAzureApiObserver?       observer)
    {
        _config           = config ?? throw new ArgumentNullException(nameof(config));
        _tenantResolver   = tenantResolver ?? throw new ArgumentNullException(nameof(tenantResolver));
        _certificateCache = certificateCache ?? throw new ArgumentNullException(nameof(certificateCache));
        _observer         = observer;

        _config.Validate();

        // Eigener Provider/TokenStore nur für den Zugriff auf die Konfigurationstabelle.
        _msalForConfig       = new MultiTenantMsalProvider(observer);
        _tokenStoreForConfig = new TokenIsolationStore(observer);

        _httpClient = new HttpClient
        {
            Timeout = TimeSpan.FromSeconds(30)
        };

        _loadTask = Task.Run(() => LoadAsync(_loadCts.Token), _loadCts.Token);
    }

    /// <summary>
    /// Lädt alle Service-Principal-Einträge aus der konfigurierten Storage Table
    /// über REST (Table-Endpoint) und baut in-memory Indizes nach TenantId und Domänen auf.
    /// Nutzt Paging über x-ms-continuation-NextPartitionKey/NextRowKey, falls notwendig.
    /// Zusätzlich werden TenantId-zu-Domain-Mappings im <see cref="TenantIdentityResolver"/>
    /// vorab registriert, wobei die Default-Domäne bevorzugt wird.
    /// </summary>
    /// <param name="ct">CancellationToken für den Ladevorgang.</param>
    private async Task LoadAsync(CancellationToken ct)
    {
        _observer?.Debug(
            AzureApiLogEventKind.Identity,
            $"Catalog load started (StorageAccount={_config.StorageAccountName}, Table={_config.TableName}).",
            subSource: "ServicePrincipalCatalog");

        try
        {
            // 1) Config-Tenant über Zertifikat authentifizieren und MSAL-App registrieren.
            var configTenantKey = _config.ConfigTenantId.ToString("D");
            var cert            = _certificateCache.GetCertificate(_config.CertThumb);

            _msalForConfig.RegisterTenantWithCertificate(
                configTenantKey,
                _config.ClientId.ToString("D"),
                cert,
                ApiResourceScope.Storage);

            // 2) Token für Storage-Resource holen.
            const string storageScope = "https://storage.azure.com/.default";

            var tokenEntry = await _tokenStoreForConfig.GetTokenAsync(
                    configTenantKey,
                    storageScope,
                    async () =>
                    {
                        var entry = await _msalForConfig.AcquireAsync(
                                configTenantKey,
                                storageScope,
                                ApiResourceScope.Storage,
                                ct)
                            .ConfigureAwait(false);
                        return entry;
                    },
                    ct)
                .ConfigureAwait(false);

            // 3) REST-Aufrufe gegen Storage Table, inklusive Paging.
            var baseUri = new Uri($"https://{_config.StorageAccountName}.table.core.windows.net/");
            string? nextPartitionKey = null;
            string? nextRowKey       = null;

            int totalCount = 0;

            do
            {
                var tableUri = BuildTableUri(baseUri, nextPartitionKey, nextRowKey);

                using var req = new HttpRequestMessage(HttpMethod.Get, tableUri);
                req.Headers.Authorization = new System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", tokenEntry);

                // Wichtige Storage-Table-spezifische Header:
                // - Accept: JSON-Ausgabe mit minimalem OData-Overhead
                // - x-ms-version: Storage-API-Version
                // - x-ms-date: aktuelles UTC-Datum im RFC1123-Format
                req.Headers.Accept.Clear();
                req.Headers.Accept.ParseAdd("application/json;odata=nometadata");
                req.Headers.Add("x-ms-version", "2020-08-04");
                req.Headers.Add("x-ms-date", DateTime.UtcNow.ToString("R"));

                using var resp = await _httpClient.SendAsync(req, ct).ConfigureAwait(false);
                if (!resp.IsSuccessStatusCode)
                {
                    var body = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);

                    // Fehlerhafte Antwort der Storage Table → Error.
                    _observer?.Error(
                        "Storage table request failed.",
                        new InvalidOperationException($"Status={(int)resp.StatusCode}, Body={body}"),
                        subSource: "ServicePrincipalCatalog");

                    return;
                }

                var json = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
                using var doc = JsonDocument.Parse(json);

                if (!doc.RootElement.TryGetProperty("value", out var valueArray) ||
                    valueArray.ValueKind != JsonValueKind.Array)
                {
                    _observer?.Warn(
                        AzureApiLogEventKind.Identity,
                        "Storage table response has no 'value' array.",
                        subSource: "ServicePrincipalCatalog");
                    return;
                }

                foreach (var entity in valueArray.EnumerateArray())
                {
                    var entry = TryParseEntity(entity);
                    if (entry is null)
                        continue;

                    totalCount++;

                    // TenantId-Index
                    if (!_byTenantId.TryGetValue(entry.TenantId, out var listById))
                    {
                        listById = new List<ServicePrincipalEntry>();
                        _byTenantId[entry.TenantId] = listById;
                    }
                    listById.Add(entry);

                    // Domain-Indizes: Initial, Default, Verified
                    if (!string.IsNullOrWhiteSpace(entry.TenantInitialDomain))
                    {
                        AddDomainIndex(entry.TenantInitialDomain, entry);
                    }

                    AddDomainIndex(entry.TenantDefaultDomain, entry);

                    if (entry.TenantVerifiedDomains is { Length: > 0 })
                    {
                        foreach (var domain in entry.TenantVerifiedDomains)
                        {
                            if (string.IsNullOrWhiteSpace(domain))
                                continue;
                            AddDomainIndex(domain, entry);
                        }
                    }

                    // TenantIdentityResolver-Preseeding:
                    // Nur die Default-Domäne wird als bevorzugte Domain registriert.
                    try
                    {
                        _tenantResolver.RegisterMapping(entry.TenantId, entry.TenantDefaultDomain);
                    }
                    catch (Exception ex)
                    {
                        _observer?.Warn(
                            AzureApiLogEventKind.Identity,
                            $"Failed to register tenant mapping (Domain={entry.TenantDefaultDomain}, Reason={ex.Message}).",
                            subSource: "ServicePrincipalCatalog",
                            tenantId: entry.TenantId.ToString("D"));
                    }
                }

                // Continuation-Header auswerten.
                resp.Headers.TryGetValues("x-ms-continuation-NextPartitionKey", out var nextPkValues);
                resp.Headers.TryGetValues("x-ms-continuation-NextRowKey", out var nextRkValues);

                nextPartitionKey = nextPkValues is not null ? string.Join(",", nextPkValues) : null;
                nextRowKey       = nextRkValues is not null ? string.Join(",", nextRkValues) : null;

            } while (!string.IsNullOrEmpty(nextPartitionKey) || !string.IsNullOrEmpty(nextRowKey));

            _observer?.Info(
                AzureApiLogEventKind.Identity,
                $"Catalog load completed (Entries={totalCount}).",
                subSource: "ServicePrincipalCatalog");
        }
        catch (OperationCanceledException)
        {
            // Cancellation (z.B. bei Dispose) ist hier ein erwartbarer Lifecycle-Fall.
            _observer?.Debug(
                AzureApiLogEventKind.Identity,
                "Catalog load cancelled.",
                subSource: "ServicePrincipalCatalog");
        }
        catch (Exception ex)
        {
            _observer?.Error(
                "Catalog load failed.",
                ex,
                subSource: "ServicePrincipalCatalog");
        }
    }

    /// <summary>
    /// Fügt einen Eintrag in den Domain-Index ein.
    /// </summary>
    /// <param name="domain">Domänenname.</param>
    /// <param name="entry">ServicePrincipalEntry, der dieser Domäne zugeordnet ist.</param>
    private void AddDomainIndex(string domain, ServicePrincipalEntry entry)
    {
        if (string.IsNullOrWhiteSpace(domain))
            return;

        var normalized = domain.Trim();

        if (!_byDomain.TryGetValue(normalized, out var listByDomain))
        {
            listByDomain = new List<ServicePrincipalEntry>();
            _byDomain[normalized] = listByDomain;
        }

        listByDomain.Add(entry);
    }

    /// <summary>
    /// Baut die URI für einen Storage-Table-Request mit optionalen
    /// Continuation-Parametern NextPartitionKey/NextRowKey.
    /// </summary>
    /// <param name="baseUri">Basis-URI des Storage-Table-Endpunkts.</param>
    /// <param name="nextPartitionKey">Optionale Continuation-PartitionKey.</param>
    /// <param name="nextRowKey">Optionale Continuation-RowKey.</param>
    private Uri BuildTableUri(Uri baseUri, string? nextPartitionKey, string? nextRowKey)
    {
        var query = "api-version=2019-02-02";

        if (!string.IsNullOrEmpty(nextPartitionKey))
        {
            query += $"&NextPartitionKey={Uri.EscapeDataString(nextPartitionKey)}";
        }

        if (!string.IsNullOrEmpty(nextRowKey))
        {
            query += $"&NextRowKey={Uri.EscapeDataString(nextRowKey)}";
        }

        return new Uri(baseUri, $"{_config.TableName}?{query}");
    }

    /// <summary>
    /// Versucht, aus einem JSON-Entity-Element der Storage Table einen
    /// <see cref="ServicePrincipalEntry"/> zu erzeugen.
    /// Erwartet u. a. die Properties "PartitionKey" (TenantId),
    /// "TenantDefaultDomain", "ClientId" und "CertificateThumbprint".
    /// Optional können "TenantInitialDomain" und "TenantVerifiedDomains"
    /// (als JSON-Array) vorhanden sein.
    /// </summary>
    /// <param name="entity">JSON-Element mit den Eigenschaften einer Tabellenzeile.</param>
    /// <returns>
    /// Ein <see cref="ServicePrincipalEntry"/> oder <c>null</c>, wenn die Entity
    /// nicht alle erwarteten Felder enthält oder nicht geparst werden kann.
    /// </returns>
    private ServicePrincipalEntry? TryParseEntity(JsonElement entity)
    {
        try
        {
            // TenantId aus PartitionKey
            if (!entity.TryGetProperty("PartitionKey", out var pkEl) ||
                pkEl.ValueKind != JsonValueKind.String)
                return null;

            if (!Guid.TryParse(pkEl.GetString(), out var tenantId))
                return null;

            // DisplayName aus RowKey
            if (!entity.TryGetProperty("RowKey", out var rkEl) ||
                rkEl.ValueKind != JsonValueKind.String)
                return null;

            var displayName = rkEl.GetString() ?? string.Empty;

            // Default-Domain (Pflichtfeld)
            if (!entity.TryGetProperty("TenantDefaultDomain", out var tddEl) ||
                tddEl.ValueKind != JsonValueKind.String)
            {
                _observer?.Warn(
                    AzureApiLogEventKind.Identity,
                    $"Entry has no TenantDefaultDomain and will be skipped (DisplayName={displayName}).",
                    subSource: "ServicePrincipalCatalog",
                    tenantId: tenantId.ToString("D"));
                return null;
            }

            var tenantDefaultDomain = tddEl.GetString() ?? string.Empty;
            if (string.IsNullOrWhiteSpace(tenantDefaultDomain))
            {
                _observer?.Warn(
                    AzureApiLogEventKind.Identity,
                    $"Entry has empty TenantDefaultDomain and will be skipped (DisplayName={displayName}).",
                    subSource: "ServicePrincipalCatalog",
                    tenantId: tenantId.ToString("D"));
                return null;
            }

            // Initial-Domain (optional)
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

            // TenantVerifiedDomains (JSON-Array, optional, ohne Initial- und Default-Domain)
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
        catch (Exception ex)
        {
            _observer?.Warn(
                AzureApiLogEventKind.Identity,
                $"Failed to parse catalog entry (Reason={ex.Message}).",
                subSource: "ServicePrincipalCatalog");
            return null;
        }
    }

    /// <summary>
    /// Wartet darauf, dass der Katalog vollständig geladen wurde.
    /// </summary>
    /// <param name="ct">CancellationToken für den Wartevorgang.</param>
    public async Task EnsureLoadedAsync(CancellationToken ct)
    {
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(ct, _loadCts.Token);
        await _loadTask.WaitAsync(linked.Token).ConfigureAwait(false);
    }

    /// <summary>
    /// Versucht, ServicePrincipal-Einträge für einen Tenant anhand TenantId oder Domäne zu finden.
    /// </summary>
    /// <param name="tenant">Normalisierte TenantIdentity.</param>
    /// <returns>Liste aller gefundenen Einträge für diesen Tenant.</returns>
    public IReadOnlyList<ServicePrincipalEntry> FindEntriesForTenant(TenantIdentity tenant)
    {
        if (tenant is null) throw new ArgumentNullException(nameof(tenant));

        var results = new List<ServicePrincipalEntry>();

        if (tenant.TenantId.HasValue &&
            _byTenantId.TryGetValue(tenant.TenantId.Value, out var listById))
        {
            results.AddRange(listById);
        }

        if (!string.IsNullOrWhiteSpace(tenant.TenantDomain) &&
            _byDomain.TryGetValue(tenant.TenantDomain, out var listByDomain))
        {
            foreach (var e in listByDomain)
            {
                if (!results.Contains(e))
                    results.Add(e);
            }
        }

        return results;
    }

    /// <summary>
    /// Versucht, einen ServicePrincipal-Eintrag anhand Tenant, ScopeKind und
    /// optionalem Namen oder ClientId zu finden. Zuerst wird ein Eintrag mit
    /// spezifischem ScopeKind gesucht, danach ggf. ein Default-Eintrag.
    /// </summary>
    /// <param name="tenant">Normalisierte TenantIdentity.</param>
    /// <param name="scopeKind">Dargestellter ScopeKind.</param>
    /// <param name="servicePrincipalName">Optionaler ServicePrincipalName.</param>
    /// <param name="servicePrincipalClientId">Optionale ServicePrincipal-ClientId.</param>
    /// <returns>Gefundener ServicePrincipalEntry oder null.</returns>
    public ServicePrincipalEntry? TrySelectServicePrincipal(
        TenantIdentity  tenant,
        ApiResourceScope scopeKind,
        string?         servicePrincipalName,
        Guid?           servicePrincipalClientId)
    {
        if (tenant is null) throw new ArgumentNullException(nameof(tenant));

        var entries = FindEntriesForTenant(tenant);
        if (entries.Count == 0)
            return null;

        // 1) Filter nach ClientId
        if (servicePrincipalClientId.HasValue)
        {
            var specific = TryFindByScope(entries, scopeKind, e => e.ClientId == servicePrincipalClientId.Value)
                           ?? TryFindByScope(entries, ApiResourceScope.Default, e => e.ClientId == servicePrincipalClientId.Value);
            return specific;
        }

        // 2) Filter nach DisplayName
        if (!string.IsNullOrWhiteSpace(servicePrincipalName))
        {
            var specific = TryFindByScope(entries, scopeKind, e => e.DisplayName.Equals(servicePrincipalName, StringComparison.OrdinalIgnoreCase))
                           ?? TryFindByScope(entries, ApiResourceScope.Default, e => e.DisplayName.Equals(servicePrincipalName, StringComparison.OrdinalIgnoreCase));
            return specific;
        }

        // 3) Kein expliziter Name/ClientId → ersten passenden Eintrag nach ScopeKind
        var byScope = TryFindByScope(entries, scopeKind, _ => true)
                      ?? TryFindByScope(entries, ApiResourceScope.Default, _ => true);

        return byScope;
    }

    /// <summary>
    /// Liefert alle bekannten Service-Principal-Einträge als flache Liste.
    /// </summary>
    /// <returns>Liste aller ServicePrincipalEntry-Instanzen.</returns>
    public IReadOnlyList<ServicePrincipalEntry> GetAllEntries()
    {
        var result = new List<ServicePrincipalEntry>();

        foreach (var kv in _byTenantId)
        {
            result.AddRange(kv.Value);
        }

        return result;
    }

    /// <summary>
    /// Liefert alle Einträge für eine TenantId.
    /// </summary>
    /// <param name="tenantId">TenantId (GUID), für die Einträge gesucht werden.</param>
    /// <returns>Liste aller Einträge zu diesem Tenant oder eine leere Liste.</returns>
    public IReadOnlyList<ServicePrincipalEntry> FindByTenantId(Guid tenantId)
    {
        if (_byTenantId.TryGetValue(tenantId, out var list))
            return list;

        return Array.Empty<ServicePrincipalEntry>();
    }

    /// <summary>
    /// Liefert alle Einträge für eine Tenant-Domäne.
    /// </summary>
    /// <param name="tenantDomain">Tenant-Domäne, z. B. "contoso.onmicrosoft.com" oder "contoso.com".</param>
    /// <returns>Liste aller Einträge zu dieser Domäne oder eine leere Liste.</returns>
    public IReadOnlyList<ServicePrincipalEntry> FindByTenantDomain(string tenantDomain)
    {
        if (string.IsNullOrWhiteSpace(tenantDomain))
            throw new ArgumentException("Value must not be null or empty.", nameof(tenantDomain));

        if (_byDomain.TryGetValue(tenantDomain, out var list))
            return list;

        return Array.Empty<ServicePrincipalEntry>();
    }

    /// <summary>
    /// Liefert alle Einträge mit der angegebenen ClientId über alle Tenants.
    /// </summary>
    /// <param name="clientId">ClientId (AppId), nach der gefiltert werden soll.</param>
    /// <returns>Liste aller passenden Einträge oder eine leere Liste.</returns>
    public IReadOnlyList<ServicePrincipalEntry> FindByClientId(Guid clientId)
    {
        if (clientId == Guid.Empty)
            throw new ArgumentException("ClientId must not be empty.", nameof(clientId));

        var result = new List<ServicePrincipalEntry>();

        foreach (var kv in _byTenantId)
        {
            foreach (var entry in kv.Value)
            {
                if (entry.ClientId == clientId)
                    result.Add(entry);
            }
        }

        return result;
    }

    /// <summary>
    /// Liefert alle Einträge mit dem angegebenen DisplayName über alle Tenants.
    /// </summary>
    /// <param name="displayName">Exakter DisplayName (case-insensitive) des Service Principals.</param>
    /// <returns>Liste aller passenden Einträge oder eine leere Liste.</returns>
    public IReadOnlyList<ServicePrincipalEntry> FindByDisplayName(string displayName)
    {
        if (string.IsNullOrWhiteSpace(displayName))
            throw new ArgumentException("DisplayName must not be null or empty.", nameof(displayName));

        var result = new List<ServicePrincipalEntry>();

        foreach (var kv in _byTenantId)
        {
            foreach (var entry in kv.Value)
            {
                if (entry.DisplayName.Equals(displayName, StringComparison.OrdinalIgnoreCase))
                    result.Add(entry);
            }
        }

        return result;
    }

    /// <summary>
    /// Liefert alle Einträge, deren DisplayName ein Pattern mit Wildcards erfüllt.
    /// </summary>
    /// <param name="pattern">Pattern mit Wildcards (*, ?), z. B. "*Reader*".</param>
    /// <returns>Liste aller passenden Einträge oder eine leere Liste.</returns>
    public IReadOnlyList<ServicePrincipalEntry> FindByDisplayNameLike(string pattern)
    {
        if (string.IsNullOrWhiteSpace(pattern))
            throw new ArgumentException("Pattern must not be null or empty.", nameof(pattern));

        var wildcard = new System.Management.Automation.WildcardPattern(
            pattern,
            System.Management.Automation.WildcardOptions.IgnoreCase);

        var result = new List<ServicePrincipalEntry>();

        foreach (var kv in _byTenantId)
        {
            foreach (var entry in kv.Value)
            {
                if (wildcard.IsMatch(entry.DisplayName))
                    result.Add(entry);
            }
        }

        return result;
    }

    /// <summary>
    /// Liefert alle Einträge mit einem bestimmten ScopeKind über alle Tenants.
    /// </summary>
    /// <param name="scopeKind">ScopeKind, nach dem gefiltert werden soll.</param>
    /// <returns>Liste aller passenden Einträge oder eine leere Liste.</returns>
    public IReadOnlyList<ServicePrincipalEntry> FindByScopeKind(ApiResourceScope scopeKind)
    {
        var result = new List<ServicePrincipalEntry>();

        foreach (var kv in _byTenantId)
        {
            foreach (var entry in kv.Value)
            {
                if (entry.ScopeKind == scopeKind)
                    result.Add(entry);
            }
        }

        return result;
    }

    private static ServicePrincipalEntry? TryFindByScope(
        IReadOnlyList<ServicePrincipalEntry> entries,
        ApiResourceScope                     scope,
        Func<ServicePrincipalEntry, bool>    predicate)
    {
        foreach (var e in entries)
        {
            if (e.ScopeKind == scope && predicate(e))
                return e;
        }

        return null;
    }

    /// <summary>
    /// Gibt alle internen Ressourcen frei.
    /// </summary>
    public void Dispose()
    {
        _loadCts.Cancel();
        _loadCts.Dispose();
        _httpClient.Dispose();
    }
}