using System;

namespace AzureApiEngine;

/// <summary>
/// Beschreibt einen Service Principal für einen Tenant in der Storage Table.
/// Enthält neben TenantId, ClientId und Zertifikatsinformationen auch
/// Domäneninformationen des Tenants.
/// </summary>
internal sealed class ServicePrincipalEntry
{
    /// <summary>
    /// TenantId (GUID) dieses Eintrags.
    /// </summary>
    public Guid TenantId { get; init; }

    /// <summary>
    /// Initiale Domäne des Tenants, z. B. "contoso.onmicrosoft.com",
    /// wie sie bei der Erstellung des Tenants vergeben wurde.
    /// </summary>
    public string? TenantInitialDomain { get; init; }

    /// <summary>
    /// Aktuelle Default-Domäne des Tenants, z. B. "contoso.com".
    /// Dieses Feld ist Pflicht und wird u. a. für das bevorzugte
    /// Tenant-Mapping im <see cref="TenantIdentityResolver"/> verwendet.
    /// </summary>
    public string TenantDefaultDomain { get; init; } = string.Empty;

    /// <summary>
    /// Weitere verifizierte Domänen des Tenants (ohne Initial- und Default-Domäne).
    /// Diese Liste stammt aus dem Storage-Table-Feld "TenantVerifiedDomains".
    /// </summary>
    public string[] TenantVerifiedDomains { get; init; } = Array.Empty<string>();

    /// <summary>
    /// Anzeigename (DisplayName) des Service Principals, aus RowKey.
    /// </summary>
    public string DisplayName { get; init; } = string.Empty;

    /// <summary>
    /// ClientId (AppId) des Service Principals.
    /// </summary>
    public Guid ClientId { get; init; }

    /// <summary>
    /// Zertifikats-Thumbprint dieses Service Principals.
    /// </summary>
    public string CertificateThumbprint { get; init; } = string.Empty;

    /// <summary>
    /// ScopeKind, für den dieser Service Principal bevorzugt verwendet werden soll.
    /// Wenn in der Tabelle nicht explizit gesetzt, verwenden wir Default.
    /// </summary>
    public ApiResourceScope ScopeKind { get; init; } = ApiResourceScope.Default;
}