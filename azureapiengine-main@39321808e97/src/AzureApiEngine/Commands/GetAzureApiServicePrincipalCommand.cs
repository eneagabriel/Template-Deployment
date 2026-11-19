using System;
using System.Collections.Generic;
using System.Management.Automation;
using System.Threading;

namespace AzureApiEngine.Commands;

/// <summary>
/// Gibt Service-Principal-Informationen aus der von der <see cref="AzureApiEngine"/> konfigurierten
/// Storage Table zurück.
/// </summary>
/// <remarks>
/// <para>
/// Die Einträge stammen aus dem <see cref="ServicePrincipalCatalog"/>, der beim Erstellen der Engine
/// anhand von <see cref="StorageTableConfig"/> im Hintergrund geladen wird.
/// </para>
/// <para>
/// Das Cmdlet unterscheidet explizit zwischen folgenden Situationen:
/// </para>
/// <list type="bullet">
///   <item><description>
///     Die Engine wurde ohne <see cref="StorageTableConfig"/> erstellt: in diesem Fall ist überhaupt kein
///     Service-Principal-Katalog verfügbar und das Cmdlet wirft eine Fehlermeldung.
///   </description></item>
///   <item><description>
///     Eine StorageTableConfig ist konfiguriert, aber der Katalog konnte nicht geladen werden
///     (z. B. wegen Zertifikats- oder Netzwerkfehlern): das Cmdlet wirft eine entsprechende
///     Fehlermeldung.
///   </description></item>
///   <item><description>
///     Der Katalog wurde erfolgreich geladen, enthält aber entweder keine Einträge oder keine
///     Einträge, die den Filterkriterien entsprechen: in diesem Fall wird keine Ausnahme
///     geworfen, sondern einfach kein Objekt ausgegeben. Details können über <c>-Verbose</c>
///     eingesehen werden.
///   </description></item>
/// </list>
/// <para>
/// Es stehen mehrere ParameterSets zur Verfügung, die unterschiedliche Filterkombinationen erlauben:
/// </para>
/// <list type="bullet">
///   <item><description><b>All</b> – ohne weitere Filter wird die gesamte Tabelle zurückgegeben.</description></item>
///   <item><description><b>ByTenant</b> – Filter nach TenantId (Guid) oder Tenant-Domäne.</description></item>
///   <item><description><b>ByClientId</b> – Filter nach ClientId (optional kombiniert mit TenantId/Tenant-Domäne und ScopeKind).</description></item>
///   <item><description><b>ByDisplayName</b> – Filter nach DisplayName mit optionalen Wildcards (optional kombiniert mit TenantId/Tenant-Domäne und ScopeKind).</description></item>
///   <item><description><b>ByScopeKind</b> – Filter nach ScopeKind, optional kombiniert mit TenantId/Tenant-Domäne.</description></item>
/// </list>
/// <para>
/// Der DisplayName-Filter wird immer als Pattern interpretiert. Enthält er keine Wildcards,
/// werden zunächst exakte Treffer bevorzugt; falls keine exakten Treffer gefunden werden,
/// wird das Pattern als Wildcard-Ausdruck ausgewertet.
/// </para>
/// <para>
/// Intern nutzt dieses Cmdlet den <see cref="IAzureApiIdentityService"/> über
/// <see cref="AzureApiEngine.CreateIdentityService"/>, sodass dieselbe Logik
/// für Katalogzugriffe auch für andere C#-Clients verfügbar ist. Zusätzliche
/// Filter (TenantIdFilter, TenantDomain, ScopeKind) werden als UND-Filter
/// angewendet.
/// </para>
/// </remarks>
[Cmdlet(VerbsCommon.Get, "AzureApiServicePrincipal", DefaultParameterSetName = "All")]
[OutputType(typeof(ServicePrincipalInfo))]
public sealed class GetAzureApiServicePrincipalCommand : PSCmdlet
{
    private readonly CancellationTokenSource _cts = new();

    /// <summary>
    /// Engine, deren ServicePrincipalCatalog abgefragt werden soll.
    /// </summary>
    [Parameter(Mandatory = true, ValueFromPipeline = true)]
    [ValidateNotNull]
    public AzureApiEngine Engine { get; set; } = null!;

    /// <summary>
    /// All-ParameterSet: gibt ohne weitere Filter alle Einträge aus.
    /// </summary>
    [Parameter(Mandatory = false, ParameterSetName = "All")]
    public SwitchParameter All { get; set; }

    /// <summary>
    /// ByTenant-ParameterSet: Filter nach TenantId (GUID) oder Tenant-Domäne.
    /// Mindestens einer der beiden Parameter muss gesetzt sein.
    /// </summary>
    [Parameter(Mandatory = false, ParameterSetName = "ByTenant")]
    public Guid TenantId { get; set; }

