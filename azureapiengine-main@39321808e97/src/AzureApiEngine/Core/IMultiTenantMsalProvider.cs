using System.Threading;
using System.Threading.Tasks;
using Microsoft.Identity.Client;

namespace AzureApiEngine;

/// <summary>
/// Abstraktion für einen Multi-Tenant-MSAL-Provider.
/// Ermöglicht Austausch/Fakes in Tests und alternative Implementierungen.
/// </summary>
public interface IMultiTenantMsalProvider
{
    /// <summary>
    /// Registriert eine MSAL-Confidential-Client-App für einen Tenant.
    /// Überschreibt eine vorhandene Registrierung für denselben Tenant.
    /// </summary>
    /// <param name="tenantId">Tenant-Id (GUID oder Domain).</param>
    /// <param name="app">Zu registrierende MSAL-App.</param>
    void RegisterTenant(string tenantId, IConfidentialClientApplication app);

    /// <summary>
    /// Registriert eine MSAL-Confidential-Client-App für einen Tenant
    /// und einen speziellen Ressourcen-Scope (Graph/Arm/KeyVault/Storage).
    /// </summary>
    /// <param name="tenantId">Tenant-Id (GUID oder Domain).</param>
    /// <param name="app">Zu registrierende MSAL-App.</param>
    /// <param name="scopeKind">
    /// Scope-Typ, der steuert, für welche Scopes die App verwendet wird.
    /// </param>
    void RegisterTenant(string tenantId, IConfidentialClientApplication app, ApiResourceScope scopeKind);

    /// <summary>
    /// Registriert eine App-Registrierung mit Client-Secret für einen Tenant
    /// und optionalen Ressourcen-Scope (Graph/Arm/KeyVault/Storage/Default).
    /// Diese Convenience-Methode kapselt die Erstellung der MSAL-App
    /// und ruft intern <see cref="RegisterTenant(string, IConfidentialClientApplication, ApiResourceScope)"/> auf.
    /// </summary>
    /// <param name="tenantId">Tenant-Id (GUID oder Domain).</param>
    /// <param name="clientId">ClientId der App-Registrierung.</param>
    /// <param name="clientSecret">Client-Secret im Klartext.</param>
    /// <param name="scopeKind">
    /// Scope-Typ, der steuert, für welche Scopes diese App verwendet wird.
    /// </param>
    void RegisterTenantWithClientSecret(
        string tenantId,
        string clientId,
        string clientSecret,
        ApiResourceScope scopeKind = ApiResourceScope.Default);

    /// <summary>
    /// Registriert eine App-Registrierung mit Zertifikat für einen Tenant
    /// und optionalen Ressourcen-Scope (Graph/Arm/KeyVault/Storage/Default).
    /// Diese Convenience-Methode kapselt die Erstellung der MSAL-App
    /// und ruft intern <see cref="RegisterTenant(string, IConfidentialClientApplication, ApiResourceScope)"/> auf.
    /// </summary>
    /// <param name="tenantId">Tenant-Id (GUID oder Domain).</param>
    /// <param name="clientId">ClientId der App-Registrierung.</param>
    /// <param name="certificate">
    /// X509-Zertifikat, das als Clientzertifikat verwendet werden soll.
    /// </param>
    /// <param name="scopeKind">
    /// Scope-Typ, der steuert, für welche Scopes diese App verwendet wird.
    /// </param>
    void RegisterTenantWithCertificate(
        string tenantId,
        string clientId,
        System.Security.Cryptography.X509Certificates.X509Certificate2 certificate,
        ApiResourceScope scopeKind = ApiResourceScope.Default);

    /// <summary>
    /// Liefert alle registrierten TenantIds.
    /// </summary>
    System.Collections.Generic.IReadOnlyCollection<string> RegisteredTenants { get; }

    /// <summary>
    /// Erwirbt ein Access Token für einen Tenant und Scope über einen
    /// Confidential-Client (Client-Credentials-Flow).
    /// </summary>
    /// <param name="tenantId">Tenant-Id.</param>
    /// <param name="scope">
    /// Resource/Scope, z. B. <c>https://graph.microsoft.com/.default</c>.
    /// </param>
    /// <param name="ct">CancellationToken.</param>
    /// <param name="scopeKind">
    /// Logischer Scope-Typ (Graph, Arm, KeyVault, Storage, Default),
    /// der zur Auswahl der passenden App-Registrierung dient.
    /// </param>
    /// <returns>Ein <see cref="TokenEntry"/> mit Token und Ablaufzeitpunkt.</returns>
    Task<TokenEntry> AcquireAsync(
        string tenantId,
        string scope,
        ApiResourceScope scopeKind,
        CancellationToken ct = default);

