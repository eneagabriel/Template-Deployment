using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Identity.Client;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Verwaltet MSAL-Client-Anwendungen (Confidential- und Public-Clients)
/// pro Tenant und stellt Methoden zum Erwerb von Access Tokens bereit.
/// </summary>
/// <remarks>
/// Für Confidential-Clients können mehrere App-Registrierungen pro Tenant
/// hinterlegt werden, differenziert nach <see cref="ApiResourceScope"/>:
/// <list type="bullet">
///   <item><description><see cref="ApiResourceScope.Graph"/> – für Microsoft Graph.</description></item>
///   <item><description><see cref="ApiResourceScope.Arm"/> – für Azure Resource Manager.</description></item>
///   <item><description><see cref="ApiResourceScope.KeyVault"/> – für Azure Key Vault.</description></item>
///   <item><description><see cref="ApiResourceScope.Storage"/> – für Azure Storage.</description></item>
///   <item><description><see cref="ApiResourceScope.Default"/> – Fallback für alle anderen Scopes.</description></item>
/// </list>
/// </remarks>
public sealed class MultiTenantMsalProvider : IMultiTenantMsalProvider
{
    private const string GraphCliPublicClientId = "14d82eec-204b-4c2f-b7e8-296a70dab67e";

    /// <summary>
    /// Default-Confidential-Client pro Tenant (Fallback).
    /// </summary>
    private readonly ConcurrentDictionary<string, IConfidentialClientApplication> _defaultApps = new();

    /// <summary>Confidential-Client für Microsoft Graph pro Tenant.</summary>
    private readonly ConcurrentDictionary<string, IConfidentialClientApplication> _graphApps = new();

    /// <summary>Confidential-Client für Azure Resource Manager pro Tenant.</summary>
    private readonly ConcurrentDictionary<string, IConfidentialClientApplication> _armApps = new();

    /// <summary>Confidential-Client für Azure Key Vault pro Tenant.</summary>
    private readonly ConcurrentDictionary<string, IConfidentialClientApplication> _kvApps = new();

    /// <summary>Confidential-Client für Azure Storage pro Tenant.</summary>
    private readonly ConcurrentDictionary<string, IConfidentialClientApplication> _storageApps = new();

    /// <summary>
    /// Public-Clients für interaktive Benutzer-Logins,
    /// indiziert über "tenantId::clientId::redirectUri".
    /// </summary>
    private readonly ConcurrentDictionary<string, IPublicClientApplication> _publicApps = new();

    /// <summary>
    /// Optionaler Observer für Identity-bezogene Ereignisse (Tenant-Registrierung, Token-Akquise).
    /// </summary>
    private IAzureApiObserver? _observer;

    /// <summary>
    /// Erstellt einen neuen <see cref="MultiTenantMsalProvider"/>.
    /// </summary>
    /// <param name="observer">
    /// Optionaler Observer, an den Identity-bezogene Log-Ereignisse gemeldet werden.
    /// </param>
    public MultiTenantMsalProvider(IAzureApiObserver? observer = null)
    {
        _observer = observer;
    }

    /// <summary>
    /// Aktualisiert den Observer dieses Providers (z. B. wenn die Engine
    /// zur Laufzeit einen neuen Observer via Set-AzureApiLogging setzt).
    /// </summary>
    /// <param name="observer">Neuer Observer oder <c>null</c>, um Logging zu deaktivieren.</param>
    internal void SetObserver(IAzureApiObserver? observer)
        => _observer = observer;

    /// <inheritdoc />
    public void RegisterTenant(string tenantId, IConfidentialClientApplication app)
        => RegisterTenant(tenantId, app, ApiResourceScope.Default);

    /// <inheritdoc />
    public void RegisterTenant(string tenantId, IConfidentialClientApplication app, ApiResourceScope scopeKind)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(tenantId);
        ArgumentNullException.ThrowIfNull(app);

        switch (scopeKind)
        {
            case ApiResourceScope.Graph:
                _graphApps[tenantId] = app;
                break;
            case ApiResourceScope.Arm:
                _armApps[tenantId] = app;
                break;
            case ApiResourceScope.KeyVault:
                _kvApps[tenantId] = app;
                break;
            case ApiResourceScope.Storage:
                _storageApps[tenantId] = app;
                break;
            default:
                _defaultApps[tenantId] = app;
                break;
        }