    /// <summary>
    /// Optionaler Filter nach Tenant-Domäne, z. B. "contoso.onmicrosoft.com" oder "contoso.com".
    /// In mehreren ParameterSets nutzbar, um die Treffermenge einzuschränken.
    /// </summary>
    [Parameter(Mandatory = false, ParameterSetName = "ByTenant")]
    [Parameter(Mandatory = false, ParameterSetName = "ByClientId")]
    [Parameter(Mandatory = false, ParameterSetName = "ByDisplayName")]
    [Parameter(Mandatory = false, ParameterSetName = "ByScopeKind")]
    [ValidateNotNullOrEmpty]
    public string? TenantDomain { get; set; }

    /// <summary>
    /// ByClientId-ParameterSet: Filter nach ClientId (AppId) des Service Principals.
    /// Optional kombinierbar mit TenantId/Tenant-Domäne und ScopeKind.
    /// </summary>
    [Parameter(Mandatory = true, ParameterSetName = "ByClientId")]
    public Guid ClientId { get; set; }

    /// <summary>
    /// ByDisplayName-ParameterSet: Filter nach DisplayName-Pattern (z. B. "MyApp" oder "*Reader*").
    /// Optional kombinierbar mit TenantId/Tenant-Domäne und ScopeKind.
    /// </summary>
    [Parameter(Mandatory = true, ParameterSetName = "ByDisplayName")]
    [ValidateNotNullOrEmpty]
    public string DisplayName { get; set; } = null!;

    /// <summary>
    /// Optionaler ScopeKind-Filter: Default, Graph, Arm, KeyVault oder Storage.
    /// In mehreren ParameterSets erlaubt, um die Treffermenge weiter einzugrenzen.
    /// </summary>
    [Parameter(Mandatory = false, ParameterSetName = "ByTenant")]
    [Parameter(Mandatory = false, ParameterSetName = "ByClientId")]
    [Parameter(Mandatory = false, ParameterSetName = "ByDisplayName")]
    [Parameter(Mandatory = true,  ParameterSetName = "ByScopeKind")]
    public ApiResourceScope ScopeKind { get; set; }

    /// <summary>
    /// Optionaler TenantId-Filter in Sets, in denen TenantId nicht das primäre Kriterium ist,
    /// z. B. bei ByClientId oder ByDisplayName/ByScopeKind.
    /// </summary>
    [Parameter(Mandatory = false, ParameterSetName = "ByClientId")]
    [Parameter(Mandatory = false, ParameterSetName = "ByDisplayName")]
    [Parameter(Mandatory = false, ParameterSetName = "ByScopeKind")]
    public Guid? TenantIdFilter { get; set; }

    /// <summary>
    /// Wird aufgerufen, wenn die Pipeline/der Nutzer das Cmdlet abbricht.
    /// </summary>
    protected override void StopProcessing()
        => _cts.Cancel();

    /// <summary>
    /// Ruft die Daten über den IdentityService ab und wendet die
    /// je nach ParameterSet passenden Filter an.
    /// </summary>
    protected override void ProcessRecord()
    {
        // 1) Prüfen, ob StorageTableConfig überhaupt konfiguriert ist.
        if (Engine.Options.StorageTableConfig is null)
        {
            throw new InvalidOperationException(
                "The AzureApiEngine has no StorageTableConfig configured. " +
                "Service principal information from a Storage Table is not available. " +
                "Create the engine with -StorageTableConfig to enable this feature.");
        }

        var identityService = Engine.CreateIdentityService();

        // 2) Abhängig vom ParameterSet initiale Eintragsmenge bestimmen.
        IReadOnlyList<ServicePrincipalInfo> infos;

        switch (ParameterSetName)
        {
            case "ByTenant":
                infos = GetInfosByTenant(identityService);
                break;

            case "ByClientId":
                infos = GetInfosByClientId(identityService);
                break;

            case "ByDisplayName":
                infos = GetInfosByDisplayName(identityService);
                break;

            case "ByScopeKind":
                infos = GetInfosByScopeKind(identityService);
                break;

            default:
                infos = identityService.GetAllServicePrincipalsAsync(_cts.Token)
                    .GetAwaiter().GetResult();
                break;
        }

        if (infos.Count == 0)
        {
            if (ParameterSetName == "All")
            {
                WriteVerbose("ServicePrincipalCatalog: no entries loaded from the Storage Table.");
            }
            else
            {
                WriteVerbose($"ServicePrincipalCatalog: no entries found for filter set [{ParameterSetName}].");
            }

            return;
        }

        // 3) Ergebnisse ausgeben
        foreach (var info in infos)
        {
            WriteObject(info);
        }
    }