    /// <summary>
    /// Erwirbt interaktiv ein Access Token für einen Benutzer (Public Client)
    /// für einen Tenant und eine Menge von Scopes.
    /// </summary>
    /// <remarks>
    /// <para>
    /// Diese Methode kapselt typischerweise einen
    /// <see cref="IPublicClientApplication"/> und ruft
    /// <c>AcquireTokenInteractive</c> bzw. zunächst
    /// <c>AcquireTokenSilent</c> für vorhandene Accounts auf.
    /// </para>
    /// <para>
    /// Sie eignet sich, um das Verhalten von Cmdlets wie
    /// <c>Connect-MgGraph -Scopes ...</c> nachzubilden.
    /// </para>
    /// </remarks>
    /// <param name="tenantId">Tenant-Id (GUID oder Domain, z. B. auch "organizations").</param>
    /// <param name="scopes">
    /// Eine oder mehrere Scopes, z. B. <c>User.Read</c>,
    /// <c>Directory.Read.All</c> oder <c>https://graph.microsoft.com/.default</c>.
    /// </param>
    /// <param name="clientId">
    /// ClientId der Public-Client-App (z. B. der App-Registrierung, die auch
    /// von <c>Connect-MgGraph</c> verwendet wird).
    /// </param>
    /// <param name="redirectUri">
    /// Optionale RedirectUri für den interaktiven Flow. Wenn <c>null</c> oder leer,
    /// werden die MSAL-Defaults verwendet (z. B. Systembrowser).
    /// </param>
    /// <param name="ct">CancellationToken.</param>
    /// <returns>Ein <see cref="TokenEntry"/> mit Token und Ablaufzeitpunkt.</returns>
    Task<TokenEntry> AcquireInteractiveAsync(
        string tenantId,
        string[] scopes,
        string clientId,
        string? redirectUri,
        CancellationToken ct = default);

    /// <summary>
    /// Erwirbt interaktiv ein Benutzer-Token und schränkt die Kontoauswahl mit
    /// einem optionalen LoginHint ein.
    /// </summary>
    Task<TokenEntry> AcquireInteractiveAsync(
        string tenantId,
        string[] scopes,
        string clientId,
        string? redirectUri,
        string? loginHint,
        CancellationToken ct = default)
        => AcquireInteractiveAsync(tenantId, scopes, clientId, redirectUri, ct);

    /// <summary>
    /// Erwirbt interaktiv ein Benutzer-Token und erlaubt dem Aufrufer, bei
    /// einem neuen Tenant explizit die MSAL-Kontoauswahl zu erzwingen.
    /// </summary>
    /// <param name="tenantId">Kanonische Tenant-ID oder Authority-Domäne.</param>
    /// <param name="scopes">Angeforderte Berechtigungsumfänge.</param>
    /// <param name="clientId">Public-Client-ID.</param>
    /// <param name="redirectUri">Optionale Redirect-URI.</param>
    /// <param name="loginHint">Nur bei Reauthentication desselben Tenants zulässiger Kontohinweis.</param>
    /// <param name="forceAccountSelection">
    /// Erzwingt <c>Prompt.SelectAccount</c> und deaktiviert die automatische Auswahl des ersten
    /// gecachten Kontos. Der Wert ist bei einem neuen Member-Tenant zu setzen.
    /// </param>
    /// <param name="ct">CancellationToken.</param>
    Task<TokenEntry> AcquireInteractiveAsync(
        string tenantId,
        string[] scopes,
        string clientId,
        string? redirectUri,
        string? loginHint,
        bool forceAccountSelection,
        CancellationToken ct = default)
        => AcquireInteractiveAsync(tenantId, scopes, clientId, redirectUri, loginHint, ct);

    /// <summary>
    /// Prüft, ob für den angegebenen Tenant/Scope eine Tokenakquise über diesen
    /// Provider grundsätzlich möglich ist (App-Registrierung vorhanden).
    /// <para>
    /// <c>Connect-AzureApiEngine</c> arbeitet primär über den TokenStore und ist
    /// hiervon unabhängig.
    /// </para>
    /// </summary>
    /// <param name="tenantId">Tenant-Id.</param>
    /// <param name="scopeKind">
    /// Logischer Scope-Typ (Graph, Arm, KeyVault, Storage, Default),
    /// für den eine App-Registrierung geprüft werden soll.
    /// </param>
    /// <returns>
    /// <c>true</c>, wenn eine passende App-Registrierung existiert; andernfalls <c>false</c>.
    /// </returns>
    bool CanAcquire(string tenantId, ApiResourceScope scopeKind);
}