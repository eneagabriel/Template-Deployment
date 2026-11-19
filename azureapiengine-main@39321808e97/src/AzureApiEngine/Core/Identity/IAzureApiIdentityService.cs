using System;
using System.Collections.Generic;
using System.Threading;
using System.Threading.Tasks;

namespace AzureApiEngine;

/// <summary>
/// Öffentliche, wiederverwendbare Fassade rund um die Identity-Funktionalität
/// einer <see cref="AzureApiEngine"/>.
/// <para>
/// Sie stellt insbesondere zwei Gruppen von Funktionen bereit:
/// </para>
/// <list type="bullet">
///   <item><description>
///     Tenant-Auflösung (GUID, Domäne, Name) auf Basis des internen
///     <see cref="TenantIdentityResolver"/> sowie optionaler anonymer
///     Tenant-Discovery.
///   </description></item>
///   <item><description>
///     Zugriff auf den optionalen <see cref="ServicePrincipalCatalog"/>,
///     den die Engine beim Start aus einer Storage Table geladen hat.
///   </description></item>
/// </list>
/// <para>
/// Dieses Interface ist bewusst API-orientiert und verwendet ausschließlich
/// öffentliche, stabile DTOs wie <see cref="TenantIdentityInfo"/> und
/// <see cref="ServicePrincipalInfo"/>.
/// Interne Engine-Typen (z.B. <see cref="TenantIdentity"/> oder
/// <see cref="ServicePrincipalEntry"/>) werden nicht nach außen geleakt.
/// </para>
/// </summary>
public interface IAzureApiIdentityService
{
    /// <summary>
    /// Die zugrunde liegende <see cref="AzureApiEngine"/>-Instanz.
    /// </summary>
    AzureApiEngine Engine { get; }

    /// <summary>
    /// Versucht, aus einem Eingabewert (GUID, Domäne, Tenantname) eine
    /// Tenant-GUID zu ermitteln.
    /// <para>
    /// Reihenfolge:
    /// </para>
    /// <list type="number">
    ///   <item><description>
    ///     Wenn der Input eine GUID ist, wird diese direkt zurückgegeben.
    ///   </description></item>
    ///   <item><description>
    ///     Wenn der Input eine Domäne ist (oder sich daraus ableiten lässt),
    ///     wird zunächst der interne Cache der Engine (TenantIdentityResolver)
    ///     konsultiert.
    ///   </description></item>
    ///   <item><description>
    ///     Wenn der Cache keine Informationen enthält, kann optional eine
    ///     anonyme Tenant-Discovery über den OpenID-Endpoint durchgeführt werden.
    ///   </description></item>
    /// </list>
    /// </summary>
    /// <param name="input">
    /// GUID, Domäne, URL oder Tenantname, z.B. "contoso",
    /// "contoso.com", "contoso.onmicrosoft.com",
    /// "https://contoso.com" oder
    /// "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee".
    /// </param>
    /// <param name="useAnonymousDiscovery">
    /// Wenn <c>true</c>, wird – falls weder GUID noch Cache-Treffer vorliegen –
    /// als Fallback der anonyme OpenID-Discovery-Endpunkt verwendet.
    /// </param>
    /// <param name="timeout">
    /// Timeout für den Discovery-Aufruf. Wird nur verwendet, wenn
    /// <paramref name="useAnonymousDiscovery"/> = true ist.
    /// </param>
    /// <param name="ct">CancellationToken für Discovery-Fallback.</param>
    /// <returns>
    /// Eine Tenant-GUID oder <c>null</c>, wenn keine konkrete GUID ermittelt
    /// werden konnte.
    /// </returns>
    Task<Guid?> TryResolveTenantIdAsync(
        string   input,
        bool     useAnonymousDiscovery = true,
        TimeSpan? timeout              = null,
        CancellationToken ct           = default);

    /// <summary>
    /// Normalisiert einen Tenant-Input (GUID, Domäne oder Name) in eine
    /// API-freundliche <see cref="TenantIdentityInfo"/>-Repräsentation.
    /// <para>
    /// Diese Methode entspricht funktional dem Aufruf des internen
    /// <see cref="TenantIdentityResolver.Resolve(string)"/>,
    /// gibt das Ergebnis jedoch als öffentliches DTO zurück.
    /// </para>
    /// </summary>
    /// <param name="input">
    /// Tenant-Input (GUID, Domäne oder Name).
    /// Beispiele: "contoso", "contoso.com",
    /// "contoso.onmicrosoft.com",
    /// "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee".
    /// </param>
    /// <returns>Normalisierte Tenant-Identität.</returns>
    TenantIdentityInfo ResolveTenant(string input);

    /// <summary>
    /// Prüft, ob die Engine einen Service-Principal-Katalog geladen hat
    /// (d.h. ob sie mit einer gültigen <see cref="StorageTableConfig"/>
    /// erstellt wurde und der <see cref="ServicePrincipalCatalog"/> initialisiert ist).
    /// </summary>
    bool HasServicePrincipalCatalog { get; }

