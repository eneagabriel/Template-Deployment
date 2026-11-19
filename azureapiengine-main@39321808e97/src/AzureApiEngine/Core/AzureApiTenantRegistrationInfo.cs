using System;

namespace AzureApiEngine;

/// <summary>
/// Repräsentiert Informationen zu einer Tenant-Registrierung bzw. einem
/// interaktiven Login in der <see cref="AzureApiEngine"/>.
/// Dieser Typ wird von Cmdlets wie <c>Register-AzureApiTenant</c> und
/// <c>Connect-AzureApiEngine</c> zurückgegeben.
/// </summary>
public sealed class AzureApiTenantRegistrationInfo
{
    /// <summary>
    /// Authority-Tenant, der beim Registrieren oder Login verwendet wurde
    /// (GUID, Domain oder z. B. "organizations").
    /// </summary>
    public string AuthorityTenant { get; set; } = string.Empty;

    /// <summary>
    /// Effektive TenantId (GUID-String), sofern bekannt.
    /// Bei Client-Credentials (Register-AzureApiTenant) ist dies typischerweise
    /// gleich dem Wert von <see cref="AuthorityTenant"/>.
    /// Beim interaktiven Login (Connect-AzureApiEngine) stammt dieser Wert aus
    /// dem MSAL-Result und kann von <see cref="AuthorityTenant"/> abweichen.
    /// </summary>
    public string EffectiveTenant { get; set; } = string.Empty;

    /// <summary>
    /// Konto, mit dem die interaktive Anmeldung erfolgt ist.
    /// Bei Client-Credentials-Registrierungen ist dieser Wert leer.
    /// </summary>
    public string Account { get; set; } = string.Empty;

    /// <summary>
    /// ClientId der verwendeten App-Registrierung (Confidential oder Public Client).
    /// </summary>
    public string ClientId { get; set; } = string.Empty;

    /// <summary>
    /// Art der Authentifizierung:
    /// "Secret", "Certificate" oder "Interactive".
    /// </summary>
    public string AuthKind { get; set; } = string.Empty;

    /// <summary>
    /// Optional: Thumbprint des verwendeten Zertifikats (Certificate-Flow).
    /// Nur gesetzt, wenn <see cref="AuthKind"/> = "Certificate" ist.
    /// </summary>
    public string? CertificateThumbprint { get; set; }

    /// <summary>
    /// Ressourcentyp / ScopeKind:
    /// "Default", "Graph", "Arm", "KeyVault" oder "Storage".
    /// </summary>
    public string ApiResourceScope { get; set; } = string.Empty;

    /// <summary>
    /// Scopes, für die beim interaktiven Login ein Token erworben wurde
    /// (nur bei <see cref="AuthKind"/> = "Interactive" relevant).
    /// Bei Client-Credentials-Registrierungen ist dieses Array leer.
    /// </summary>
    public string[] Scopes { get; set; } = Array.Empty<string>();

    /// <summary>
    /// Ablaufzeitpunkt des Tokens (nur beim interaktiven Login relevant).
    /// Bei Client-Credentials-Registrierungen ist dieser Wert null.
    /// </summary>
    public DateTimeOffset? ExpiresAt { get; set; }

    /// <summary>
    /// Zeitpunkt der Registrierung / des Logins (UTC).
    /// </summary>
    public DateTimeOffset RegisteredAt { get; set; }
}