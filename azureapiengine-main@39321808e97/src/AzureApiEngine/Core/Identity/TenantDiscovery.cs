using System;
using System.Threading;
using System.Threading.Tasks;

namespace AzureApiEngine
{
    /// <summary>
    /// Öffentliche Fassade für anonyme Tenant-Discovery.
    /// Delegiert intern an TenantDiscoveryHelper.
    /// </summary>
    public static class TenantDiscovery
    {
        /// <summary>
        /// Versucht, aus einer Tenant-Domain (z.B. "contoso.com" oder "contoso.onmicrosoft.com")
        /// eine TenantId (GUID) anonym über den OpenID-Discovery-Endpunkt zu ermitteln.
        /// </summary>
        public static Task<Guid?> TryResolveTenantIdFromDomainAsync(
            string tenantDomain,
            TimeSpan timeout,
            CancellationToken ct = default)
        {
            return TenantDiscoveryHelper.TryResolveTenantIdFromDomainAsync(tenantDomain, timeout, ct);
        }
    }
}