    /// <summary>
    /// Ermittelt die Einträge für das ParameterSet "ByTenant"
    /// über den IdentityService.
    /// </summary>
    private IReadOnlyList<ServicePrincipalInfo> GetInfosByTenant(IAzureApiIdentityService identityService)
    {
        var hasTenantId = TenantId != Guid.Empty;
        var hasDomain   = !string.IsNullOrWhiteSpace(TenantDomain);

        if (!hasTenantId && !hasDomain)
        {
            throw new PSArgumentException(
                "For ParameterSet 'ByTenant', at least one of -TenantId or -TenantDomain must be specified.");
        }

        if (hasTenantId)
        {
            var tenantStr = TenantId.ToString("D");
            return identityService.GetServicePrincipalsForTenantAsync(tenantStr, _cts.Token)
                .GetAwaiter().GetResult();
        }

        return identityService.GetServicePrincipalsForTenantAsync(TenantDomain!, _cts.Token)
            .GetAwaiter().GetResult();
    }

    /// <summary>
    /// Ermittelt die Einträge für das ParameterSet "ByClientId"
    /// über den IdentityService und wendet zusätzliche Filter
    /// (TenantIdFilter, TenantDomain, ScopeKind) als UND an.
    /// </summary>
    private IReadOnlyList<ServicePrincipalInfo> GetInfosByClientId(IAzureApiIdentityService identityService)
    {
        var baseInfos = identityService.GetServicePrincipalsByClientIdAsync(ClientId, _cts.Token)
            .GetAwaiter().GetResult();

        return ApplyAdditionalFilters(baseInfos);
    }

    /// <summary>
    /// Ermittelt die Einträge für das ParameterSet "ByDisplayName"
    /// über die "smart" DisplayName-Logik im IdentityService und
    /// wendet zusätzliche Filter (TenantIdFilter, TenantDomain, ScopeKind) an.
    /// </summary>
    private IReadOnlyList<ServicePrincipalInfo> GetInfosByDisplayName(IAzureApiIdentityService identityService)
    {
        ApiResourceScope? scopeFilter = null;
        if (ScopeKind != default)
            scopeFilter = ScopeKind;

        var infos = identityService.GetServicePrincipalsByDisplayNameSmartAsync(
                displayName: DisplayName,
                tenantIdFilter: TenantIdFilter,
                tenantDomain: TenantDomain,
                scopeKindFilter: scopeFilter,
                ct: _cts.Token)
            .GetAwaiter().GetResult();

        return infos;
    }

    /// <summary>
    /// Ermittelt die Einträge für das ParameterSet "ByScopeKind"
    /// über den IdentityService und wendet zusätzliche Filter
    /// (TenantIdFilter, TenantDomain) an.
    /// </summary>
    private IReadOnlyList<ServicePrincipalInfo> GetInfosByScopeKind(IAzureApiIdentityService identityService)
    {
        var baseInfos = identityService.GetServicePrincipalsByScopeKindAsync(ScopeKind, _cts.Token)
            .GetAwaiter().GetResult();

        return ApplyAdditionalFilters(baseInfos);
    }

    /// <summary>
    /// Wendet zusätzliche Filter (TenantIdFilter, TenantDomain, ScopeKind)
    /// auf eine Menge von ServicePrincipalInfo an. Alle gesetzten Filter
    /// werden als logisches UND interpretiert.
    /// </summary>
    private IReadOnlyList<ServicePrincipalInfo> ApplyAdditionalFilters(IReadOnlyList<ServicePrincipalInfo> infos)
    {
        if (infos.Count == 0)
            return infos;

        var result = new List<ServicePrincipalInfo>(infos.Count);

        foreach (var info in infos)
        {
            if (TenantIdFilter.HasValue && info.TenantId != TenantIdFilter.Value)
                continue;

            if (!string.IsNullOrWhiteSpace(TenantDomain) &&
                !TenantDomainHelper.DomainMatches(info, TenantDomain!))
                continue;

            if (IsScopeFilterRelevantForCurrentSet() &&
                ScopeKind != default &&
                info.ScopeKind != ScopeKind)
                continue;

            result.Add(info);
        }

        if (result.Count == 0)
        {
            WriteVerbose($"ServicePrincipalCatalog: no entries remain after applying additional filters for [{ParameterSetName}].");
        }

        return result;
    }

    /// <summary>
    /// Prüft, ob der ScopeKind-Filter in dem aktuellen ParameterSet überhaupt
    /// relevant ist. Für "All" z. B. ist er nicht gesetzt, in "ByScopeKind" dagegen
    /// Teil des Hauptfilters.
    /// </summary>
    private bool IsScopeFilterRelevantForCurrentSet()
    {
        return ParameterSetName switch
        {
            "ByTenant"      => ScopeKind != default,
            "ByClientId"    => ScopeKind != default,
            "ByDisplayName" => ScopeKind != default,
            "ByScopeKind"   => false, // bereits im initialen Filter enthalten
            _               => false
        };
    }

    /// <summary>
    /// Wird am Ende der Pipeline aufgerufen; gibt den internen CTS frei.
    /// </summary>
    protected override void EndProcessing()
        => _cts.Dispose();
}