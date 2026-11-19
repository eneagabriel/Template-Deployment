using System;

namespace AzureApiEngine;

/// <summary>
/// Öffentliche, PowerShell-freundliche Repräsentation eines Service Principals,
/// der aus der Storage Table geladen wurde.
/// </summary>
/// <remarks>
/// Dieser Typ wird vom Cmdlet <c>Get-AzureApiServicePrincipal</c> verwendet,
/// um Einträge des <see cref="ServicePrincipalCatalog"/> in einer stabilen,
/// für Skripte gut konsumierbaren Form bereitzustellen.
/// </remarks>
public sealed class ServicePrincipalInfo
{
    /// <summary>
    /// TenantId (GUID) des Tenants, zu dem dieser Service Principal gehört.
    /// </summary>
    public Guid TenantId { get; init; }

    /// <summary>
    /// Initiale Domäne des Tenants, z. B. "contoso.onmicrosoft.com",
    /// wie sie bei der Erstellung des Tenants vergeben wurde.
    /// </summary>
    public string? TenantInitialDomain { get; init; }

    /// <summary>
    /// Aktuelle Default-Domäne des Tenants, z. B. "contoso.com".
    /// </summary>
    public string TenantDefaultDomain { get; init; } = string.Empty;

    /// <summary>
    /// Weitere verifizierte Domänen des Tenants (ohne Initial- und Default-Domäne).
    /// </summary>
    public string[] TenantVerifiedDomains { get; init; } = Array.Empty<string>();

    /// <summary>
    /// Anzeigename (DisplayName) des Service Principals, entspricht typischerweise dem RowKey.
    /// </summary>
    public string DisplayName { get; init; } = string.Empty;

    /// <summary>
    /// ClientId (AppId) des Service Principals.
    /// </summary>
    public Guid ClientId { get; init; }

    /// <summary>
    /// Zertifikats-Thumbprint, der für diesen Service Principal in der Storage Table hinterlegt ist.
    /// </summary>
    public string CertificateThumbprint { get; init; } = string.Empty;

    /// <summary>
    /// ScopeKind, für den dieser Service Principal bevorzugt verwendet werden soll
    /// (Default, Graph, Arm, KeyVault oder Storage).
    /// </summary>
    public ApiResourceScope ScopeKind { get; init; } = ApiResourceScope.Default;
}