        var clientId = app.AppConfig?.ClientId ?? "<unknown-client>";
        var authority = app.Authority ?? "<no-authority>";
        var redirect = app.AppConfig?.RedirectUri;
        var redirectInfo = string.IsNullOrWhiteSpace(redirect) ? "<none>" : redirect;

        _observer?.Info(
            AzureApiLogEventKind.Identity,
            $"Confidential client registered (ScopeKind={scopeKind}, ClientId={clientId}, Authority={authority}, RedirectUri={redirectInfo}).",
            subSource: "MultiTenantMsalProvider",
            tenantId: tenantId);
    }

    /// <inheritdoc />
    public void RegisterTenantWithClientSecret(
        string tenantId,
        string clientId,
        string clientSecret,
        ApiResourceScope scopeKind = ApiResourceScope.Default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(tenantId);
        ArgumentException.ThrowIfNullOrWhiteSpace(clientId);
        ArgumentException.ThrowIfNullOrWhiteSpace(clientSecret);

        var app = ConfidentialClientApplicationBuilder
            .Create(clientId)
            .WithAuthority(AzureCloudInstance.AzurePublic, tenantId)
            .WithClientSecret(clientSecret)
            .Build();

        RegisterTenant(tenantId, app, scopeKind);
    }

    /// <inheritdoc />
    public void RegisterTenantWithCertificate(
        string tenantId,
        string clientId,
        System.Security.Cryptography.X509Certificates.X509Certificate2 certificate,
        ApiResourceScope scopeKind = ApiResourceScope.Default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(tenantId);
        ArgumentException.ThrowIfNullOrWhiteSpace(clientId);
        ArgumentNullException.ThrowIfNull(certificate);

        var app = ConfidentialClientApplicationBuilder
            .Create(clientId)
            .WithAuthority(AzureCloudInstance.AzurePublic, tenantId)
            .WithCertificate(certificate)
            .Build();

        RegisterTenant(tenantId, app, scopeKind);
    }

    /// <inheritdoc />
    public IReadOnlyCollection<string> RegisteredTenants =>
        _defaultApps.Keys
            .Union(_graphApps.Keys)
            .Union(_armApps.Keys)
            .Union(_kvApps.Keys)
            .Union(_storageApps.Keys)
            .Distinct()
            .ToArray();

    /// <inheritdoc />
    public async Task<TokenEntry> AcquireAsync(
        string tenantId,
        string scope,
        ApiResourceScope scopeKind,
        CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(tenantId);
        ArgumentException.ThrowIfNullOrWhiteSpace(scope);

        var app = ResolveAppForScopeKind(tenantId, scopeKind);

        _observer?.Trace(
            AzureApiLogEventKind.Identity,
            $"Acquiring application token (ScopeKind={scopeKind}, Scope={scope}).",
            subSource: "MultiTenantMsalProvider",
            tenantId: tenantId);

        var result = await app
            .AcquireTokenForClient(new[] { scope })
            .ExecuteAsync(ct)
            .ConfigureAwait(false);

        _observer?.Trace(
            AzureApiLogEventKind.Identity,
            $"Application token acquired (Scope={scope}, ExpiresOn={result.ExpiresOn:O}).",
            subSource: "MultiTenantMsalProvider",
            tenantId: result.TenantId);

        return new TokenEntry(result.AccessToken, result.ExpiresOn, result.TenantId);
    }

    /// <summary>
    /// Wählt anhand des Scope-Typs (Graph/Arm/KeyVault/Storage/Default)
    /// die passende Confidential-Client-App für einen Tenant aus.
    /// </summary>
    /// <param name="tenantId">Tenant-Id (GUID oder Domain).</param>
    /// <param name="scopeKind">Angeforderter Scope-Typ.</param>
    /// <returns>
    /// Eine registrierte <see cref="IConfidentialClientApplication"/>, andernfalls wird eine
    /// <see cref="InvalidOperationException"/> geworfen.
    /// </returns>
    private IConfidentialClientApplication ResolveAppForScopeKind(string tenantId, ApiResourceScope scopeKind)
    {
        return scopeKind switch
        {
            ApiResourceScope.Graph => _graphApps.TryGetValue(tenantId, out var g)
                ? g
                : GetDefaultAppOrThrow(tenantId, "Graph"),

            ApiResourceScope.Arm => _armApps.TryGetValue(tenantId, out var a)
                ? a
                : GetDefaultAppOrThrow(tenantId, "Arm"),

            ApiResourceScope.KeyVault => _kvApps.TryGetValue(tenantId, out var kv)
                ? kv
                : GetDefaultAppOrThrow(tenantId, "KeyVault"),

            ApiResourceScope.Storage => _storageApps.TryGetValue(tenantId, out var s)
                ? s
                : GetDefaultAppOrThrow(tenantId, "Storage"),

            _ => GetDefaultAppOrThrow(tenantId, "Default")
        };
    }

    /// <summary>
    /// Liefert die Default-App für einen Tenant oder wirft eine Exception,
    /// wenn keine registriert ist.
    /// </summary>
    /// <param name="tenantId">Tenant-Id.</param>
    /// <param name="kind">Scope-Typ für Logging/Fehlermeldungen.</param>
    /// <returns>Die gefundene <see cref="IConfidentialClientApplication"/>.</returns>
    /// <exception cref="InvalidOperationException">
    /// Wird geworfen, wenn keine passende App für den Tenant registriert ist.
    /// </exception>
    private IConfidentialClientApplication GetDefaultAppOrThrow(string tenantId, string kind)
    {
        if (_defaultApps.TryGetValue(tenantId, out var app))
            return app;

        var knownTenants = RegisteredTenants;
        var known = knownTenants.Count == 0
            ? "No tenants registered."
            : "Known tenants: " + string.Join(", ", knownTenants);

        throw new InvalidOperationException(
            $"No suitable MSAL app registered for tenant [{tenantId}] (scopeKind={kind}). {known} " +
            "Use Register-AzureApiTenant with -ApiResourceScope to register one.");
    }

    /// <inheritdoc />
    public async Task<TokenEntry> AcquireInteractiveAsync(
        string tenantId,
        string[] scopes,
        string clientId,
        string? redirectUri,
        CancellationToken ct = default)
        => await AcquireInteractiveAsync(
                tenantId,
                scopes,
                clientId,
                redirectUri,
                loginHint: null,
                ct)
            .ConfigureAwait(false);

    /// <inheritdoc />
    public async Task<TokenEntry> AcquireInteractiveAsync(
        string tenantId,
        string[] scopes,
        string clientId,
        string? redirectUri,
        string? loginHint,
        CancellationToken ct = default)
        => await AcquireInteractiveAsync(
                tenantId,
                scopes,
                clientId,
                redirectUri,
                loginHint,
                forceAccountSelection: false,
                ct)
            .ConfigureAwait(false);

    /// <inheritdoc />
    public async Task<TokenEntry> AcquireInteractiveAsync(
        string tenantId,
        string[] scopes,
        string clientId,
        string? redirectUri,
        string? loginHint,
        bool forceAccountSelection,
        CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(tenantId);
        ArgumentException.ThrowIfNullOrWhiteSpace(clientId);
        if (scopes is null || scopes.Length == 0)
            throw new ArgumentException("At least one scope must be provided.", nameof(scopes));
        if (forceAccountSelection && !string.IsNullOrWhiteSpace(loginHint))
            throw new ArgumentException(
                "ForceAccountSelection darf nicht mit LoginHint kombiniert werden; ein Kontohinweis gilt nur " +
                "für eine Neuanmeldung im identischen Tenant-Kontext.",
                nameof(loginHint));

        var key = $"{tenantId}::{clientId}::{redirectUri ?? "<default>"}";

        var app = _publicApps.GetOrAdd(key, _ =>
        {
            var builder = PublicClientApplicationBuilder
                .Create(clientId)
                .WithAuthority(AzureCloudInstance.AzurePublic, tenantId);

            if (!string.IsNullOrWhiteSpace(redirectUri))
            {
                if (redirectUri.StartsWith("urn:ietf:wg:oauth:2.0:oob", StringComparison.OrdinalIgnoreCase))
                {
                    throw new InvalidOperationException(
                        "Out-of-band redirect URIs (urn:ietf:wg:oauth:2.0:oob) are no longer supported by MSAL. " +
                        "Use a loopback URI such as http://localhost or leave RedirectUri null to use MSAL defaults.");
                }

                builder = builder.WithRedirectUri(redirectUri);
            }
            else
            {
                if (string.Equals(clientId, GraphCliPublicClientId, StringComparison.OrdinalIgnoreCase))
                {
                    builder = builder.WithRedirectUri("http://localhost");
                }
            }

            return builder.Build();
        });

        _observer?.Info(
            AzureApiLogEventKind.Identity,
            $"Interactive token acquisition started (ClientId={clientId}, RedirectUri={redirectUri ?? "<default>"}).",
            subSource: "MultiTenantMsalProvider",
            tenantId: tenantId);

        var accounts = await app.GetAccountsAsync().ConfigureAwait(false);
        var first = SelectCachedAccount(accounts, loginHint, forceAccountSelection);

        AuthenticationResult result;

        if (first is not null)
        {
            try
            {
                result = await app.AcquireTokenSilent(scopes, first)
                    .ExecuteAsync(ct)
                    .ConfigureAwait(false);
            }
            catch (MsalUiRequiredException)
            {
                _observer?.Debug(
                    AzureApiLogEventKind.Identity,
                    "Silent token acquisition requires user interaction; falling back to interactive login.",
                    subSource: "MultiTenantMsalProvider",
                    tenantId: tenantId);

                var interactive = app.AcquireTokenInteractive(scopes)
                    .WithUseEmbeddedWebView(false);

                if (forceAccountSelection)
                    interactive = interactive.WithPrompt(Prompt.SelectAccount);
                else if (!string.IsNullOrWhiteSpace(loginHint))
                    interactive = interactive.WithLoginHint(loginHint);

                result = await interactive.ExecuteAsync(ct).ConfigureAwait(false);
            }
        }
        else
        {
            var interactive = app.AcquireTokenInteractive(scopes)
                .WithUseEmbeddedWebView(false);

            if (forceAccountSelection)
                interactive = interactive.WithPrompt(Prompt.SelectAccount);
            else if (!string.IsNullOrWhiteSpace(loginHint))
                interactive = interactive.WithLoginHint(loginHint);

            result = await interactive.ExecuteAsync(ct).ConfigureAwait(false);
        }

        var upn = result.Account?.Username;

        _observer?.Info(
            AzureApiLogEventKind.Identity,
            $"Interactive token acquisition succeeded (Scopes={string.Join(",", scopes)}, ExpiresOn={result.ExpiresOn:O}).",
            subSource: "MultiTenantMsalProvider",
            tenantId: result.TenantId);

        return new TokenEntry(result.AccessToken, result.ExpiresOn, result.TenantId, upn);
    }

    /// <summary>
    /// Wählt ein gecachtes Konto nur innerhalb des aktuellen Tenant-Clients. Wird für den ersten
    /// Login eines neuen Members explizite Kontoauswahl verlangt, liefert die Funktion absichtlich
    /// keinen Account, sodass der anschließende interaktive Pfad mit Prompt.SelectAccount läuft.
    /// </summary>
    internal static IAccount? SelectCachedAccount(
        IEnumerable<IAccount> accounts,
        string? loginHint,
        bool forceAccountSelection)
    {
        ArgumentNullException.ThrowIfNull(accounts);

        if (forceAccountSelection)
            return null;

        if (string.IsNullOrWhiteSpace(loginHint))
            return accounts.FirstOrDefault();

        return accounts.FirstOrDefault(account =>
            string.Equals(account.Username, loginHint, StringComparison.OrdinalIgnoreCase));
    }

    /// <inheritdoc />
    public bool CanAcquire(string tenantId, ApiResourceScope scopeKind)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(tenantId);

        return scopeKind switch
        {
            ApiResourceScope.Graph => _graphApps.ContainsKey(tenantId) || _defaultApps.ContainsKey(tenantId),
            ApiResourceScope.Arm => _armApps.ContainsKey(tenantId) || _defaultApps.ContainsKey(tenantId),
            ApiResourceScope.KeyVault => _kvApps.ContainsKey(tenantId) || _defaultApps.ContainsKey(tenantId),
            ApiResourceScope.Storage => _storageApps.ContainsKey(tenantId) || _defaultApps.ContainsKey(tenantId),
            _ => _defaultApps.ContainsKey(tenantId)
        };
    }
}