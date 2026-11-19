using System;

namespace AzureApiEngine;

/// <summary>
/// Hilfsfunktionen zur Prüfung von Tenant-Domänen gegen
/// Service-Principal-Einträge und DTOs.
/// </summary>
/// <remarks>
/// <para>
/// Diese Klasse kapselt die gemeinsame Logik, ob eine gegebene
/// Domäne zu einem Tenant passt. Sie wird sowohl im internen
/// Catalog-Kontext (<see cref="ServicePrincipalEntry"/>) als auch
/// für die öffentliche DTO-Repräsentation
/// (<see cref="ServicePrincipalInfo"/>) verwendet.
/// </para>
/// <para>
/// Geprüft werden:
/// </para>
/// <list type="bullet">
///   <item><description><see cref="ServicePrincipalEntry.TenantInitialDomain"/> bzw. <see cref="ServicePrincipalInfo.TenantInitialDomain"/></description></item>
///   <item><description><see cref="ServicePrincipalEntry.TenantDefaultDomain"/> bzw. <see cref="ServicePrincipalInfo.TenantDefaultDomain"/></description></item>
///   <item><description><see cref="ServicePrincipalEntry.TenantVerifiedDomains"/> bzw. <see cref="ServicePrincipalInfo.TenantVerifiedDomains"/></description></item>
/// </list>
/// </remarks>
internal static class TenantDomainHelper
{
    /// <summary>
    /// Prüft, ob eine Domäne zu einem internen
    /// <see cref="ServicePrincipalEntry"/> passt.
    /// </summary>
    /// <param name="entry">Interner Service-Principal-Eintrag.</param>
    /// <param name="domain">Zu prüfende Tenant-Domäne.</param>
    /// <returns>
    /// true, wenn die Domäne zur Initial-, Default- oder einer verifizierten
    /// Domäne des Eintrags passt; andernfalls false.
    /// </returns>
    public static bool DomainMatches(ServicePrincipalEntry entry, string domain)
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

    /// <summary>
    /// Prüft, ob eine Domäne zu einem öffentlichen
    /// <see cref="ServicePrincipalInfo"/>-DTO passt.
    /// </summary>
    /// <param name="info">Öffentlicher Service-Principal-DTO.</param>
    /// <param name="domain">Zu prüfende Tenant-Domäne.</param>
    /// <returns>
    /// true, wenn die Domäne zur Initial-, Default- oder einer verifizierten
    /// Domäne des DTO passt; andernfalls false.
    /// </returns>
    public static bool DomainMatches(ServicePrincipalInfo info, string domain)
    {
        if (string.IsNullOrWhiteSpace(domain))
            return false;

        if (!string.IsNullOrWhiteSpace(info.TenantInitialDomain) &&
            domain.Equals(info.TenantInitialDomain, StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        if (domain.Equals(info.TenantDefaultDomain, StringComparison.OrdinalIgnoreCase))
            return true;

        if (info.TenantVerifiedDomains is { Length: > 0 })
        {
            foreach (var d in info.TenantVerifiedDomains)
            {
                if (domain.Equals(d, StringComparison.OrdinalIgnoreCase))
                    return true;
            }
        }

        return false;
    }
}