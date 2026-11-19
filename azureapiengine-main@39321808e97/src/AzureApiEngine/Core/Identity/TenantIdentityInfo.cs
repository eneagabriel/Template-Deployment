using System;

namespace AzureApiEngine;

/// <summary>
/// Öffentliche, API-freundliche Repräsentation einer Tenant-Identität,
/// basierend auf den Informationen des internen
/// <see cref="TenantIdentityResolver"/>.
/// </summary>
/// <remarks>
/// <para>
/// Diese Klasse dient als stabiles DTO für Consumer außerhalb der Engine
/// (andere C#-Projekte, Bibliotheken, etc.). Sie spiegelt bewusst nur die
/// wichtigsten Felder wider:
/// </para>
/// <list type="bullet">
///   <item><description>
///     <see cref="TenantId"/> – die eindeutige Tenant-GUID, sofern bekannt.
///   </description></item>
///   <item><description>
///     <see cref="TenantDomain"/> – eine bekannte Domäne des Tenants
///     (z.B. Default-Domäne), sofern bekannt.
///   </description></item>
///   <item><description>
///     <see cref="Input"/> – der ursprüngliche Benutzerinput, aus dem die
///     Identität abgeleitet wurde.
///   </description></item>
/// </list>
/// </remarks>
public sealed class TenantIdentityInfo
{
    /// <summary>
    /// Optionale TenantId (GUID), sofern bekannt oder explizit angegeben.
    /// </summary>
    public Guid? TenantId { get; init; }

    /// <summary>
    /// Optional bekannte Tenant-Domäne, z.B. "contoso.com" oder
    /// "contoso.onmicrosoft.com".
    /// </summary>
    public string? TenantDomain { get; init; }

    /// <summary>
    /// Ursprünglicher Eingabewert (GUID, Domäne oder Tenantname).
    /// </summary>
    public string Input { get; init; } = string.Empty;

    /// <summary>
    /// Erstellt eine neue <see cref="TenantIdentityInfo"/>-Instanz.
    /// </summary>
    /// <param name="tenantId">Optionale Tenant-GUID.</param>
    /// <param name="tenantDomain">Optionale bekannte Tenant-Domäne.</param>
    /// <param name="input">Originaler Benutzerinput.</param>
    public TenantIdentityInfo(Guid? tenantId, string? tenantDomain, string input)
    {
        TenantId      = tenantId;
        TenantDomain  = tenantDomain;
        Input         = input ?? throw new ArgumentNullException(nameof(input));
    }

    /// <summary>
    /// Gibt eine menschenlesbare Darstellung für Debug-/Logging-Zwecke zurück.
    /// </summary>
    public override string ToString()
    {
        if (TenantId.HasValue && !string.IsNullOrWhiteSpace(TenantDomain))
            return $"{TenantId.Value} ({TenantDomain})";

        if (TenantId.HasValue)
            return TenantId.Value.ToString("D");

        if (!string.IsNullOrWhiteSpace(TenantDomain))
            return TenantDomain!;

        return Input;
    }
}