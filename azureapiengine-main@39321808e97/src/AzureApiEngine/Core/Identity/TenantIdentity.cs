using System;

namespace AzureApiEngine;

/// <summary>
/// Repräsentiert eine normalisierte Tenant-Identität, bestehend aus einer optionalen
/// TenantId (GUID) und einer optionalen Domäne. Die Domäne wird aus bekannten
/// Informationen (z. B. Storage Table, Token, Benutzerinput) abgeleitet, kann aber
/// auch null sein, wenn für einen Tenant keine verlässliche Domäne bekannt ist.
/// </summary>
internal sealed class TenantIdentity
{
    /// <summary>
    /// Optional: TenantId als GUID, sofern bekannt oder explizit angegeben.
    /// </summary>
    public Guid? TenantId { get; }

    /// <summary>
    /// Abgeleitete oder explizit bekannte Tenant-Domäne, z. B. "contoso.com",
    /// "contoso.onmicrosoft.com" oder eine andere verifizierte Domäne.
    /// Kann null sein, wenn keine Domäne bekannt ist.
    /// </summary>
    public string? TenantDomain { get; }

    /// <summary>
    /// Ursprünglicher Input des Benutzers (GUID, Domain oder Tenantname).
    /// </summary>
    public string Input { get; }

    /// <summary>
    /// Erstellt eine neue <see cref="TenantIdentity"/>-Instanz.
    /// </summary>
    /// <param name="tenantId">Optionale Tenant-GUID.</param>
    /// <param name="tenantDomain">
    /// Optional bekannte Tenant-Domäne. Kann null sein, wenn keine Domäne bekannt ist.
    /// </param>
    /// <param name="input">Originaler Benutzerinput.</param>
    public TenantIdentity(Guid? tenantId, string? tenantDomain, string input)
    {
        if (string.IsNullOrWhiteSpace(input))
            throw new ArgumentException("Input must not be null or empty.", nameof(input));

        TenantId     = tenantId;
        TenantDomain = tenantDomain;
        Input        = input;
    }

    /// <summary>
    /// Liefert eine Anzeigeform für Logging-Zwecke.
    /// </summary>
    public override string ToString()
    {
        if (TenantId.HasValue && !string.IsNullOrWhiteSpace(TenantDomain))
            return $"{TenantId.Value} ({TenantDomain})";

        if (TenantId.HasValue)
            return $"{TenantId.Value}";

        if (!string.IsNullOrWhiteSpace(TenantDomain))
            return TenantDomain;

        return Input;
    }
}