    /// <summary>
    /// Liefert alle Service-Principal-Einträge aus dem internen
    /// <see cref="ServicePrincipalCatalog"/> als öffentliche
    /// <see cref="ServicePrincipalInfo"/>-Objekte.
    /// </summary>
    /// <param name="ct">CancellationToken für den Ladevorgang.</param>
    /// <returns>
    /// Eine Liste von <see cref="ServicePrincipalInfo"/>.
    /// Ist kein Katalog konfiguriert oder konnte dieser nicht geladen werden,
    /// wird eine <see cref="InvalidOperationException"/> geworfen.
    /// </returns>
    Task<IReadOnlyList<ServicePrincipalInfo>> GetAllServicePrincipalsAsync(
        CancellationToken ct = default);

    /// <summary>
    /// Liefert alle Service Principals für einen bestimmten Tenant
    /// (GUID oder Domäne).
    /// </summary>
    /// <param name="tenant">
    /// TenantId (GUID) oder Tenant-Domäne
    /// (z.B. "contoso.onmicrosoft.com" oder "contoso.com").
    /// </param>
    /// <param name="ct">CancellationToken.</param>
    Task<IReadOnlyList<ServicePrincipalInfo>> GetServicePrincipalsForTenantAsync(
        string tenant,
        CancellationToken ct = default);

    /// <summary>
    /// Liefert alle Service Principals mit einer bestimmten ClientId
    /// (AppId) über alle Tenants.
    /// </summary>
    /// <param name="clientId">ClientId (AppId) als GUID.</param>
    /// <param name="ct">CancellationToken.</param>
    Task<IReadOnlyList<ServicePrincipalInfo>> GetServicePrincipalsByClientIdAsync(
        Guid clientId,
        CancellationToken ct = default);

    /// <summary>
    /// Liefert alle Service Principals mit einem bestimmten DisplayName
    /// (exakter Vergleich, case-insensitive) über alle Tenants.
    /// </summary>
    /// <param name="displayName">Anzeigename (RowKey) des Service Principals.</param>
    /// <param name="ct">CancellationToken.</param>
    Task<IReadOnlyList<ServicePrincipalInfo>> GetServicePrincipalsByDisplayNameAsync(
        string displayName,
        CancellationToken ct = default);

    /// <summary>
    /// Liefert alle Service Principals, deren DisplayName ein Pattern mit
    /// Wildcards (*, ?) erfüllt.
    /// </summary>
    /// <param name="pattern">Pattern, z.B. "*Reader*" oder "App-*".</param>
    /// <param name="ct">CancellationToken.</param>
    Task<IReadOnlyList<ServicePrincipalInfo>> GetServicePrincipalsByDisplayNameLikeAsync(
        string pattern,
        CancellationToken ct = default);

    /// <summary>
    /// Liefert alle Service Principals mit einem bestimmten
    /// <see cref="ApiResourceScope"/> (Default, Graph, Arm, KeyVault, Storage).
    /// </summary>
    /// <param name="scopeKind">ScopeKind, nach dem gefiltert werden soll.</param>
    /// <param name="ct">CancellationToken.</param>
    Task<IReadOnlyList<ServicePrincipalInfo>> GetServicePrincipalsByScopeKindAsync(
        ApiResourceScope scopeKind,
        CancellationToken ct = default);

    /// <summary>
    /// Erweiterte Variante für ServicePrincipal-Abfragen nach DisplayName:
    /// implementiert die „smart“ Logik wie im PowerShell-Cmdlet
    /// <c>Get-AzureApiServicePrincipal</c>:
    /// <list type="bullet">
    ///   <item><description>
    ///     Wenn das Pattern keine Wildcards enthält, werden zuerst exakte Treffer gesucht;
    ///     wenn keine existieren, wird eine Wildcard-Suche mit dem Pattern ausgeführt.
    ///   </description></item>
    ///   <item><description>
    ///     Optional können TenantId, TenantDomain und ScopeKind zusätzlich als UND-Filter
    ///     angewendet werden.
    ///   </description></item>
    /// </list>
    /// </summary>
    /// <param name="displayName">DisplayName-Pattern (ohne oder mit Wildcards).</param>
    /// <param name="tenantIdFilter">Optionaler TenantId-Filter.</param>
    /// <param name="tenantDomain">Optionale Tenant-Domäne für zusätzliche Filterung.</param>
    /// <param name="scopeKindFilter">Optionaler ScopeKind-Filter.</param>
    /// <param name="ct">CancellationToken.</param>
    /// <returns>Gefilterte ServicePrincipalInfo-Einträge.</returns>
    Task<IReadOnlyList<ServicePrincipalInfo>> GetServicePrincipalsByDisplayNameSmartAsync(
        string          displayName,
        Guid?           tenantIdFilter   = null,
        string?         tenantDomain     = null,
        ApiResourceScope? scopeKindFilter = null,
        CancellationToken ct             = default);
}