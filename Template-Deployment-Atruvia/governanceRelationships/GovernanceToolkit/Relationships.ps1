#Requires -Version 7.6

<#
.SYNOPSIS
    Governance-Beziehungen, Einladungen, Requests, Abgleichlogik, Annahme, Prüfung und Gesamtablauf-Orchestrierung.

.DESCRIPTION
    Dieses Modul enthält die fachliche Kernlogik für das Lesen und Herstellen von Entra ID Tenant Governance
    Relationships zwischen Master001 (Governing Tenant) und Member-Tenants (Governed Tenants) über Microsoft Graph. Es
    umfasst die Abfrage von Beziehungen und Einladungen, das Senden und Bestätigen von Onboarding-Einladungen, die
    Berechnung des Soll-Ist-Abgleichs (Get-ReconciliationPlan), das Anlegen von Governance Requests (beta mit
    governancePolicyTemplate@odata.bind), die Annahme im Member, die Propagationsprüfung in Master001 sowie die Steuerung
    von Einzel- und Stapelläufen.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Beziehungen, Verwaltungsfilter und Onboarding-Einladungen
# ---------------------------------------------------------------------------

function Get-GovernanceRelationship {
    <#
    .SYNOPSIS
    Liest alle Governance-Beziehungen eines bestimmten Member-Tenants aus Master001 über Microsoft Graph v1.0.

    .DESCRIPTION
    Diese rein lesende Abfragefunktion ruft innerhalb der Master001-Sitzung GET
    /v1.0/directory/tenantGovernance/governanceRelationships gefiltert nach governedTenantId auf, prüft Mandanten-IDs
    clientseitig nach, registriert im policySnapshot enthaltene Rollen-IDs für spätere GDAP-Prüfungen und gibt die
    gefundenen Beziehungsobjekte unverändert zurück. Sie wird in Get-GovernanceRelationship.ps1 (Menüpunkt [4]), beim
    Abgleich, bei der Propagationsprüfung und vor/nach Beendigungen genutzt und verändert keinen Tenant-Zustand.

    .PARAMETER GovernedTenantId
    Die Tenant-GUID des gesuchten Member-Tenants.

    .PARAMETER GoverningTenantId
    Optionale Tenant-GUID von Master001 zur zusätzlichen clientseitigen Eingrenzung.

    .OUTPUTS
    PSCustomObject-Elemente der gefundenen Governance-Beziehungen aus Microsoft Graph; Aufruf immer mit @(...).

    .NOTES
    Erfordert eine aktive Master001-Sitzung mit TenantGovernance-Relationship.Read.All.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $GovernedTenantId,

        [string] $GoverningTenantId = ''
    )

    Assert-SessionKind -Kind Master -Operation 'Get-GovernanceRelationship'

    # Übergebene Tenant-GUIDs vor dem Zusammensetzen des OData-Filters validieren.
    foreach ($tenantId in @($GovernedTenantId, $GoverningTenantId)) {
        if ($tenantId -and $tenantId -notmatch $script:GuidPattern) {
            throw "Ungültige Tenant-ID: $tenantId"
        }
    }

    # Beziehungen serverseitig nach governedTenantId abfragen, clientseitig verifizieren und Snapshot-Rollen registrieren.
    $filter = "governedTenantId eq '$GovernedTenantId'"
    $uri = '{0}?$filter={1}' -f $script:RelationshipsEndpoint, [uri]::EscapeDataString($filter)

    foreach ($relationship in @(Get-GraphCollection -Uri $uri)) {
        $governed = [string] (Get-SafeProperty -InputObject $relationship -Name 'governedTenantId')
        $governing = [string] (Get-SafeProperty -InputObject $relationship -Name 'governingTenantId')

        if ($governed -ne $GovernedTenantId) {
            continue
        }

        if ($GoverningTenantId -and $governing -ne $GoverningTenantId) {
            continue
        }

        Register-SnapshotRoleId -Snapshot (Get-SafeProperty -InputObject $relationship -Name 'policySnapshot')

        $relationship
    }
}

function Get-AllGovernanceRelationship {
    <#
    .SYNOPSIS
    Liest sämtliche Governance-Beziehungen aller Member-Tenants aus Master001 über Microsoft Graph v1.0.

    .DESCRIPTION
    Diese rein lesende Discovery-Funktion bedient Get-GovernanceRelationship.ps1 ohne Member-Filter (Menüpunkt [3]). Sie
    ruft innerhalb der aktiven Master001-Sitzung GET /v1.0/directory/tenantGovernance/governanceRelationships über alle
    Seiten auf, grenzt bei angegebenem -GoverningTenantId auf Beziehungen ein, in denen Master001 Governing Tenant ist,
    registriert Rollen-IDs aus den Snapshots und gibt die Original-Graph-Objekte zurück. Der Tenant-Zustand bleibt
    unverändert.

    .PARAMETER GoverningTenantId
    Optionale Tenant-GUID von Master001 zur Eingrenzung auf ausgehende Governance-Beziehungen dieses Masters.

    .OUTPUTS
    PSCustomObject-Elemente der gelesenen Governance-Beziehungen im unveränderten Graph-Schema; Aufruf immer mit @(...).

    .NOTES
    Erfordert eine aktive Master001-Sitzung mit TenantGovernance-Relationship.Read.All.
    #>
    param(
        [string] $GoverningTenantId = ''
    )

    Assert-SessionKind -Kind Master -Operation 'Get-AllGovernanceRelationship'

    if ($GoverningTenantId -and $GoverningTenantId -notmatch $script:GuidPattern) {
        throw "Ungültige Tenant-ID: $GoverningTenantId"
    }

    # Vollständige Beziehungsliste aus Master001 seitenweise einlesen und Rollen-IDs für GDAP merken.
    foreach ($relationship in @(Get-GraphCollection -Uri $script:RelationshipsEndpoint)) {
        $governing = [string] (Get-SafeProperty -InputObject $relationship -Name 'governingTenantId')

        if ($GoverningTenantId -and $governing -ne $GoverningTenantId) {
            continue
        }

        Register-SnapshotRoleId -Snapshot (Get-SafeProperty -InputObject $relationship -Name 'policySnapshot')

        $relationship
    }
}

function Get-GovernanceMasterRelationshipInventory {
    <#
    .SYNOPSIS
    Liefert den vollständigen Master001-Beziehungsbestand genau einmal je Toolkit-Sitzung aus dem Sitzungszwischenspeicher.

    .DESCRIPTION
    Diese rein lesende Funktion ist die einzige Quelle für den vollständigen Beziehungsbestand, den die rein lesende
    Zielauswahl der sichtbaren Option [2] für den autoritativen Onboarding-Zustand benötigt. Beim ersten Aufruf liest sie
    über die bestehende Master001-Sitzung und den bestehenden Graph-Wrapper Get-AllGovernanceRelationship alle
    Governance-Beziehungen paginiert; jeder weitere Aufruf derselben Toolkit-Sitzung liefert denselben Bestand aus dem
    Zwischenspeicher. Dadurch entsteht höchstens eine zusätzliche Graph-Leseoperation je Sitzung, und die Zielauswahl
    benötigt weder eine Member-Anmeldung noch eine PIM-Aktivierung noch einen neuen Berechtigungsumfang. Es werden keine
    Tokens und keine Anmeldedaten gespeichert.

    .PARAMETER SessionContext
    Der persistente Toolkit-Kontext aus Get-GovernanceToolkitSessionContext mit der aktiven Master001-Sitzung.

    .PARAMETER Refresh
    Erzwingt eine erneute Graph-Leseoperation. Ohne diesen Schalter bleibt der einmal gelesene Bestand maßgeblich.

    .OUTPUTS
    System.Object[]. Die unveränderten Graph-Beziehungsobjekte; Aufruf immer mit @(...).

    .NOTES
    Der Zwischenspeicher hängt am Sitzungskontext und lebt damit genau so lange wie die Toolkit-Sitzung. Fehlt die
    Master001-Sitzung, wird nichts gelesen und eine leere Sammlung zurückgegeben; es wird kein Zustand erfunden.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $SessionContext,

        [switch] $Refresh
    )

    $masterSession = Get-SafeProperty -InputObject $SessionContext -Name 'MasterSession'

    if ($null -eq $masterSession) {
        return @()
    }

    $cacheProperty = $SessionContext.PSObject.Properties['MasterRelationshipInventory']

    if (-not $Refresh -and $null -ne $cacheProperty -and $null -ne $cacheProperty.Value) {
        return @($cacheProperty.Value)
    }

    $inventory = @(
        Use-GovernanceSession -Session $masterSession -ScriptBlock {
            Get-AllGovernanceRelationship -GoverningTenantId $masterSession.TenantId
        }
    )

    if ($null -eq $cacheProperty) {
        $SessionContext | Add-Member -MemberType NoteProperty -Name 'MasterRelationshipInventory' -Value $inventory
    }
    else {
        $cacheProperty.Value = $inventory
    }

    return $inventory
}

function New-GovernanceMasterInventory {
    <#
    .SYNOPSIS
    Erzeugt das gemeinsame vollständige Live-Inventar aus Master001 für Templates, Beziehungen und Konfiguration.

    .DESCRIPTION
    Diese read-only Kernfunktion liest die vollständigen Policy Templates und Governance Relationships jeweils genau einmal
    paginiert (mit Wiederholungsschutz für den nextLink), dedupliziert Seiten über die ID und bildet case-insensitive Indizes
    für Template-ID, Relationship-ID und governedTenantId. Es werden nur Beziehungen übernommen, in denen Master001
    Governing Tenant ist. Die Konfiguration klassifiziert ausschließlich: unkonfigurierte Tenants bleiben sichtbar und kein
    Objekt wird aus dem Beziehungsbestand entfernt. Fehlende Tenant-IDs konfigurierter Member werden über den
    Sitzungs-Cache höchstens einmal je FQDN aufgelöst; ein nicht auflösbarer FQDN bleibt als Diagnose erhalten und bricht die
    Inventarisierung nicht ab. Ein Member in mehreren Gruppen, widersprüchliche Tenant-IDs oder eine Tenant-ID unter zwei
    FQDNs werden als mehrdeutig gemeldet und nie einer Gruppe zugeordnet.

    .PARAMETER MasterSession
    Die aktive Master001-Sitzung.

    .PARAMETER ConfigurationPath
    Pfad oder Verzeichnis der governanceRelationships.json. Ohne Angabe gilt jeder Tenant als nicht konfiguriert.

    .PARAMETER GoverningTenantFqdn
    Erwarteter Master001-FQDN zur Prüfung der Konfigurationszugehörigkeit.

    .PARAMETER ResolveOnlyFqdn
    Beschränkt die Tenant-ID-Auflösung auf diese konfigurierten FQDNs, etwa bei der Ansicht eines einzelnen Members.

    .PARAMETER PrefetchedRelationship
    Optionale bereits vollständig gelesene Rohbeziehungen.

    .PARAMETER PrefetchedTemplate
    Optionale bereits vollständig gelesene rohe Policy Templates.

    .OUTPUTS
    PSCustomObject mit MasterTenantId, Templates, Relationships, TemplateById, RelationshipById,
    RelationshipsByGovernedTenantId, ConfiguredMembers, ConfiguredMemberByTenantId, ConfiguredMemberByFqdn,
    AmbiguousMemberByTenantId, TemplateInventoryComplete, TemplateInventoryIssue, RelationshipInventoryComplete,
    RelationshipInventoryIssue, UnresolvedMembers, AmbiguousConfigurations, TemplateStateCounts und CapturedAt.

    .NOTES
    Es werden keine Domänen unkonfigurierter Tenants aufgelöst und keine CrossTenantInformation-Scopes verwendet. Ein
    unvollständiges Template-Inventar darf keine Orphan-Entscheidung begründen.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MasterSession,

        [string] $ConfigurationPath = '',

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $GoverningTenantFqdn,

        [AllowEmptyCollection()]
        [string[]] $ResolveOnlyFqdn = @(),

        [AllowNull()]
        [object[]] $PrefetchedRelationship,

        [AllowNull()]
        [object[]] $PrefetchedTemplate
    )

    $comparer = [System.StringComparer]::OrdinalIgnoreCase
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $masterTenantId = ([string] (Get-SafeProperty -InputObject $MasterSession -Name 'TenantId')).ToLowerInvariant()

    # Beide Listen werden vollständig und genau einmal gelesen; die Konfiguration verändert sie nicht.
    $templateInventory = if ($PSBoundParameters.ContainsKey('PrefetchedTemplate')) {
        Get-GovernanceTemplateInventory -Template $PrefetchedTemplate
    }
    else {
        Get-GovernanceTemplateInventory
    }
    $relationshipRead = if ($PSBoundParameters.ContainsKey('PrefetchedRelationship')) {
        [pscustomobject]@{
            Items    = @($PrefetchedRelationship)
            Complete = $true
            Error    = ''
        }
    }
    else {
        Get-GovernanceCompleteGraphCollection -Uri $script:RelationshipsEndpoint
    }

    $relationships = [System.Collections.Generic.List[object]]::new()
    $relationshipById = [System.Collections.Generic.Dictionary[string, object]]::new($comparer)
    $relationshipsByTenant = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new($comparer)
    $foreignGoverningCount = 0

    foreach ($relationship in @($relationshipRead.Items)) {
        if ($null -eq $relationship) {
            continue
        }

        $governingId = [string] (Get-SafeProperty -InputObject $relationship -Name 'governingTenantId')

        if (-not [string]::IsNullOrWhiteSpace($masterTenantId) -and -not [string]::Equals($governingId, $masterTenantId, $comparison)) {
            $foreignGoverningCount++
            continue
        }

        $relationshipId = [string] (Get-SafeProperty -InputObject $relationship -Name 'id')
        $governedTenantId = ([string] (Get-SafeProperty -InputObject $relationship -Name 'governedTenantId')).ToLowerInvariant()

        if (-not [string]::IsNullOrWhiteSpace($relationshipId) -and -not $relationshipById.ContainsKey($relationshipId)) {
            $relationshipById[$relationshipId] = $relationship
        }

        $relationships.Add($relationship)
        Register-SnapshotRoleId -Snapshot (Get-SafeProperty -InputObject $relationship -Name 'policySnapshot')

        if (-not $relationshipsByTenant.ContainsKey($governedTenantId)) {
            $relationshipsByTenant[$governedTenantId] = [System.Collections.Generic.List[object]]::new()
        }

        $relationshipsByTenant[$governedTenantId].Add($relationship)
    }

    # Konfigurierte Member strikt laden und fehlende Tenant-IDs über den Sitzungs-Cache auflösen.
    if ([string]::IsNullOrWhiteSpace($ConfigurationPath)) {
        $configured = [pscustomobject]@{
            Members                   = @()
            AmbiguousMembers          = @()
            UnresolvedMembers         = @()
            MemberByTenantId          = [System.Collections.Generic.Dictionary[string, object]]::new($comparer)
            AmbiguousMemberByTenantId = [System.Collections.Generic.Dictionary[string, object]]::new($comparer)
        }
    }
    else {
        $configuredParameters = @{
            ConfigurationPath   = $ConfigurationPath
            GoverningTenantFqdn = $GoverningTenantFqdn
            ResolveTenantId     = $true
            ResolveOnlyFqdn     = $ResolveOnlyFqdn
        }
        $configured = Get-GovernanceStrictConfiguredMember @configuredParameters
    }

    $configuredByFqdn = [System.Collections.Generic.Dictionary[string, object]]::new($comparer)

    foreach ($member in @($configured.Members)) {
        $configuredByFqdn[[string] $member.MemberTenantFqdn] = $member
    }

    $relationshipIssue = [System.Collections.Generic.List[string]]::new()

    if (-not [bool] $relationshipRead.Complete) {
        $relationshipIssue.Add("Das Beziehungsinventar ist unvollständig: $([string] $relationshipRead.Error)")
    }

    return [pscustomobject]@{
        MasterTenantId                    = $masterTenantId
        Templates                         = [object[]] $templateInventory.Templates
        TemplateById                      = $templateInventory.TemplateById
        TemplateStateCounts               = $templateInventory.StateCounts
        TemplateInventoryComplete         = [bool] $templateInventory.TemplateInventoryComplete
        TemplateInventoryIssue            = [string] $templateInventory.TemplateInventoryIssue
        Relationships                     = $relationships.ToArray()
        RelationshipById                  = $relationshipById
        RelationshipsByGovernedTenantId   = $relationshipsByTenant
        RelationshipInventoryComplete     = $relationshipIssue.Count -eq 0
        RelationshipInventoryIssue        = $relationshipIssue.ToArray() -join ' '
        ForeignGoverningRelationshipCount = $foreignGoverningCount
        ConfiguredMembers                 = [object[]] $configured.Members
        ConfiguredMemberByTenantId        = $configured.MemberByTenantId
        ConfiguredMemberByFqdn            = $configuredByFqdn
        AmbiguousMemberByTenantId         = $configured.AmbiguousMemberByTenantId
        UnresolvedMembers                 = [object[]] $configured.UnresolvedMembers
        AmbiguousConfigurations           = [object[]] $configured.AmbiguousMembers
        CapturedAt                        = [DateTime]::UtcNow
    }
}

function Select-GovernanceRelationshipByStatus {
    <#
    .SYNOPSIS
    Filtert bereits vollständig gelesene Governance-Beziehungen anhand des vom Operator gewählten Statusfilters.

    .DESCRIPTION
    Diese rein lesende Auswahllogik wird ausschließlich von der Discovery-Operation Get-GovernanceRelationship.ps1
    verwendet. Microsoft-Graph-Beziehungen im Repository tragen die Statuswerte active und terminated. Pending ist ein
    Status von Governance Relationship Requests und wird hier bewusst nicht auf Governance Relationships übertragen.
    Active bildet active ab, Terminated terminated; All gibt jedes unveränderte Graph-Beziehungsobjekt einschließlich
    historischer Beziehungen zurück. Sie ruft kein Graph auf, verändert keine Objekte und wird nach der bestehenden
    paginierten Member- oder Gesamtabfrage angewendet.

    .PARAMETER Relationship
    Bereits aus Microsoft Graph gelesene Governance-Beziehungsobjekte.

    .PARAMETER RelationshipStatus
    Gewählte Operatoransicht: Active, Terminated oder All.

    .OUTPUTS
    System.Object. Die unveränderten Beziehungsobjekte, deren vorhandene status-Eigenschaft zur Auswahl passt.

    .NOTES
    Statusfilterung bleibt lokal, weil die bestehende Implementierung keinen verlässlich unterstützten Status-OData-
    Filter nachgewiesen hat. Die vorhandene serverseitige governedTenantId-Filterung und Pagination bleiben erhalten.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Relationship = @(),

        [Parameter(Mandatory)]
        [ValidateSet('Active', 'Terminated', 'All')]
        [string] $RelationshipStatus
    )

    if ($RelationshipStatus -eq 'All') {
        foreach ($item in @($Relationship)) {
            if ($null -ne $item) {
                $item
            }
        }

        return
    }

    $acceptedStatuses = switch ($RelationshipStatus) {
        'Active' { @('active') }
        'Terminated' { @('terminated') }
    }
    $comparison = [System.StringComparison]::OrdinalIgnoreCase

    # Nur vorhandene status-Werte vergleichen; das Graph-Objekt selbst wird nicht ergänzt oder verändert.
    foreach ($item in @($Relationship)) {
        if ($null -eq $item) {
            continue
        }

        $status = [string] (Get-SafeProperty -InputObject $item -Name 'status')

        foreach ($accepted in $acceptedStatuses) {
            if ([string]::Equals($status, $accepted, $comparison)) {
                $item
                break
            }
        }
    }
}

function ConvertTo-GovernanceRelationshipInventoryObject {
    <#
    .SYNOPSIS
    Erzeugt aus einer Graph-Beziehung ein stabiles Inventarobjekt, ohne den Originaldatensatz zu verwerfen.

    .DESCRIPTION
    Diese reine Konvertierungsfunktion ergänzt für die sichtbar aktivierte Discovery-Operation [3] stabile
    Automationsfelder für Member-, Template-, Status- und Snapshotdaten. Das unveränderte Graph-Objekt bleibt über
    OriginalObject zugänglich, sodass unbekannte oder zukünftige Eigenschaften nicht verloren gehen. Der konfigurierte
    MemberName hat Vorrang vor dem von Graph gelieferten governedTenantName. Ohne Member-Objekt gilt der Tenant als nicht
    konfiguriert; ein Member mit ConfigurationResolved = $false gilt als mehrdeutig. Sie führt keinen Graph-Aufruf aus,
    klassifiziert keine Beziehungen als Current/Missing/Stale/Orphan/Empty und verändert den Rohdatensatz nicht.

    .PARAMETER Relationship
    Das rohe Governance-Relationship-Objekt aus Microsoft Graph.

    .PARAMETER Member
    Optionales konfiguriertes Member-Metadatenobjekt mit FQDN, Anzeigename, Tenant-ID und Order.

    .PARAMETER TemplateDisplayName
    Bereits aus einer gemeinsamen Policy-Template-Abfrage aufgebaute ID-zu-Anzeigename-Zuordnung.

    .PARAMETER TemplateEntry
    Optionaler klassifizierter Template-Inventareintrag für TemplateManagementState, TemplateExists und die
    Systembeziehungserkennung.

    .OUTPUTS
    PSCustomObject mit RelationshipId, Status, DisplayName, GovernedTenantId, GovernedTenantName, MemberName,
    MemberTenantFqdn, PolicyTemplateId, PolicyTemplateDisplayName, PolicyTemplateVersion, CreatedDateTime,
    RelationshipType, CreatedType, DelegatedRoleSnapshot, ApplicationSnapshot, MemberConfigurationState,
    TemplateManagementState, TemplateExists, IsSystemRelationship und OriginalObject.

    .NOTES
    Die historisch direkte Roh-Objekt-Ausgabe bleibt verfügbar; diese Funktion wird nur vom finalen Inventarvertrag genutzt.
    TemplateExists = $false ist nur belastbar, solange das Template-Inventar vollständig war.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Relationship,

        [AllowNull()]
        [object] $Member,

        [hashtable] $TemplateDisplayName = @{},

        [AllowNull()]
        [object] $TemplateEntry
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $snapshot = Get-SafeProperty -InputObject $Relationship -Name 'policySnapshot'
    $policyId = [string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId')
    $rawVersion = Get-SafeProperty -InputObject $snapshot -Name 'version'
    $status = [string] (Get-SafeProperty -InputObject $Relationship -Name 'status')
    $governedTenantId = [string] (Get-SafeProperty -InputObject $Relationship -Name 'governedTenantId')
    $governedTenantName = [string] (Get-SafeProperty -InputObject $Relationship -Name 'governedTenantName')
    $configuredName = ''
    $memberFqdn = ''
    $memberOrder = 0

    if ($null -ne $Member) {
        $configuredName = [string] (Get-SafeProperty -InputObject $Member -Name 'MemberName')
        $memberFqdn = [string] (
            Get-SafeProperty -InputObject $Member -Name 'MemberTenantFqdn' -Default (
                Get-SafeProperty -InputObject $Member -Name 'TenantPrimaryDomain'
            )
        )
        $memberOrder = [int] (Get-SafeProperty -InputObject $Member -Name 'Order' -Default 0)
    }

    # D12: Der konfigurierte MemberName hat Vorrang vor dem von Graph gelieferten governedTenantName.
    $hasFriendlyName = -not [string]::IsNullOrWhiteSpace($configuredName) -and
        -not [string]::Equals($configuredName, $memberFqdn, $comparison)
    $memberName = if ($hasFriendlyName) {
        $configuredName
    }
    elseif (-not [string]::IsNullOrWhiteSpace($governedTenantName)) {
        $governedTenantName
    }
    elseif (-not [string]::IsNullOrWhiteSpace($memberFqdn)) {
        $memberFqdn
    }
    else {
        $governedTenantId
    }
    $templateName = ''

    foreach ($snapshotNameProperty in @('templateDisplayName', 'policyDisplayName', 'displayName')) {
        $candidateTemplateName = [string] (Get-SafeProperty -InputObject $snapshot -Name $snapshotNameProperty)

        if (-not [string]::IsNullOrWhiteSpace($candidateTemplateName)) {
            $templateName = $candidateTemplateName
            break
        }
    }

    if ([string]::IsNullOrWhiteSpace($templateName) -and $TemplateDisplayName.ContainsKey($policyId)) {
        $templateName = [string] $TemplateDisplayName[$policyId]
    }

    if ([string]::IsNullOrWhiteSpace($templateName)) {
        $templateName = if ([string]::Equals($status, 'terminated', $comparison)) { 'Nicht mehr vorhanden' } else { 'Nicht verfügbar' }
    }

    $createdType = [string] (Get-SafeProperty -InputObject $Relationship -Name 'createdType')
    $relationshipType = [string] (
        Get-SafeProperty -InputObject $Relationship -Name 'relationshipType' -Default (
            Get-SafeProperty -InputObject $Relationship -Name 'createdType' -Default (
                Get-SafeProperty -InputObject $Relationship -Name 'type'
            )
        )
    )
    $createdValue = Get-SafeProperty -InputObject $Relationship -Name 'creationDateTime' -Default (
        Get-SafeProperty -InputObject $Relationship -Name 'createdDateTime'
    )
    $configurationState = if ($null -eq $Member) {
        'Nicht konfiguriert'
    }
    elseif (-not [bool] (Get-SafeProperty -InputObject $Member -Name 'ConfigurationResolved' -Default $true)) {
        'Mehrdeutig'
    }
    else {
        'Konfiguriert'
    }
    $templateState = if ($null -ne $TemplateEntry) {
        [string] (Get-SafeProperty -InputObject $TemplateEntry -Name 'TemplateManagementState')
    }
    else {
        $null
    }
    $isSystemRelationship = [string]::Equals($policyId, $script:DefaultTemplateId, $comparison) -or
        [string]::Equals($createdType, 'addOnTenant', $comparison) -or
        [string]::Equals($templateState, 'DefaultTemplate', $comparison)

    return [pscustomobject]@{
        RelationshipId            = [string] (Get-SafeProperty -InputObject $Relationship -Name 'id')
        Status                    = $status
        DisplayName               = $templateName
        GoverningTenantId         = [string] (Get-SafeProperty -InputObject $Relationship -Name 'governingTenantId')
        GovernedTenantId          = $governedTenantId
        GovernedTenantName        = if ([string]::IsNullOrWhiteSpace($governedTenantName)) { $memberName } else { $governedTenantName }
        MemberName                = $memberName
        MemberTenantFqdn          = $memberFqdn
        MemberOrder               = $memberOrder
        PolicyTemplateId          = $policyId
        PolicyTemplateDisplayName = $templateName
        PolicyTemplateVersion     = ConvertTo-TemplateVersionNumber -Value $rawVersion
        CreatedDateTime           = ConvertTo-UtcDateTime -Value $createdValue
        RelationshipType          = $relationshipType
        CreatedType               = $createdType
        DelegatedRoleSnapshot     = [object[]] @(Get-SafeArray -InputObject $snapshot -Name 'delegatedAdministrationRoleAssignments')
        ApplicationSnapshot       = [object[]] @(Get-SafeArray -InputObject $snapshot -Name 'multiTenantApplicationsToProvision')
        MemberConfigurationState  = $configurationState
        TemplateManagementState   = $templateState
        TemplateExists            = $null -ne $TemplateEntry
        IsSystemRelationship      = [bool] $isSystemRelationship
        OriginalObject            = $Relationship
    }
}

function Test-ManagedRelationship {
    <#
    .SYNOPSIS
    Prüft, ob eine Governance-Beziehung aktiv ist und zu den fachlich verwalteten Beziehungen zählt.

    .DESCRIPTION
    Diese reine Filterfunktion grenzt beim Soll-Ist-Abgleich (Get-ReconciliationPlan, Find-ActiveRelationship,
    Test-TerminationEligible) aktive Template-Beziehungen von automatisch erzeugten Beziehungen (createdType
    addOnTenant), vom Systemtemplate default und von nicht-aktiven Beziehungen ab. Sie arbeitet rein im Arbeitsspeicher
    ohne Microsoft-Graph-Aufruf und verändert keinen Zustand.

    .PARAMETER Relationship
    Das zu bewertende Beziehungsobjekt aus Microsoft Graph.

    .OUTPUTS
    System.Boolean. $true bei status active, createdType ungleich addOnTenant und policyId ungleich default, sonst $false.

    .NOTES
    Die Modusbestimmung in Get-MemberPlan (onboarding vs. reconciliation) prüft bewusst jede aktive Beziehung unabhängig von diesem Filter.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Relationship
    )

    $status = [string] (Get-SafeProperty -InputObject $Relationship -Name 'status')
    $createdType = [string] (Get-SafeProperty -InputObject $Relationship -Name 'createdType')
    $snapshot = Get-SafeProperty -InputObject $Relationship -Name 'policySnapshot'
    $policyId = [string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId')

    return ($status -eq 'active') -and ($createdType -ne 'addOnTenant') -and ($policyId -ne 'default')
}

function Assert-InvitationsEnabled {
    <#
    .SYNOPSIS
    Prüft in Master001 über Microsoft Graph, dass der Empfang von Governance-Einladungen aktiviert ist.

    .DESCRIPTION
    Diese lesende Vorprüfung wird in Initialize-MasterPhase aufgerufen, sobald mindestens ein Member im Modus onboarding
    steht. Sie ruft GET /v1.0/directory/tenantGovernance/settings in Master001 auf und prüft canReceiveInvitations. Ist
    die Einstellung deaktiviert, bricht sie vor der ersten Member-Anmeldung mit konkretem Einrichtungsbefehl ab, ohne
    die Einstellung selbst zu verändern.

    .OUTPUTS
    Kein Rückgabewert. Löst bei deaktiviertem Einladungsempfang oder Graph-Lesefehler eine Ausnahme aus.

    .NOTES
    Setzt eine aktive Master001-Sitzung und TenantGovernance-Setting.Read.All voraus.
    #>
    param()

    Assert-SessionKind -Kind Master -Operation 'Assert-InvitationsEnabled'

    # Governance-Einstellungen in Master001 lesen und Einladungsfähigkeit sicherstellen.
    try {
        $setting = Invoke-Graph -Method GET -Uri $script:SettingsEndpoint
    }
    catch {
        Register-GovernanceOperationError -ErrorRecord $_
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
        throw "Die Einstellung für Einladungen konnte im Master nicht gelesen werden: $failure"
    }

    $enabled = Get-SafeProperty -InputObject $setting -Name 'canReceiveInvitations' -Default $false

    if ($enabled -ne $true) {
        throw (
            'Im Master sind Einladungen deaktiviert (canReceiveInvitations = false), daher kann kein Member ' +
            'eine Einladung senden. Einstellung im Master aktivieren (PATCH ' +
            '/directory/tenantGovernance/settings mit canReceiveInvitations = true, Berechtigung ' +
            'TenantGovernance-Setting.ReadWrite.All) und das Skript erneut starten.'
        )
    }
}

function ConvertTo-InvitationObject {
    <#
    .SYNOPSIS
    Überführt ein rohes Governance-Einladungsobjekt aus Microsoft Graph in eine Struktur mit UTC-Zeitstempeln.

    .DESCRIPTION
    Diese Konvertierungsfunktion normiert Einladungen aus Master001- oder Member-Abfragen auf feste Eigenschaftsnamen
    samt UTC-konvertierten Erstellungs- und Ablaufzeiten. Sie arbeitet rein im Arbeitsspeicher ohne Graph-Aufruf und
    verändert keinen Tenant-Zustand.

    .PARAMETER Item
    Das rohe Einladungsobjekt aus einer Microsoft-Graph-Antwort.

    .OUTPUTS
    PSCustomObject mit Id, GoverningTenantId, GovernedTenantId, GoverningTenantName, GovernedTenantName, CreatedUtc und ExpirationUtc.

    .NOTES
    Wird von Get-GovernanceInvitation und New-GovernanceInvitation verwendet.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    return [pscustomobject]@{
        Id                  = [string] (Get-SafeProperty -InputObject $Item -Name 'id')
        GoverningTenantId   = [string] (Get-SafeProperty -InputObject $Item -Name 'governingTenantId')
        GovernedTenantId    = [string] (Get-SafeProperty -InputObject $Item -Name 'governedTenantId')
        GoverningTenantName = [string] (Get-SafeProperty -InputObject $Item -Name 'governingTenantName')
        GovernedTenantName  = [string] (Get-SafeProperty -InputObject $Item -Name 'governedTenantName')
        CreatedUtc          = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Item -Name 'createdDateTime')
        ExpirationUtc       = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Item -Name 'expirationDateTime')
    }
}

function Get-GovernanceInvitation {
    <#
    .SYNOPSIS
    Liest Governance-Einladungen zwischen einem Member-Tenant und Master001 absteigend nach Ablaufdatum sortiert.

    .DESCRIPTION
    Diese lesende Abfragefunktion ruft in einer Master001- oder Member-Sitzung GET
    /v1.0/directory/tenantGovernance/governanceInvitations gefiltert nach governedTenantId auf und prüft Master, Member
    sowie optional die Gültigkeit (-ValidOnly) clientseitig nach. Sie verändert keinen Tenant-Zustand und ermöglicht die
    Wiederverwendung bestehender gültiger Einladungen beim Onboarding sowie die Vorprüfung vor Request-Erstellungen.

    .PARAMETER GoverningTenantId
    Die Tenant-GUID von Master001.

    .PARAMETER GovernedTenantId
    Die Tenant-GUID des Member-Tenants.

    .PARAMETER ValidOnly
    Liefert ausschließlich Einladungen, deren expirationDateTime noch in der Zukunft liegt.

    .OUTPUTS
    PSCustomObject-Elemente aus ConvertTo-InvitationObject, neueste Ablaufzeit zuerst; Aufruf immer mit @(...).

    .NOTES
    Funktioniert sowohl im Master001-Kontext (Bestätigung) als auch im Member-Kontext (Vorprüfung vor dem Senden).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $GoverningTenantId,

        [Parameter(Mandatory)]
        [string] $GovernedTenantId,

        [switch] $ValidOnly
    )

    foreach ($tenantId in @($GoverningTenantId, $GovernedTenantId)) {
        if ($tenantId -notmatch $script:GuidPattern) {
            throw "Ungültige Tenant-ID: $tenantId"
        }
    }

    # Einladungen serverseitig abrufen, Mandantenpaar und optionales Ablaufdatum prüfen und absteigend sortieren.
    $filter = "governedTenantId eq '$GovernedTenantId'"
    $uri = '{0}?$filter={1}' -f $script:InvitationsEndpoint, [uri]::EscapeDataString($filter)
    $now = [DateTime]::UtcNow
    $invitations = [System.Collections.Generic.List[object]]::new()

    foreach ($item in @(Get-GraphCollection -Uri $uri)) {
        $invitation = ConvertTo-InvitationObject -Item $item

        if ($invitation.GoverningTenantId -ne $GoverningTenantId -or $invitation.GovernedTenantId -ne $GovernedTenantId) {
            continue
        }

        if ($ValidOnly -and ($null -eq $invitation.ExpirationUtc -or $invitation.ExpirationUtc -le $now)) {
            continue
        }

        $invitations.Add($invitation)
    }

    $invitations | Sort-Object -Property ExpirationUtc -Descending
}

function New-GovernanceInvitation {
    <#
    .SYNOPSIS
    Sendet im Member-Tenant eine neue Governance-Einladung an Master001 (POST governanceInvitations v1.0).

    .DESCRIPTION
    Diese zustandsändernde Onboarding-Funktion führt im Legacy-Modus Invoke-MemberPhase1 und im fokussierten Pfad
    Get-OrCreateGovernanceInvitation innerhalb der aktiven Member-Sitzung Schritt 1 des Drei-Wege-Handshakes aus, sofern
    noch keine gültige Einladung vorliegt. Sie sendet POST
    /v1.0/directory/tenantGovernance/governanceInvitations mit governingTenantId und gibt das normierte Einladungsobjekt
    zurück. Fehlt in der Antwort eine ID, bricht sie mit einer Ausnahme ab.

    .PARAMETER GoverningTenantId
    Die Tenant-GUID von Master001, an den die Einladung gerichtet wird.

    .OUTPUTS
    PSCustomObject aus ConvertTo-InvitationObject mit gültiger Id.

    .NOTES
    Eine der sechs autorisierten Schreibfunktionen über Invoke-Graph; erfordert Member-Sitzung und TenantGovernance-Invitation.ReadWrite.All.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $GoverningTenantId
    )

    Assert-SessionKind -Kind Member -Operation 'New-GovernanceInvitation'

    if ($GoverningTenantId -notmatch $script:GuidPattern) {
        throw "Ungültige Tenant-ID: $GoverningTenantId"
    }

    # Einladung im Member absenden und Vorhandensein der Einladungs-ID prüfen.
    $body = [ordered]@{ governingTenantId = $GoverningTenantId }
    $response = Invoke-Graph -Method POST -Uri $script:InvitationsEndpoint -Body $body
    $invitation = ConvertTo-InvitationObject -Item $response

    if (-not $invitation.Id) {
        throw 'Die Antwort auf die Einladung enthält keine ID.'
    }

    return $invitation
}

function Confirm-GovernanceInvitation {
    <#
    .SYNOPSIS
    Wartet in Master001 mit Backoff, bis die vom Member gesendete Governance-Einladung in Graph sichtbar und gültig ist.

    .DESCRIPTION
    Diese lesende Bestätigungsfunktion prüft innerhalb der Master001-Sitzung nach dem Senden oder Wiederverwenden einer
    Einladung im Member über Get-GovernanceInvitation -ValidOnly, ob die Einladung in Master001 repliziert wurde. Ist
    eine andere gültige Einladung desselben Members sichtbar, verwendet sie diese mit Warnung. Nach Ablauf von
    TimeoutSeconds ohne gültige Einladung liefert sie $null zurück.

    .PARAMETER MasterTenantId
    Die Tenant-GUID von Master001.

    .PARAMETER MemberTenantId
    Die Tenant-GUID des einladenden Member-Tenants.

    .PARAMETER ExpectedInvitationId
    Optionale ID der im Member erzeugten oder gefundenen Einladung.

    .PARAMETER TimeoutSeconds
    Maximale Wartezeit in Sekunden für die mandantenübergreifende Propagation.

    .OUTPUTS
    PSCustomObject der bestätigten Einladung oder $null bei Zeitüberschreitung.

    .NOTES
    Verhindert das vorzeitige Anlegen von Governance Requests vor Sichtbarkeit der Einladung in Master001.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [string] $ExpectedInvitationId = '',

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-SessionKind -Kind Master -Operation 'Confirm-GovernanceInvitation'

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $delay = 2
    $attempt = 0

    # Gültige Einladungen in Master001 mit exponentiellem Backoff bis maximal 30 Sekunden Intervall prüfen.
    while ($true) {
        $attempt++
        $parameters = @{
            GoverningTenantId = $MasterTenantId
            GovernedTenantId  = $MemberTenantId
            ValidOnly         = $true
        }
        $invitations = @(Get-GovernanceInvitation @parameters)

        if ($invitations.Count -gt 0) {
            $reported = @($invitations | Where-Object { $_.Id -eq $ExpectedInvitationId })

            if ($reported.Count -gt 0) {
                return $reported[0]
            }

            if ($ExpectedInvitationId) {
                Write-Log -Level WARN -Message (
                    "Die gemeldete Einladung $ExpectedInvitationId ist im Master nicht sichtbar; " +
                    "verwendet wird die gültige Einladung $($invitations[0].Id)."
                )
            }

            return $invitations[0]
        }

        $remaining = ($deadline - [DateTime]::UtcNow).TotalSeconds

        if ($remaining -le 0) {
            return $null
        }

        $wait = [int] [Math]::Min($delay, [Math]::Ceiling($remaining))
        Write-Log -Message (
            "Die Einladung ist im Master noch nicht sichtbar (Propagation, Versuch $attempt). " +
            "Erneuter Versuch in $wait Sekunden."
        )
        Start-Sleep -Seconds $wait
        $delay = [Math]::Min(30, $delay * 2)
    }
}

# ---------------------------------------------------------------------------
# Governance Requests, Abgleichplanung, Annahme und Propagationsprüfung
# ---------------------------------------------------------------------------

function Get-RelationshipPolicy {
    <#
    .SYNOPSIS
    Entnimmt policyId und normierte Hauptversionsnummer aus dem policySnapshot einer Governance-Beziehung.

    .DESCRIPTION
    Diese reine Hilfsfunktion liest für Vergleiche, Berichte und Beendigungsprüfungen die Template-ID (policyId) und die
    ganzzahlige Snapshot-Version einer Beziehung aus. Sie arbeitet rein im Arbeitsspeicher ohne Microsoft-Graph-Aufruf
    und verändert keine Objekte.

    .PARAMETER Relationship
    Das auszuwertende Beziehungsobjekt aus Microsoft Graph.

    .OUTPUTS
    PSCustomObject mit PolicyId (string) und Version (int oder $null).

    .NOTES
    Die Zuordnung zwischen Beziehung und Master001-Template basiert ausschließlich auf PolicyId.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Relationship
    )

    $snapshot = Get-SafeProperty -InputObject $Relationship -Name 'policySnapshot'

    return [pscustomobject]@{
        PolicyId = [string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId')
        Version  = ConvertTo-TemplateVersionNumber -Value (Get-SafeProperty -InputObject $snapshot -Name 'version')
    }
}

function Test-GovernanceRelationshipMaintenanceEligibility {
    <#
    .SYNOPSIS
    Bewertet rein lesend, ob eine bereits bestehende Governance-Beziehung für die Wartung zulässig ist.

    .DESCRIPTION
    Diese gemeinsame, reine Prüffunktion trennt die Template-Klassifikation von der Wartungszulässigkeit einer bereits
    bestehenden Beziehung. Sie verwendet ausschließlich stabile Identitäten (GoverningTenantId, GovernedTenantId,
    RelationshipId, PolicyTemplateId), die konfigurierte Member-Identität, den vollständigen Master-Template-Bestand
    sowie die vorhandenen Versions- und Sicherheitsprüfungen. Der Template-Name, ein Bnk/Atr/Rss-Präfix, die Tier-Nummer,
    das Namensmuster und der TemplateManagementState entscheiden nie über die Zulässigkeit; der TemplateManagementState
    wird ausschließlich als informative Metadaten zurückgegeben. Die Funktion entdeckt keine fehlenden Beziehungen,
    erzeugt keine Bereitstellungskandidaten, legt keine Requests an, akzeptiert keine Requests, verändert keine Beziehung
    und ruft Microsoft Graph nicht auf.

    .PARAMETER Relationship
    Die zu bewertende bestehende Beziehung aus Microsoft Graph.

    .PARAMETER GoverningTenantId
    Die erwartete Tenant-ID des Masters.

    .PARAMETER GovernedTenantId
    Die aufgelöste Tenant-ID des Members, zu dem die Beziehung gehören muss.

    .PARAMETER ConfiguredMember
    Konfiguriertes Member-Metadatenobjekt aus Get-GovernanceStrictConfiguredMember mit MemberTenantId,
    ConfigurationResolved und ConfigurationState.

    .PARAMETER TemplateInventory
    Vollständiger Master-Template-Bestand aus Get-GovernanceTemplateInventory. Alternativ eine bereits vollständig
    gelesene Template-Sammlung; diese gilt dann als vollständig.

    .PARAMETER RelationshipInventory
    Optionale vollständige Beziehungsliste des Masters für die Duplikaterkennung. Ohne Angabe wird die Duplikatprüfung
    übersprungen, weil sie ohne vollständige Liste nicht verlässlich möglich ist.

    .PARAMETER RelationshipInventoryComplete
    Kennzeichnet, ob die übergebene Beziehungsliste vollständig gelesen wurde. Bei $false blockiert die Funktion die
    Bewertung, statt aus unvollständigen Daten eine Zulässigkeit abzuleiten.

    .OUTPUTS
    PSCustomObject mit RelationshipId, GovernedTenantId, GoverningTenantId, PolicyTemplateId, TemplateManagementState,
    RelationshipVersion, CurrentTemplateVersion, MaintenanceEligible, MaintenanceState, BlockingReasons,
    BlockingReasonCodes und RelationshipStateHint.

    .NOTES
    MaintenanceState ist Current, Stale oder Blocked. Eine höhere Beziehungsversion als die aktuelle Template-Version
    wird nie als Stale gewertet, sondern als Inkonsistenz blockiert. Eine fehlende Vorlage bleibt ein Orphan-Kandidat
    des bestehenden Vergleichsmodells und wird nie automatisch als wartungszulässig eingestuft. BlockingReasons tragen
    das Format "Code: Klartext"; BlockingReasonCodes enthält nur den Code.
    #>
    param(
        [AllowNull()]
        [object] $Relationship,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $GoverningTenantId,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $GovernedTenantId,

        [AllowNull()]
        [object] $ConfiguredMember = $null,

        [AllowNull()]
        [object] $TemplateInventory = $null,

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $RelationshipInventory = @(),

        # Kennzeichnet eine vollständig gelesene Beziehungsliste. Ohne den Schalter bleibt die Duplikatprüfung optional;
        # mit -RelationshipInventoryComplete:$false blockiert die Funktion, statt aus Teil Daten zu entscheiden.
        [switch] $RelationshipInventoryComplete
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $comparer = [System.StringComparer]::OrdinalIgnoreCase
    $blockingReasons = [System.Collections.Generic.List[string]]::new()

    # Blockgründe werden über ihren Code dedupliziert, damit derselbe Sachverhalt nicht mehrfach erscheint.
    $addBlockingReason = {
        param(
            [Parameter(Mandatory)]
            [string] $Code,

            [Parameter(Mandatory)]
            [string] $Message
        )

        foreach ($existingReason in $blockingReasons) {
            if ($existingReason.StartsWith("${Code}:", [System.StringComparison]::Ordinal)) {
                return
            }
        }

        $blockingReasons.Add("${Code}: $Message")
    }

    $relationshipId = [string] (Get-SafeProperty -InputObject $Relationship -Name 'id')
    $relationshipGoverningTenantId = [string] (
        Get-SafeProperty -InputObject $Relationship -Name 'governingTenantId'
    )
    $relationshipGovernedTenantId = [string] (
        Get-SafeProperty -InputObject $Relationship -Name 'governedTenantId'
    )
    $relationshipStatus = [string] (Get-SafeProperty -InputObject $Relationship -Name 'status')
    $relationshipCreatedType = [string] (Get-SafeProperty -InputObject $Relationship -Name 'createdType')
    $policyTemplateId = ''
    $relationshipVersion = $null

    if ($null -ne $Relationship) {
        $policy = Get-RelationshipPolicy -Relationship $Relationship
        $policyTemplateId = [string] $policy.PolicyId
        $relationshipVersion = $policy.Version
    }

    # 1. Konfigurierter Member: muss vorhanden, eindeutig und aufgelöst sein.
    if ($null -eq $ConfiguredMember) {
        & $addBlockingReason 'MemberNotConfigured' (
            'Der Member ist nicht in governanceRelationships.json konfiguriert.'
        )
    }
    else {
        $configurationState = [string] (
            Get-SafeProperty -InputObject $ConfiguredMember -Name 'ConfigurationState'
        )
        $configurationResolved = [bool] (
            Get-SafeProperty -InputObject $ConfiguredMember -Name 'ConfigurationResolved' -Default $false
        )
        $configuredTenantId = [string] (
            Get-SafeProperty -InputObject $ConfiguredMember -Name 'MemberTenantId'
        )

        if ([string]::IsNullOrWhiteSpace($configuredTenantId)) {
            $configuredTenantId = [string] (
                Get-SafeProperty -InputObject $ConfiguredMember -Name 'TenantId'
            )
        }

        if ($configurationState -eq 'AmbiguousMemberConfiguration') {
            & $addBlockingReason 'MemberConfigurationAmbiguous' (
                'Die Member-Konfiguration ist mehrdeutig; es wird nie der erste Eintrag geraten.'
            )
        }
        elseif (-not $configurationResolved) {
            & $addBlockingReason 'MemberIdentityUnresolved' (
                'Die Member-Identität ist nicht eindeutig aufgelöst.'
            )
        }
        elseif ([string]::IsNullOrWhiteSpace($configuredTenantId)) {
            & $addBlockingReason 'MemberIdentityUnresolved' (
                'Die konfigurierte Member-Tenant-ID ist nicht verfügbar.'
            )
        }
        elseif (
            [string]::IsNullOrWhiteSpace($GovernedTenantId) -or
            -not [string]::Equals($configuredTenantId, $GovernedTenantId, $comparison)
        ) {
            & $addBlockingReason 'GovernedTenantMismatch' (
                "Die aufgelöste Member-Tenant-ID '$GovernedTenantId' stimmt nicht mit der konfigurierten Tenant-ID '$configuredTenantId' überein."
            )
        }
    }

    # 2. Die Beziehung muss zum erwarteten Member gehören.
    if ([string]::IsNullOrWhiteSpace($relationshipGovernedTenantId)) {
        & $addBlockingReason 'RelationshipDataUnavailable' (
            'Die Beziehung liefert keine lesbare governedTenantId.'
        )
    }
    elseif (
        -not [string]::IsNullOrWhiteSpace($GovernedTenantId) -and
        -not [string]::Equals($relationshipGovernedTenantId, $GovernedTenantId, $comparison)
    ) {
        & $addBlockingReason 'GovernedTenantMismatch' (
            'Die governedTenantId der Beziehung weicht von der aufgelösten Member-Tenant-ID ab.'
        )
    }

    # 3. Die Beziehung muss zum erwarteten Master gehören.
    if ([string]::IsNullOrWhiteSpace($GoverningTenantId)) {
        & $addBlockingReason 'GoverningTenantMismatch' (
            'Es wurde keine erwartete Master-Tenant-ID übergeben.'
        )
    }
    elseif ([string]::IsNullOrWhiteSpace($relationshipGoverningTenantId)) {
        & $addBlockingReason 'RelationshipDataUnavailable' (
            'Die Beziehung liefert keine lesbare governingTenantId.'
        )
    }
    elseif (-not [string]::Equals($relationshipGoverningTenantId, $GoverningTenantId, $comparison)) {
        & $addBlockingReason 'GoverningTenantMismatch' (
            'Die governingTenantId der Beziehung weicht von der erwarteten Master-Tenant-ID ab.'
        )
    }

    # 4. Nur aktive, nicht automatisch erzeugte Beziehungen dürfen gewartet werden.
    if ([string]::IsNullOrWhiteSpace($relationshipStatus)) {
        & $addBlockingReason 'RelationshipDataUnavailable' (
            'Die Beziehung liefert keinen lesbaren Status.'
        )
    }
    elseif (-not [string]::Equals($relationshipStatus, 'active', $comparison)) {
        & $addBlockingReason 'RelationshipNotActive' (
            "Die Beziehung ist nicht aktiv (Status '$relationshipStatus')."
        )
    }

    if ([string]::Equals($relationshipCreatedType, 'addOnTenant', $comparison)) {
        & $addBlockingReason 'AutomaticRelationship' (
            'Die Beziehung wurde automatisch erzeugt (createdType addOnTenant) und ist nicht administrierbar.'
        )
    }

    # 5. Stabile Beziehungsidentität.
    if ([string]::IsNullOrWhiteSpace($relationshipId)) {
        & $addBlockingReason 'RelationshipIdMissing' (
            'Die Beziehung besitzt keine lesbare RelationshipId.'
        )
    }
    elseif ($relationshipId -notmatch $script:SafeIdPattern) {
        & $addBlockingReason 'RelationshipIdInvalid' (
            "Die RelationshipId '$relationshipId' entspricht nicht dem zulässigen Identitätsformat."
        )
    }

    # 6. Stabile Template-Identität.
    if ([string]::IsNullOrWhiteSpace($policyTemplateId)) {
        & $addBlockingReason 'PolicyTemplateIdMissing' (
            'Die Beziehung besitzt keine lesbare PolicyTemplateId.'
        )
    }
    elseif ($policyTemplateId -notmatch $script:SafeIdPattern) {
        & $addBlockingReason 'PolicyTemplateIdInvalid' (
            "Die PolicyTemplateId '$policyTemplateId' entspricht nicht dem zulässigen Identitätsformat."
        )
    }

    # 7. Vollständiger Master-Template-Bestand. Ein Inventarobjekt liefert den Index und den Vollständigkeitsnachweis;
    # eine einfache, bereits vollständig gelesene Sammlung wird lokal indiziert und gilt als vollständig.
    $templateById = $null
    $inventoryComplete = $false

    if ($null -ne $TemplateInventory) {
        $indexProperty = $TemplateInventory.PSObject.Properties['TemplateById']

        if ($null -ne $indexProperty -and $indexProperty.Value -is [System.Collections.IDictionary]) {
            $templateById = $indexProperty.Value
            $inventoryComplete = [bool] (
                Get-SafeProperty -InputObject $TemplateInventory -Name 'TemplateInventoryComplete' -Default $false
            )
        }
        else {
            $templateById = [System.Collections.Generic.Dictionary[string, object]]::new($comparer)
            $inventoryComplete = $true

            foreach ($candidateTemplate in @($TemplateInventory)) {
                $candidateTemplateId = [string] (
                    Get-SafeProperty -InputObject $candidateTemplate -Name 'Id'
                )

                if (
                    -not [string]::IsNullOrWhiteSpace($candidateTemplateId) -and
                    -not $templateById.ContainsKey($candidateTemplateId)
                ) {
                    $templateById[$candidateTemplateId] = $candidateTemplate
                }
            }
        }
    }

    if ($null -eq $templateById) {
        & $addBlockingReason 'TemplateInventoryIncomplete' (
            'Es wurde kein Master-Template-Bestand übergeben.'
        )
    }
    elseif (-not $inventoryComplete) {
        & $addBlockingReason 'TemplateInventoryIncomplete' (
            'Der Master-Template-Bestand ist unvollständig; eine sichere Template-Zuordnung ist nicht möglich.'
        )
    }

    $templateEntry = $null

    if (
        $null -ne $templateById -and
        -not [string]::IsNullOrWhiteSpace($policyTemplateId) -and
        $templateById.ContainsKey($policyTemplateId)
    ) {
        $templateEntry = $templateById[$policyTemplateId]
    }

    # 8. Fehlende Vorlage bleibt ein Orphan-Kandidat des bestehenden Vergleichsmodells und ist nie wartungszulässig.
    if (
        $null -ne $templateById -and
        $inventoryComplete -and
        -not [string]::IsNullOrWhiteSpace($policyTemplateId) -and
        $null -eq $templateEntry
    ) {
        & $addBlockingReason 'TemplateMissing' (
            "Die Beziehung verweist auf die im Master nicht vorhandene Template-ID '$policyTemplateId' und bleibt ein Orphan-Kandidat des bestehenden Vergleichsmodells."
        )
    }

    # 9. Template-Identität muss exakt übereinstimmen.
    if ($null -ne $templateEntry) {
        $templateEntryId = [string] (Get-SafeProperty -InputObject $templateEntry -Name 'Id')

        if (-not [string]::Equals($templateEntryId, $policyTemplateId, $comparison)) {
            & $addBlockingReason 'TemplateIdentityMismatch' (
                "Der gefundene Template-Eintrag '$templateEntryId' stimmt nicht exakt mit der PolicyTemplateId '$policyTemplateId' überein."
            )
        }
    }

    # 10. Beide Versionen müssen verlässlich lesbar sein.
    $currentTemplateVersion = $null

    if ($null -ne $templateEntry) {
        $currentTemplateVersion = ConvertTo-TemplateVersionNumber -Value (
            Get-SafeProperty -InputObject $templateEntry -Name 'Version'
        )
    }

    if ($null -eq $relationshipVersion) {
        & $addBlockingReason 'RelationshipVersionUnavailable' (
            'Die Snapshot-Version der Beziehung ist nicht lesbar.'
        )
    }

    if ($null -ne $templateEntry -and $null -eq $currentTemplateVersion) {
        & $addBlockingReason 'TemplateVersionUnavailable' (
            'Die aktuelle Version des referenzierten Templates ist nicht lesbar.'
        )
    }

    # 11. Mehrere aktive Beziehungen zur selben Template-ID machen das Ziel uneindeutig. Die geprüfte Beziehung zählt
    # immer mit, auch wenn sie in der übergebenen Liste fehlt. Eine ausdrücklich als unvollständig gekennzeichnete
    # Beziehungsliste blockiert die Bewertung, weil eine Duplikatentscheidung dann nicht verlässlich ist.
    if ($RelationshipInventoryComplete -and -not $PSBoundParameters.ContainsKey('RelationshipInventory')) {
        & $addBlockingReason 'RelationshipInventoryIncomplete' (
            'Die Beziehungsliste wurde als vollständig gekennzeichnet, aber nicht übergeben.'
        )
    }
    elseif ($PSBoundParameters.ContainsKey('RelationshipInventoryComplete') -and -not $RelationshipInventoryComplete) {
        & $addBlockingReason 'RelationshipInventoryIncomplete' (
            'Das Beziehungsinventar ist unvollständig; eine sichere Duplikat- und Zulässigkeitsentscheidung ist nicht möglich.'
        )
    }

    if (
        -not [string]::IsNullOrWhiteSpace($policyTemplateId) -and
        -not [string]::IsNullOrWhiteSpace($relationshipGovernedTenantId)
    ) {
        $matchingRelationshipIds = [System.Collections.Generic.HashSet[string]]::new($comparer)

        foreach ($candidateRelationship in @($RelationshipInventory | Where-Object { $null -ne $_ })) {
            $candidateStatus = [string] (
                Get-SafeProperty -InputObject $candidateRelationship -Name 'status'
            )
            $candidateGovernedTenantId = [string] (
                Get-SafeProperty -InputObject $candidateRelationship -Name 'governedTenantId'
            )
            $candidatePolicyId = [string] (
                Get-RelationshipPolicy -Relationship $candidateRelationship
            ).PolicyId

            if (
                [string]::Equals($candidateStatus, 'active', $comparison) -and
                [string]::Equals($candidateGovernedTenantId, $relationshipGovernedTenantId, $comparison) -and
                [string]::Equals($candidatePolicyId, $policyTemplateId, $comparison)
            ) {
                $candidateRelationshipId = [string] (
                    Get-SafeProperty -InputObject $candidateRelationship -Name 'id'
                )

                if (-not [string]::IsNullOrWhiteSpace($candidateRelationshipId)) {
                    $null = $matchingRelationshipIds.Add($candidateRelationshipId)
                }
            }
        }

        if (-not [string]::IsNullOrWhiteSpace($relationshipId)) {
            $null = $matchingRelationshipIds.Add($relationshipId)
        }

        if ($matchingRelationshipIds.Count -gt 1) {
            & $addBlockingReason 'DuplicateActiveRelationships' (
                "Für die Template-ID '$policyTemplateId' bestehen $($matchingRelationshipIds.Count) aktive Beziehungen; das Ziel ist nicht eindeutig."
            )
        }
    }

    # 12. Eine höhere Beziehungsversion als die aktuelle Template-Version ist eine Inkonsistenz und niemals Stale.
    if ($null -ne $relationshipVersion -and $null -ne $currentTemplateVersion) {
        if ($relationshipVersion -gt $currentTemplateVersion) {
            & $addBlockingReason 'RelationshipVersionAhead' (
                "Die Beziehung verwendet Version '$relationshipVersion', das Template ist jedoch nur Version '$currentTemplateVersion'. Diese Inkonsistenz wird nicht als Stale gewertet."
            )
        }
    }

    $blockingReasonCodes = [string[]] @(
        $blockingReasons |
            ForEach-Object { ($_ -split ':', 2)[0] }
    )
    $maintenanceEligible = $blockingReasons.Count -eq 0
    $maintenanceState = 'Blocked'

    if ($maintenanceEligible) {
        $maintenanceState = if (
            Test-VersionEqual -Left $relationshipVersion -Right $currentTemplateVersion
        ) {
            'Current'
        }
        else {
            'Stale'
        }
    }

    # Der TemplateManagementState ist ausschließlich informativ und entscheidet nie über die Zulässigkeit.
    $templateManagementState = ''

    if ($null -ne $templateEntry) {
        $templateManagementState = [string] (
            Get-SafeProperty -InputObject $templateEntry -Name 'TemplateManagementState'
        )

        if ([string]::IsNullOrWhiteSpace($templateManagementState)) {
            $templateManagementState = [string] (
                Get-GovernanceTemplateManagementClassification -Template $templateEntry
            ).TemplateManagementState
        }
    }

    # Der Zustandshinweis ordnet einen Blockbefund dem bestehenden Vergleichsmodell zu, ohne es zu verändern. Eine
    # Beziehung ohne lesbare Template- oder Beziehungsidentität gilt dort als DataUnavailable.
    $relationshipStateHint = if ($blockingReasonCodes -contains 'TemplateMissing') {
        'Orphan'
    }
    elseif (
        $blockingReasonCodes -contains 'RelationshipDataUnavailable' -or
        $blockingReasonCodes -contains 'TemplateInventoryIncomplete' -or
        $blockingReasonCodes -contains 'RelationshipInventoryIncomplete' -or
        $blockingReasonCodes -contains 'RelationshipVersionUnavailable' -or
        $blockingReasonCodes -contains 'TemplateVersionUnavailable' -or
        $blockingReasonCodes -contains 'PolicyTemplateIdMissing' -or
        $blockingReasonCodes -contains 'PolicyTemplateIdInvalid' -or
        $blockingReasonCodes -contains 'RelationshipIdMissing' -or
        $blockingReasonCodes -contains 'RelationshipIdInvalid'
    ) {
        'DataUnavailable'
    }
    else {
        ''
    }

    return [pscustomobject]@{
        RelationshipId          = $relationshipId
        GovernedTenantId        = $relationshipGovernedTenantId
        GoverningTenantId       = $relationshipGoverningTenantId
        PolicyTemplateId        = $policyTemplateId
        TemplateManagementState = $templateManagementState
        RelationshipVersion     = $relationshipVersion
        CurrentTemplateVersion  = $currentTemplateVersion
        MaintenanceEligible     = [bool] $maintenanceEligible
        MaintenanceState        = $maintenanceState
        BlockingReasons         = [string[]] $blockingReasons.ToArray()
        BlockingReasonCodes     = $blockingReasonCodes
        RelationshipStateHint   = $relationshipStateHint
    }
}

function ConvertTo-GovernanceRequestObject {
    <#
    .SYNOPSIS
    Überführt einen rohen Governance Request aus Microsoft Graph in ein normiertes Fachobjekt samt Snapshot-Referenz.

    .DESCRIPTION
    Diese Konvertierungsfunktion bereitet Governance Requests aus Master001- oder Member-Abfragen mit normierter Version,
    UTC-Ablaufzeit sowie Rollen- und Anwendungszählern für den Abgleich und für die Snapshot-Vorschau vor der Annahme
    auf. Zusätzlich stellt sie additiv die deterministische Request-Identität bereit: RequestId, GoverningTenantId,
    GovernedTenantId, PolicyTemplateId, PolicyTemplateVersion, RequestType, RequestStatus, CreatedDateTime,
    AcceptedDateTime, ExpirationDateTime und ResultingRelationshipId. Gelesen werden ausschließlich die in Microsoft
    Graph v1.0 dokumentierten Eigenschaften id, governingTenantId, governedTenantId, status, requestDateTime,
    expirationDateTime und policySnapshot (policyId, version). Graph dokumentiert weder einen Request-Typ noch einen
    Annahmezeitpunkt noch eine Referenz auf die entstandene Beziehung; RequestType und ResultingRelationshipId bleiben
    deshalb leer und AcceptedDateTime $null. Sie arbeitet rein im Arbeitsspeicher ohne Microsoft-Graph-Aufruf und
    verändert keinen Zustand.

    .PARAMETER Item
    Das rohe Request-Objekt aus Microsoft Graph.

    .OUTPUTS
    PSCustomObject mit Id, GoverningTenantId, GovernedTenantId, Status, PolicyId, Version, ExpirationUtc, RoleCount,
    ApplicationCount, Snapshot und OriginalObject sowie additiv RequestId, PolicyTemplateId, PolicyTemplateVersion,
    RequestType, RequestStatus (kanonisch kleingeschrieben), CreatedDateTime, AcceptedDateTime, ExpirationDateTime und
    ResultingRelationshipId.

    .NOTES
    Bewahrt das Original-Snapshot-Objekt unverändert für Write-RequestSnapshot auf. Die bestehenden Felder bleiben
    unverändert; Anzeigenamen, Rollen und Anwendungen sind niemals Teil der Request-Identität.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    $snapshot = Get-SafeProperty -InputObject $Item -Name 'policySnapshot'
    $requestId = [string] (Get-SafeProperty -InputObject $Item -Name 'id')
    $status = [string] (Get-SafeProperty -InputObject $Item -Name 'status')
    $policyId = [string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId')
    $version = ConvertTo-TemplateVersionNumber -Value (Get-SafeProperty -InputObject $snapshot -Name 'version')
    $expiration = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Item -Name 'expirationDateTime')

    return [pscustomobject]@{
        Id                      = $requestId
        GoverningTenantId       = [string] (Get-SafeProperty -InputObject $Item -Name 'governingTenantId')
        GovernedTenantId        = [string] (Get-SafeProperty -InputObject $Item -Name 'governedTenantId')
        Status                  = $status
        PolicyId                = $policyId
        Version                 = $version
        ExpirationUtc           = $expiration
        RoleCount               = @(Get-SafeArray -InputObject $snapshot -Name 'delegatedAdministrationRoleAssignments').Count
        ApplicationCount        = @(Get-SafeArray -InputObject $snapshot -Name 'multiTenantApplicationsToProvision').Count
        Snapshot                = $snapshot
        OriginalObject          = $Item
        RequestId               = $requestId
        PolicyTemplateId        = $policyId
        PolicyTemplateVersion   = $version
        RequestType             = ''
        RequestStatus           = $status.Trim().ToLowerInvariant()
        CreatedDateTime         = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Item -Name 'requestDateTime')
        AcceptedDateTime        = $null
        ExpirationDateTime      = $expiration
        ResultingRelationshipId = ''
    }
}

function Get-GovernanceRequest {
    <#
    .SYNOPSIS
    Liest Governance Requests zwischen Master001 und einem Member-Tenant (optional gefiltert auf offene, gültige Requests).

    .DESCRIPTION
    Diese rein lesende Abfragefunktion ruft in der durch -Kind bestimmten Sitzung (Master001 für den Soll-Ist-Abgleich
    oder Member für die Annahme) GET /v1.0/directory/tenantGovernance/governanceRequests gefiltert nach governedTenantId
    auf. Mit -PendingOnly liefert sie ausschließlich Requests mit status pending, deren Ablaufzeit noch nicht erreicht
    ist. Sie verändert keinen Tenant-Zustand.

    .PARAMETER Kind
    Erwartete Sitzungsart: Master (Master001) oder Member (Governed Tenant).

    .PARAMETER GoverningTenantId
    Die Tenant-GUID von Master001.

    .PARAMETER GovernedTenantId
    Die Tenant-GUID des Member-Tenants.

    .PARAMETER PendingOnly
    Begrenzt das Ergebnis auf nicht abgelaufene Requests mit status pending.

    .OUTPUTS
    PSCustomObject-Elemente aus ConvertTo-GovernanceRequestObject; Aufruf immer mit @(...).

    .NOTES
    Prüft vor dem Aufruf über Assert-SessionKind strikt, dass die erwartete Sitzung aktiv ist.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Master', 'Member')]
        [string] $Kind,

        [Parameter(Mandatory)]
        [string] $GoverningTenantId,

        [Parameter(Mandatory)]
        [string] $GovernedTenantId,

        [switch] $PendingOnly
    )

    Assert-SessionKind -Kind $Kind -Operation 'Get-GovernanceRequest'

    foreach ($tenantId in @($GoverningTenantId, $GovernedTenantId)) {
        if ($tenantId -notmatch $script:GuidPattern) {
            throw "Ungültige Tenant-ID: $tenantId"
        }
    }

    # Requests seitenweise abrufen und Mandantenpaar sowie optionalen Pending-Status clientseitig prüfen.
    $filter = "governedTenantId eq '$GovernedTenantId'"
    $uri = '{0}?$filter={1}' -f $script:RequestsEndpoint, [uri]::EscapeDataString($filter)
    $now = [DateTime]::UtcNow

    foreach ($item in @(Get-GraphCollection -Uri $uri)) {
        $found = ConvertTo-GovernanceRequestObject -Item $item

        if ($found.GoverningTenantId -ne $GoverningTenantId -or $found.GovernedTenantId -ne $GovernedTenantId) {
            continue
        }

        if ($PendingOnly) {
            if ($found.Status -ne 'pending') {
                continue
            }

            if ($null -ne $found.ExpirationUtc -and $found.ExpirationUtc -le $now) {
                continue
            }
        }

        $found
    }
}

function Test-GovernanceRequestRefusal {
    <#
    .SYNOPSIS
    Erkennt, ob Microsoft Graph das Anlegen eines Requests ablehnte, weil bereits eine aktive Beziehung besteht.

    .DESCRIPTION
    Diese reine Fehlerprüffunktion wertet in New-GovernanceRequest den ErrorRecord eines abgelehnten POST-Aufrufs in
    Master001 auf HTTP 409 (Conflict) oder typische Duplikatmeldungen hin aus. Sie führt keinen Microsoft-Graph-Aufruf
    aus und verändert keinen Zustand; die tatsächliche Existenz der aktiven Beziehung prüft anschließend
    Invoke-RequestCreation frisch gegen Graph nach.

    .PARAMETER ErrorRecord
    Der beim Anlegen des Governance Requests aufgetretene Fehlerdatensatz.

    .OUTPUTS
    System.Boolean. $true bei Konflikt/Duplikathinweis auf eine bestehende Beziehung, sonst $false.

    .NOTES
    Schützt vor unnötigen Fehlermarkierungen bei parallelen oder bereits hergestellten Beziehungen.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    if ((Get-GraphStatusCode -ErrorRecord $ErrorRecord) -eq 409) {
        return $true
    }

    $text = Get-GraphErrorText -ErrorRecord $ErrorRecord
    $pattern = '(?i)already\s+(exist|has|have|an?\s+active|active)|(active|existing)\s+(governance\s+)?relationship|duplicate|bereits\s+(vorhanden|eine\s+aktive|aktiv)'

    return [bool] ($text -match $pattern)
}

function New-GovernanceRequest {
    <#
    .SYNOPSIS
    Legt in Master001 einen Governance Request für ein Policy Template an; der Endpunkt folgt der Request-Form.

    .DESCRIPTION
    Diese zustandsändernde Funktion ist die einzige Stelle im Toolkit, die Governance Requests in Master001 erzeugt
    (Schritt 2 des Handshakes, New-GovernanceRelationshipRequest.ps1 und New-GovernanceInitialRequest). Die Request-Form
    entscheidet über den Endpunkt, damit kein bekannt ungültiger Aufruf gesendet wird:

    - BetaPolicyTemplateBinding (Standard): POST /beta/directory/tenantGovernance/governanceRequests mit
      governancePolicyTemplate@odata.bind. Diese Form ist die einzige, die das Toolkit erzeugt; v1.0 lehnt den Schlüssel
      mit HTTP 400 "Invalid bind property name tenantGovernancePolicyTemplate" ab. Der Aufruf erfolgt deshalb direkt
      gegen beta, ohne vorherigen v1.0-Versuch.
    - V1PolicyTemplateBinding: POST /v1.0/directory/tenantGovernance/governanceRequests mit
      tenantGovernancePolicyTemplate@odata.bind. Diese Form bleibt für Aufrufer erhalten, die den historischen
      v1.0-Schlüssel ausdrücklich verlangen; sie wird vom Toolkit selbst nicht mehr verwendet.

    Lehnt Graph wegen einer bereits bestehenden Beziehung ab, liefert die Funktion Refused = $true statt einer Ausnahme.
    Ein 5xx-Ergebnis wird vor einem zweiten POST gegen die offenen Requests des Members geprüft, damit nie ein doppelter
    Request entsteht.

    .PARAMETER GovernedTenantId
    Die Tenant-GUID des Ziel-Member-Tenants.

    .PARAMETER TemplateId
    Die eindeutige ID des Policy Templates in Master001.

    .PARAMETER ExpectedVersion
    Optionale gewünschte Snapshot-Version. Wird nur bei der Nachprüfung eines unklaren 5xx-Ergebnisses verwendet; ohne
    Angabe bleibt das historische ID-basierte Verhalten unverändert.

    .PARAMETER RequestShape
    Request-Form und damit Endpunktauswahl. BetaPolicyTemplateBinding ist der Standard; V1PolicyTemplateBinding verlangt
    den historischen v1.0-Schlüssel.

    .PARAMETER PreserveFailureContext
    Bewahrt bei einem Fehler den originalen ErrorRecord sowie sichere Korrelationsdaten. Der Wartungsablauf verwendet
    diesen Schalter; bestehende direkte Aufrufe behalten ihren kombinierten Fehltext.

    .OUTPUTS
    PSCustomObject mit Refused (bool), Request (PSCustomObject oder $null), Api ('v1.0' oder 'beta') und Message (string).

    .NOTES
    Eine der sechs autorisierten Schreibfunktionen über Invoke-Graph; einziger Ort mit einem beta-Aufruf im gesamten Toolkit.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $GovernedTenantId,

        [Parameter(Mandatory)]
        [string] $TemplateId,

        [AllowNull()]
        [object] $ExpectedVersion = $null,

        [ValidateSet('BetaPolicyTemplateBinding', 'V1PolicyTemplateBinding')]
        [string] $RequestShape = $script:DefaultGovernanceRequestShape,

        [switch] $PreserveFailureContext
    )

    Assert-SessionKind -Kind Master -Operation 'New-GovernanceRequest'

    if ($GovernedTenantId -notmatch $script:GuidPattern) {
        throw "Ungültige Tenant-ID: $GovernedTenantId"
    }

    if ($TemplateId -notmatch $script:SafeIdPattern) {
        throw "Ungültige Template-ID: $TemplateId"
    }

    # Die Request-Form bestimmt Endpunkt, Bindungsschlüssel und Template-Bindungsziel. Beide Formen tragen dieselbe
    # fachliche Identität: exakte Template-ID, exakte GovernedTenantId und unveränderte Payload-Semantik.
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $betaShape = $RequestShape -eq 'BetaPolicyTemplateBinding'
    $api = if ($betaShape) { 'beta' } else { 'v1.0' }
    $requestUri = if ($betaShape) { $script:BetaRequestsEndpoint } else { $script:RequestsEndpoint }
    $bindKey = if ($betaShape) { 'governancePolicyTemplate@odata.bind' } else { 'tenantGovernancePolicyTemplate@odata.bind' }
    $bindTarget = if ($betaShape) { $script:BetaPolicyTemplatesEndpoint } else { $script:PolicyTemplatesEndpoint }
    $body = [ordered]@{}
    $body['governedTenantId'] = $GovernedTenantId
    $body[$bindKey] = "$bindTarget/$TemplateId"
    $response = $null
    $primaryError = $null

    try {
        $response = Invoke-Graph -Method POST -Uri $requestUri -Body $body
    }
    catch {
        $primaryError = $_
    }

    # Fehler des gewählten Endpunkts behandeln: Duplikatablehnung, Berechtigungs-/Transportfehler und 5xx-Nachprüfung.
    if ($null -ne $primaryError) {
        $primaryText = (Get-GraphErrorText -ErrorRecord $primaryError).Trim()

        if (Test-GovernanceRequestRefusal -ErrorRecord $primaryError) {
            return [pscustomobject]@{ Refused = $true; Request = $null; Api = $api; Message = $primaryText }
        }

        $statusCode = Get-GraphStatusCode -ErrorRecord $primaryError

        if ($statusCode -eq 0 -or $statusCode -in @(401, 403, 429)) {
            throw $primaryError
        }

        if ($statusCode -ge 500) {
            $listParameters = @{
                Kind              = 'Master'
                GoverningTenantId = [string] $script:ActiveSession.TenantId
                GovernedTenantId  = $GovernedTenantId
                PendingOnly       = $true
            }
            $existing = @(
                Get-GovernanceRequest @listParameters |
                    Where-Object {
                        [string]::Equals($_.PolicyId, $TemplateId, $comparison) -and
                        (
                            $null -eq $ExpectedVersion -or
                            (Test-VersionEqual -Left $_.Version -Right $ExpectedVersion)
                        )
                    }
            )

            if ($existing.Count -gt 1 -and $null -ne $ExpectedVersion) {
                $ambiguousMessage = (
                    "Nach dem $api-Serverfehler bestehen $($existing.Count) Pending Requests mit der gewünschten " +
                    "Snapshot-Version '$ExpectedVersion' für Template '$TemplateId'."
                )
                Write-Log -Level WARN -Message $ambiguousMessage

                return [pscustomobject]@{
                    Refused = $true
                    Request = $null
                    Api     = $api
                    Message = $ambiguousMessage
                }
            }

            if ($existing.Count -gt 0) {
                Write-Log -Level WARN -Message (
                    "Der $api-Aufruf für das Template $TemplateId meldete einen Serverfehler ($primaryText), der " +
                    "Request $($existing[0].Id) besteht aber; es wird kein zweiter gesendet."
                )

                return [pscustomobject]@{ Refused = $false; Request = $existing[0]; Api = $api; Message = '' }
            }
        }

        # Die v1.0-Form bleibt für Aufrufer erhalten, die den historischen Schlüssel ausdrücklich verlangen. Nur für
        # diese Form ist ein einmaliger Rückfall auf beta zulässig; die Standardform sendet nie einen v1.0-Versuch.
        if ($betaShape) {
            if ($PreserveFailureContext) {
                $correlation = Get-GovernanceDiagnosticCorrelation -ErrorRecord $primaryError
                $codeParameters = @{
                    Value           = $primaryError
                    FallbackMessage = [string] $primaryError.Exception.Message
                }
                $code = Get-GraphErrorInfo @codeParameters
                $data = $primaryError.Exception.Data

                if ($null -ne $data) {
                    $data['GovernanceBetaRequestId'] = Protect-SensitiveText -Value ([string] $correlation.RequestId)
                    $data['GovernanceBetaClientRequestId'] = Protect-SensitiveText -Value ([string] $correlation.ClientRequestId)
                    $data['GovernanceFriendlyMessage'] = (
                        "Der Request für '$TemplateId' konnte über beta nicht angelegt werden " +
                        "(HTTP $statusCode, $([string] $code.Code))."
                    )
                }

                throw $primaryError
            }

            throw (
                "Der Request für das Template $TemplateId konnte über beta nicht angelegt werden. " +
                "beta: $primaryText"
            )
        }

        Write-GovernanceTrace -Category GRAPH -Level WARN -Message (
            "Das Anlegen des Requests für das Template $TemplateId ist mit v1.0 fehlgeschlagen ($primaryText). " +
            'Einmaliger Rückfall auf beta (Schlüssel governancePolicyTemplate@odata.bind).'
        )

        $api = 'beta'
        $betaBody = [ordered]@{}
        $betaBody['governedTenantId'] = $GovernedTenantId
        $betaBody['governancePolicyTemplate@odata.bind'] = "$($script:BetaPolicyTemplatesEndpoint)/$TemplateId"
        $betaError = $null

        try {
            $response = Invoke-Graph -Method POST -Uri $script:BetaRequestsEndpoint -Body $betaBody
        }
        catch {
            $betaError = $_
        }

        if ($null -ne $betaError) {
            $betaText = (Get-GraphErrorText -ErrorRecord $betaError).Trim()

            if (Test-GovernanceRequestRefusal -ErrorRecord $betaError) {
                return [pscustomobject]@{ Refused = $true; Request = $null; Api = $api; Message = $betaText }
            }

            if ($PreserveFailureContext) {
                $v1Correlation = Get-GovernanceDiagnosticCorrelation -ErrorRecord $primaryError
                $betaCorrelation = Get-GovernanceDiagnosticCorrelation -ErrorRecord $betaError
                $v1CodeParameters = @{
                    Value           = $primaryError
                    FallbackMessage = [string] $primaryError.Exception.Message
                }
                $v1Code = Get-GraphErrorInfo @v1CodeParameters
                $data = $betaError.Exception.Data

                if ($null -ne $data) {
                    $data['GovernanceV1HttpStatusCode'] = Get-GraphStatusCode -ErrorRecord $primaryError
                    $data['GovernanceV1GraphErrorCode'] = Protect-SensitiveText -Value ([string] $v1Code.Code)
                    $data['GovernanceV1GraphMessage'] = Protect-SensitiveText -Value $primaryText
                    $data['GovernanceV1RequestId'] = Protect-SensitiveText -Value ([string] $v1Correlation.RequestId)
                    $data['GovernanceV1ClientRequestId'] = Protect-SensitiveText -Value ([string] $v1Correlation.ClientRequestId)
                    $data['GovernanceBetaRequestId'] = Protect-SensitiveText -Value ([string] $betaCorrelation.RequestId)
                    $data['GovernanceBetaClientRequestId'] = Protect-SensitiveText -Value ([string] $betaCorrelation.ClientRequestId)
                    $data['GovernanceFriendlyMessage'] = (
                        "Der Request für '$TemplateId' konnte weder mit v1.0 noch mit beta angelegt werden."
                    )
                }

                throw $betaError
            }

            throw (
                "Der Request für das Template $TemplateId konnte weder mit v1.0 noch mit beta angelegt werden. " +
                "v1.0: $primaryText beta: $betaText"
            )
        }

        Write-GovernanceTrace -Category GRAPH -Message "Der Request für das Template $TemplateId wurde über beta angelegt."

        # Der beta-Endpunkt ist für diese Request-Form der reguläre Weg. Ein Hinweis erscheint deshalb nicht; die
        # technische Spur nennt Endpunkt und Status nur mit -Diagnostic.
    }

    # Zurückgegebenes Request-Objekt normieren und auf gültige Request-ID prüfen.
    $request = if ($null -ne $response) { ConvertTo-GovernanceRequestObject -Item $response } else { $null }

    if ($null -eq $request -or -not $request.Id) {
        throw (
            "Die Antwort auf den Request enthält keine ID (API $api). Ob der Request angelegt wurde, ist unklar; die " +
            'offenen Requests des Members im Master prüfen.'
        )
    }

    return [pscustomobject]@{ Refused = $false; Request = $request; Api = $api; Message = '' }
}

function Approve-GovernanceRequest {
    <#
    .SYNOPSIS
    Nimmt im Member-Tenant einen offenen Governance Request nach Bestätigung an (PATCH status = accepted).

    .DESCRIPTION
    Diese zustandsändernde Funktion führt im Member-Tenant Schritt 3 des Handshakes (sowie
    Approve-GovernanceRelationshipRequest.ps1) über PATCH /v1.0/directory/tenantGovernance/governanceRequests/{id} mit
    status = accepted aus. ConfirmImpact = High bleibt für Automatisierungssemantik erhalten; die sichtbaren Tasten
    J/A/N/K/S/? werden durch Console.ps1 eindeutig erzeugt. Mit -Confirm:$false entfällt die Rückfrage, unter -WhatIf
    wird nichts gesendet.

    .PARAMETER RequestId
    Die eindeutige ID des anzunehmenden offenen Governance Requests.

    .PARAMETER Target
    Anzeigetext für die ShouldProcess-Bestätigung (Member-FQDN und Template-Name).

    .OUTPUTS
    System.String. Accepted (PATCH gesendet), Declined (verneint/WhatIf) oder Stopped (weitere Requests anhalten).

    .NOTES
    Eine der sechs autorisierten Schreibfunktionen über Invoke-Graph; erfordert Member-Sitzung und TenantGovernance-Request.ReadWrite.All.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)]
        [string] $RequestId,

        [Parameter(Mandatory)]
        [string] $Target
    )

    Assert-SessionKind -Kind Member -Operation 'Approve-GovernanceRequest'

    if ($RequestId -notmatch $script:SafeIdPattern) {
        throw "Ungültige Request-ID: $RequestId"
    }

    $action = "Governance-Request $RequestId annehmen (PATCH status = accepted)"
    $confirmationSuppressed = (
        $PSBoundParameters.ContainsKey('Confirm') -and -not [bool] $PSBoundParameters['Confirm']
    ) -or ([int] $ConfirmPreference -lt [int] [System.Management.Automation.ConfirmImpact]::High)

    if ($WhatIfPreference -or $confirmationSuppressed) {
        # Automatisierung und -WhatIf behalten die bestehende ShouldProcess-Semantik und Graph- bzw. PATCH-Unterdrückung.
        if (-not $PSCmdlet.ShouldProcess($Target, $action)) {
            return 'Declined'
        }
    }
    else {
        # Nur die sichtbare Rückfrage aus Console.ps1 ersetzen; dieselbe ConfirmImpact-High-Schwelle bleibt bestehen.
        $decision = Read-GovernanceRequestAcceptanceDecision -Target "$action für $Target"

        if ($decision -eq 'Stop') {
            return 'Stopped'
        }

        if ($decision -ne 'Proceed') {
            return 'Declined'
        }
    }

    # Erst unmittelbar vor dem Schreibzugriff dieselbe aktive Member-Sitzung, Scope und TGA-wids des aktualisierten
    # Tokens prüfen. -WhatIf und abgelehnte Eingaben bleiben vollständig lesefrei.
    $tokenMetadata = Assert-GovernanceRequestAcceptanceSession -Session $script:ActiveSession
    $uri = '{0}/{1}' -f $script:RequestsEndpoint, $RequestId

    try {
        $null = Invoke-Graph -Method PATCH -Uri $uri -Headers @{ 'Content-Type' = 'application/json' } -Body ([ordered]@{
                status = 'accepted'
            })
    }
    catch {
        Add-GovernanceOperationErrorContext -ErrorRecord $_ -Operation 'Governance-Request-Annahme' -Tenant $script:ActiveSession.TenantFqdn -MemberTenantId $script:ActiveSession.TenantId -GovernanceRequestId $RequestId -TokenMetadata $tokenMetadata
        throw
    }

    return 'Accepted'
}

function Find-ActiveRelationship {
    <#
    .SYNOPSIS
    Sucht in einer Beziehungsliste die verwaltete aktive Beziehung zu einer bestimmten Template-ID und optionalen Version.

    .DESCRIPTION
    Diese reine Suchfunktion prüft nach Request-Ablehnungen (Invoke-RequestCreation) sowie in der Propagationsprüfung
    (Confirm-AcceptedRelationship) im Arbeitsspeicher ohne eigenen Graph-Aufruf, ob eine aktive verwaltete Beziehung zur
    gegebenen PolicyId (und optional ExpectedVersion) vorliegt. Sie verändert keinen Zustand.

    .PARAMETER Relationship
    Die zu durchsuchende Sammlung von Beziehungsobjekten.

    .PARAMETER PolicyId
    Die gesuchte Template-ID aus Master001.

    .PARAMETER ExpectedVersion
    Optionale erwartete Snapshot-Version; bei $null genügt jede aktive Beziehung zur PolicyId.

    .OUTPUTS
    PSCustomObject der gefundenen Beziehung oder $null.

    .NOTES
    Berücksichtigt ausschließlich Beziehungen, die Test-ManagedRelationship erfüllen.
    #>
    param(
        [object[]] $Relationship = @(),

        [Parameter(Mandatory)]
        [string] $PolicyId,

        [AllowNull()]
        [object] $ExpectedVersion = $null
    )

    foreach ($candidate in @($Relationship)) {
        if ($null -eq $candidate -or -not (Test-ManagedRelationship -Relationship $candidate)) {
            continue
        }

        $policy = Get-RelationshipPolicy -Relationship $candidate

        if (-not [string]::Equals($policy.PolicyId, $PolicyId, [System.StringComparison]::OrdinalIgnoreCase)) {
            continue
        }

        if ($null -ne $ExpectedVersion -and -not (Test-VersionEqual -Left $policy.Version -Right $ExpectedVersion)) {
            continue
        }

        return $candidate
    }

    return $null
}

function Get-ReconciliationPlan {
    <#
    .SYNOPSIS
    Berechnet ohne Netzwerkaufruf den vollständigen Soll-Ist-Abgleich zwischen Master001-Templates, Beziehungen und Requests.

    .DESCRIPTION
    Diese zentrale Berechnungsfunktion klassifiziert für Compare-GovernanceRelationship.ps1,
    New-GovernanceRelationshipRequest.ps1, Find-GovernanceRelationshipCandidate.ps1, Invoke-MemberPhase2 und
    Invoke-TerminationPhase sämtliche verwalteten Templates und aktiven Beziehungen eines Members in Current, Stale,
    Missing, PendingRequest, EmptyTemplate, Orphan, Empty und OtherGroup sowie die Arbeitsliste Work (Missing und Stale).
    Sie arbeitet rein deterministisch im Arbeitsspeicher, ruft Microsoft Graph nicht auf und verändert keine Objekte.

    .PARAMETER Template
    Die verwalteten Policy Templates der Tenant-Gruppe des Members aus Get-ManagedTemplate.

    .PARAMETER KnownTemplate
    Alle in Master001 vorhandenen Templates (inkl. anderer Gruppen und default) zur Unterscheidung von Orphan und OtherGroup.

    .PARAMETER Relationship
    Die aus Microsoft Graph gelesenen Beziehungen des Members.

    .PARAMETER Request
    Die offenen Governance Requests des Members aus Get-GovernanceRequest -PendingOnly.

    .OUTPUTS
    PSCustomObject mit Missing, Stale, Current, PendingRequest, Orphan, Empty, OtherGroup, EmptyTemplate und Work.

    .NOTES
    Leere Templates (weder Rollen noch Anwendungen) erzeugen niemals neue Requests; bestehende Beziehungen dazu landen in Empty.
    #>
    param(
        [object[]] $Template = @(),

        [object[]] $KnownTemplate = @(),

        [object[]] $Relationship = @(),

        [object[]] $Request = @()
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $managedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $knownIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $missing = [System.Collections.Generic.List[object]]::new()
    $stale = [System.Collections.Generic.List[object]]::new()
    $current = [System.Collections.Generic.List[object]]::new()
    $pending = [System.Collections.Generic.List[object]]::new()
    $orphan = [System.Collections.Generic.List[object]]::new()
    $empty = [System.Collections.Generic.List[object]]::new()
    $otherGroup = [System.Collections.Generic.List[object]]::new()
    $emptyTemplate = [System.Collections.Generic.List[object]]::new()
    $work = [System.Collections.Generic.List[object]]::new()
    $active = [System.Collections.Generic.List[object]]::new()

    # Bekannte und verwaltete Template-IDs sowie aktive verwaltete Beziehungen indizieren.
    foreach ($entry in @($Template)) {
        if ($null -ne $entry) {
            [void] $managedIds.Add([string] $entry.Id)
            [void] $knownIds.Add([string] $entry.Id)
        }
    }

    foreach ($entry in @($KnownTemplate)) {
        if ($null -ne $entry) {
            [void] $knownIds.Add([string] $entry.Id)
        }
    }

    foreach ($entry in @($Relationship)) {
        if ($null -eq $entry -or -not (Test-ManagedRelationship -Relationship $entry)) {
            continue
        }

        $policy = Get-RelationshipPolicy -Relationship $entry
        $active.Add([pscustomobject]@{ Relationship = $entry; PolicyId = $policy.PolicyId; Version = $policy.Version })
    }

    # Aktive Beziehungen außerhalb der verwalteten Gruppen-Templates in OtherGroup oder Orphan aufteilen.
    foreach ($wrapper in $active) {
        if ($managedIds.Contains($wrapper.PolicyId)) {
            continue
        }

        if ($knownIds.Contains($wrapper.PolicyId)) {
            $otherGroup.Add($wrapper.Relationship)
        }
        else {
            $orphan.Add($wrapper.Relationship)
        }
    }

    # Jedes verwaltete Template in Empty, Current, Stale, EmptyTemplate, PendingRequest oder Missing einordnen.
    foreach ($managedTemplate in @($Template)) {
        if ($null -eq $managedTemplate) {
            continue
        }

        $templateId = [string] $managedTemplate.Id
        $matching = @($active | Where-Object { [string]::Equals($_.PolicyId, $templateId, $comparison) })
        $isEmpty = ([int] $managedTemplate.RoleCount -eq 0) -and ([int] $managedTemplate.ApplicationCount -eq 0)
        $kind = 'Missing'
        $existing = $null

        if ($matching.Count -gt 0) {
            if ($isEmpty) {
                foreach ($match in $matching) {
                    $empty.Add([pscustomobject]@{ Template = $managedTemplate; Relationship = $match.Relationship })
                }
                continue
            }

            $upToDate = @($matching | Where-Object { Test-VersionEqual -Left $_.Version -Right $managedTemplate.Version })

            if ($upToDate.Count -gt 0) {
                $current.Add([pscustomobject]@{ Template = $managedTemplate; Relationship = $upToDate[0].Relationship })
                continue
            }

            $kind = 'Stale'
            $existing = $matching[0].Relationship
        }
        elseif ($isEmpty) {
            $emptyTemplate.Add($managedTemplate)
            continue
        }

        $openRequest = @(
            $Request | Where-Object {
                $null -ne $_ -and [string]::Equals([string] $_.PolicyId, $templateId, $comparison)
            }
        )

        if ($openRequest.Count -gt 0) {
            $pending.Add([pscustomobject]@{
                    Template     = $managedTemplate
                    Request      = $openRequest[0]
                    Kind         = $kind
                    Relationship = $existing
                })
            continue
        }

        if ($kind -eq 'Stale') {
            $stale.Add([pscustomobject]@{ Template = $managedTemplate; Relationship = $existing })
        }
        else {
            $missing.Add($managedTemplate)
        }

        $work.Add([pscustomobject]@{ Template = $managedTemplate; Kind = $kind; Relationship = $existing })
    }

    return [pscustomobject]@{
        Missing        = $missing.ToArray()
        Stale          = $stale.ToArray()
        Current        = $current.ToArray()
        PendingRequest = $pending.ToArray()
        Orphan         = $orphan.ToArray()
        Empty          = $empty.ToArray()
        OtherGroup     = $otherGroup.ToArray()
        EmptyTemplate  = $emptyTemplate.ToArray()
        Work           = $work.ToArray()
    }
}

function Wait-GovernanceCondition {
    <#
    .SYNOPSIS
    Wiederholt eine Prüfbedingung mit exponentiellem Backoff, bis sie erfüllt ist oder das Zeitlimit abläuft.

    .DESCRIPTION
    Diese generische Wartefunktion überbrückt mandantenübergreifende Propagationszeiten zwischen Master001 und
    Member-Tenants (Sichtbarkeit neu angelegter Requests im Member, Aktivwerden angenommener Beziehungen in Master001,
    Wirksamwerden einer Beendigung in Master001). Die Wartezeit steigt von 2 über 4, 8 und 16 auf maximal 30 Sekunden.
    Ausnahmen des Prüf-Skriptblocks werden unverändert an den Aufrufer weitergegeben.

    .PARAMETER Condition
    Skriptblock, der $true liefert, sobald der erwartete Zielzustand erreicht ist.

    .PARAMETER Description
    Beschreibungstext für das Warteprotokoll.

    .PARAMETER TimeoutSeconds
    Maximale Gesamtwartezeit in Sekunden (bei 0 erfolgt genau eine Prüfung ohne Wartezeit).

    .OUTPUTS
    PSCustomObject mit Met (bool), Attempts (int) und WaitedSeconds (int).

    .NOTES
    Misst sowohl Echtzeit per Stopwatch als auch summierte Schlafpausen, damit auch gemockte Start-Sleep-Läufe deterministisch enden.
    #>
    param(
        [Parameter(Mandatory)]
        [scriptblock] $Condition,

        [Parameter(Mandatory)]
        [string] $Description,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $waited = 0
    $delay = 2
    $attempt = 0

    while ($true) {
        $attempt++
        $outputs = @(& $Condition)
        $met = ($outputs.Count -gt 0) -and [bool] $outputs[$outputs.Count - 1]

        if ($met) {
            return [pscustomobject]@{ Met = $true; Attempts = $attempt; WaitedSeconds = $waited }
        }

        $remaining = $TimeoutSeconds - [Math]::Max($stopwatch.Elapsed.TotalSeconds, $waited)

        if ($remaining -le 0) {
            return [pscustomobject]@{ Met = $false; Attempts = $attempt; WaitedSeconds = $waited }
        }

        $pause = [int] [Math]::Min($delay, [Math]::Ceiling($remaining))
        Write-Log -Message "${Description}. Versuch $attempt, erneuter Versuch in $pause Sekunden."
        Start-Sleep -Seconds $pause
        $waited += $pause
        $delay = [Math]::Min(30, $delay * 2)
    }
}

function Invoke-RequestCreation {
    <#
    .SYNOPSIS
    Legt in Master001 nacheinander die Governance Requests für alle Missing- und Stale-Templates eines Members an.

    .DESCRIPTION
    Diese zustandsändernde Fachfunktion wird sowohl in Invoke-MemberPhase2 als auch in
    New-GovernanceRelationshipRequest.ps1 innerhalb der aktiven Master001-Sitzung aufgerufen. Sie ruft je Eintrag aus
    Work New-GovernanceRequest auf, bricht beim ersten echten Fehler ab (um den Schutzschalter der Engine zu schonen)
    und prüft bei Duplikatablehnungen frisch über Get-GovernanceRelationship gegen Master001 nach, ob tatsächlich eine
    aktive Beziehung vorliegt.

    .PARAMETER Work
    Die anzulegenden Arbeitseinträge (Template, Kind, Relationship) aus Get-ReconciliationPlan.

    .PARAMETER MasterTenantId
    Die Tenant-GUID von Master001.

    .PARAMETER MemberTenantId
    Die Tenant-GUID des Ziel-Member-Tenants.

    .PARAMETER MemberFqdn
    Der FQDN des Ziel-Member-Tenants für Status- und Fehlermeldungen.

    .OUTPUTS
    PSCustomObject mit Sent (Array angelegter Requests), Current (int bestätigter Konflikte), FailedCount
    (fehlgeschlagene oder nach Abbruch nicht erstellte erforderliche Requests) und Problems (string[]).

    .NOTES
    Erfordert eine aktive Master001-Sitzung; alle Schreibzugriffe erfolgen ausschließlich über New-GovernanceRequest.
    #>
    param(
        [Parameter(Mandatory)]
        [object[]] $Work,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [string] $MemberFqdn
    )

    Assert-SessionKind -Kind Master -Operation 'Invoke-RequestCreation'

    $sent = [System.Collections.Generic.List[object]]::new()
    $problems = [System.Collections.Generic.List[string]]::new()
    $currentCount = 0
    $position = 0
    $failedCount = 0

    # Requests nacheinander erzeugen; beim ersten harten Fehler die verbleibenden Templates unbearbeitet melden.
    foreach ($item in $Work) {
        $position++
        $name = [string] $item.Template.DisplayName
        $versionText = Get-VersionText -Value $item.Template.Version
        $counter = "Template $position von $(@($Work).Count)"
        Write-Log -Symbol Action -Indent 2 -Counter $counter -Message "${MemberFqdn}: Lege den Request für das Template '$name' (Version $versionText, $($item.Kind)) an."

        try {
            $attempt = New-GovernanceRequest -GovernedTenantId $MemberTenantId -TemplateId ([string] $item.Template.Id)
        }
        catch {
            Register-GovernanceOperationError -ErrorRecord $_ -Tenant $MemberFqdn
            $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
            $problems.Add("Der Request für das Template '$name' konnte nicht angelegt werden: $failure")
            $failedCount = @($Work).Count - $position + 1
            break
        }

        if (-not $attempt.Refused) {
            Write-Log -Symbol Done -Indent 2 -Message "${MemberFqdn}: Request $($attempt.Request.Id) für '$name' angelegt (API $($attempt.Api))."
            $sent.Add([pscustomobject]@{
                    Template  = $item.Template
                    Kind      = [string] $item.Kind
                    RequestId = [string] $attempt.Request.Id
                    Request   = $attempt.Request
                    Api       = [string] $attempt.Api
                })
            continue
        }

        # Bei Konfliktablehnung frisch in Master001 prüfen, ob tatsächlich eine aktive Beziehung besteht.
        try {
            $relationshipParameters = @{
                GovernedTenantId  = $MemberTenantId
                GoverningTenantId = $MasterTenantId
            }
            $relationships = @(Get-GovernanceRelationship @relationshipParameters)
        }
        catch {
            Register-GovernanceOperationError -ErrorRecord $_ -Tenant $MemberFqdn
            $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
            $problems.Add(
                "Der Request für das Template '$name' wurde abgelehnt ($($attempt.Message)); die Beziehungen konnten " +
                "zur Prüfung nicht gelesen werden: $failure"
            )
            $failedCount = @($Work).Count - $position + 1
            break
        }

        if ($null -eq (Find-ActiveRelationship -Relationship $relationships -PolicyId ([string] $item.Template.Id))) {
            $problems.Add(
                "Der Request für das Template '$name' wurde abgelehnt ($($attempt.Message)), aber es besteht keine " +
                'aktive Beziehung zu diesem Template.'
            )
            $failedCount = @($Work).Count - $position + 1
            break
        }

        $currentCount++

        if ($item.Kind -eq 'Stale') {
            Write-Log -Level WARN -Indent 2 -Message (
                "${MemberFqdn}: Das Template '$name' ist veraltet, doch Microsoft Graph lehnt den Request ab, weil bereits " +
                'eine aktive Beziehung besteht. Sie zählt als Current; eine Erneuerung ist so nicht möglich (' +
                "Terminierung gehört nicht zu diesem Lauf). Meldung: $($attempt.Message)"
            )
        }
        else {
            Write-Log -Indent 2 -Message (
                "${MemberFqdn}: Für das Template '$name' besteht bereits eine aktive Beziehung (Request abgelehnt); " +
                'sie zählt als Current.'
            )
        }
    }

    $notProcessed = @($Work).Count - $position

    if ($problems.Count -gt 0 -and $notProcessed -gt 0) {
        $problems.Add("Die übrigen $notProcessed Template(s) wurden nicht bearbeitet.")
    }

    return [pscustomobject]@{
        Sent        = $sent.ToArray()
        Current     = $currentCount
        FailedCount = $failedCount
        Problems    = $problems.ToArray()
    }
}

function Invoke-RequestAcceptance {
    <#
    .SYNOPSIS
    Wartet im Member-Tenant auf die Sichtbarkeit der Requests, zeigt deren Snapshot an und nimmt sie einzeln an.

    .DESCRIPTION
    Diese zustandsändernde Fachfunktion läuft sowohl in Invoke-MemberPhase2 als auch in
    Approve-GovernanceRelationshipRequest.ps1 und im fokussierten Initial-Onboarding innerhalb der aktiven Member-Sitzung. Sie wartet mit Backoff auf die
    Sichtbarkeit aller übergebenen Requests, prüft Request-ID und policyId gegen das erwartete Template, gibt den
    vollständigen Snapshot im Konsolenrahmen aus (Write-RequestSnapshot) und nimmt jeden Request über
    Approve-GovernanceRequest (ConfirmImpact High) an.

    .PARAMETER Sent
    Die anzunehmenden Request-Einträge (Template, Kind, RequestId).

    .PARAMETER MasterTenantId
    Die Tenant-GUID von Master001.

    .PARAMETER MemberTenantId
    Die Tenant-GUID des Member-Tenants.

    .PARAMETER MemberFqdn
    Der FQDN des Member-Tenants für Meldungen und Rückfragen.

    .PARAMETER TimeoutSeconds
    Maximale Wartezeit in Sekunden für die Propagation der Requests in den Member-Tenant.

    .OUTPUTS
    PSCustomObject mit Accepted (Array angenommener Einträge), Skipped (Array abgelehnter Einträge), Failed
    (Array fehlgeschlagener Einträge), Pending (int verbleibend offen), Stopped (bool) und Problems (string[]).

    .NOTES
    Nimmt niemals Requests an, deren policyId vom erwarteten Template abweicht.
    #>
    param(
        [Parameter(Mandatory)]
        [object[]] $Sent,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-SessionKind -Kind Member -Operation 'Invoke-RequestAcceptance'

    Reset-GovernanceRequestAcceptanceConfirmation
    $accepted = [System.Collections.Generic.List[object]]::new()
    $skipped = [System.Collections.Generic.List[object]]::new()
    $failed = [System.Collections.Generic.List[object]]::new()
    $problems = [System.Collections.Generic.List[string]]::new()
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $pendingCount = 0
    $visible = @{}
    $stopped = $false

    # Auf die Sichtbarkeit der offenen Requests im Member-Tenant warten.
    try {
        $waitParameters = @{
            Description    = 'Die angelegten Requests sind im Member noch nicht sichtbar (Propagation)'
            TimeoutSeconds = $TimeoutSeconds
            Condition      = {
                $openNow = @(
                    Get-GovernanceRequest -Kind Member -GoverningTenantId $MasterTenantId -GovernedTenantId $MemberTenantId -PendingOnly
                )

                foreach ($entry in $Sent) {
                    foreach ($candidate in $openNow) {
                        if ($candidate.Id -eq $entry.RequestId) {
                            $visible[$entry.RequestId] = $candidate
                        }
                    }
                }

                return ($visible.Count -ge @($Sent).Count)
            }
        }
        $null = Wait-GovernanceCondition @waitParameters
    }
    catch {
        Register-GovernanceOperationError -ErrorRecord $_ -Tenant $memberFqdn
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:RequestAcceptanceForbiddenMessage
        $problems.Add("Die offenen Requests konnten im Member nicht gelesen werden: $failure Es wurde nichts angenommen.")

        return [pscustomobject]@{
            Accepted = @()
            Skipped  = @()
            Failed   = @($Sent)
            Pending  = @($Sent).Count
            Stopped  = $false
            Problems = $problems.ToArray()
        }
    }

    # Jeden sichtbaren Request zuordnen, Snapshot anzeigen und mit Einzelbestätigung annehmen.
    $position = 0

    foreach ($entry in $Sent) {
        $position++
        $name = [string] $entry.Template.DisplayName

        if (-not $visible.ContainsKey($entry.RequestId)) {
            $failed.Add($entry)
            $pendingCount++
            $problems.Add(
                "Der Request $($entry.RequestId) für '$name' ist im Member nach $TimeoutSeconds Sekunden nicht sichtbar " +
                '(Propagation-Timeout); er wurde nicht angenommen und bleibt offen.'
            )
            continue
        }

        $request = $visible[$entry.RequestId]

        if (-not [string]::Equals([string] $request.PolicyId, [string] $entry.Template.Id, $comparison)) {
            $failed.Add($entry)
            $pendingCount++
            $problems.Add(
                "Der Request $($request.Id) gehört zum Template '$($request.PolicyId)' statt zu '$name' " +
                "($($entry.Template.Id)); er wurde nicht angenommen und bleibt offen."
            )
            continue
        }

        $expectedVersion = $entry.Template.Version

        if ($null -ne $request.Version) {
            if ($null -ne $expectedVersion -and $request.Version -ne $expectedVersion) {
                Write-Log -Level WARN -Indent 2 -Message (
                    "${MemberFqdn}: Der Snapshot des Requests für '$name' hat die Version $($request.Version), das Template " +
                    "bei der Ermittlung die Version $expectedVersion (zwischenzeitlich geändert?). Maßgeblich ist der Snapshot."
                )
            }

            $expectedVersion = $request.Version
        }

        Write-RequestSnapshot -Member $MemberFqdn -Request $request -Template $entry.Template -Counter "Template $position von $(@($Sent).Count)"

        try {
            $outcome = Approve-GovernanceRequest -RequestId ([string] $request.Id) -Target "${MemberFqdn}: Template '$name'"
        }
        catch {
            Add-GovernanceOperationErrorContext -ErrorRecord $_ -Operation 'Governance-Request-Annahme' -Tenant $MemberFqdn -MemberTenantId $MemberTenantId -GovernanceRequestId ([string] $request.Id) -TemplateId ([string] $entry.Template.Id) -TemplateVersion $expectedVersion -TokenMetadata (Get-GovernanceTokenMetadata -Session $script:ActiveSession)
            Register-GovernanceOperationError -ErrorRecord $_ -Tenant $MemberFqdn
            $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:RequestAcceptanceForbiddenMessage
            $unaccepted = @($Sent).Count - $position + 1
            $failed.Add($entry)
            $pendingCount += $unaccepted
            $problems.Add(
                "Der Request für '$name' konnte nicht angenommen werden: $failure Die Annahme wurde abgebrochen; " +
                "$unaccepted Request(s) bleiben offen."
            )
            break
        }

        if ($outcome -eq 'Accepted') {
            Write-Log -Symbol Done -Indent 2 -Message "${MemberFqdn}: Request $($request.Id) für '$name' angenommen."
            $accepted.Add([pscustomobject]@{
                    Template        = $entry.Template
                    Kind            = [string] $entry.Kind
                    RequestId       = [string] $entry.RequestId
                    ExpectedVersion = $expectedVersion
                })
        }
        elseif ($outcome -eq 'Stopped') {
            $stopped = $true
            $skipped.Add($entry)
            $pendingCount += (@($Sent).Count - $position + 1)
            Write-Log -Symbol Info -Indent 2 -Message (
                "${MemberFqdn}: Die weitere Request-Annahme wurde angehalten. Der aktuelle und alle weiteren Requests bleiben offen."
            )
            break
        }
        else {
            $skipped.Add($entry)
            $pendingCount++
            Write-Log -Symbol Info -Indent 2 -Message (
                "${MemberFqdn}: Request $($request.Id) für '$name' wurde nicht bestätigt und bleibt offen."
            )
        }
    }

    return [pscustomobject]@{
        Accepted = $accepted.ToArray()
        Skipped  = $skipped.ToArray()
        Failed   = $failed.ToArray()
        Pending  = $pendingCount
        Stopped  = $stopped
        Problems = $problems.ToArray()
    }
}

function Confirm-AcceptedRelationship {
    <#
    .SYNOPSIS
    Prüft in Master001 mit Backoff, dass zu jedem angenommenen Request eine aktive Beziehung mit erwarteter Version besteht.

    .DESCRIPTION
    Diese lesende Verifikationsfunktion wird nach Invoke-RequestAcceptance (im End-to-End-Lauf, in
    Approve-GovernanceRelationshipRequest.ps1 und im fokussierten Initial-Onboarding) innerhalb der Master001-Sitzung aufgerufen. Sie liest die Beziehungen des
    Members wiederholt über Get-GovernanceRelationship, bis jede angenommene Vorlage aktiv mit erwarteter Snapshot-Version
    vorliegt oder das Zeitlimit abläuft. Sie verändert keinen Zustand.

    .PARAMETER Accepted
    Die im Member angenommenen Einträge aus Invoke-RequestAcceptance.

    .PARAMETER MasterTenantId
    Die Tenant-GUID von Master001.

    .PARAMETER MemberTenantId
    Die Tenant-GUID des Member-Tenants.

    .PARAMETER TimeoutSeconds
    Maximale Wartezeit in Sekunden für die Rückpropagation nach Master001.

    .OUTPUTS
    PSCustomObject mit Verified und Unverified (jeweils Teilmengen aus Accepted).

    .NOTES
    Maßgeblicher Erfolgsnachweis einer Beziehung ist stets der aktive Zustand in Master001, nicht allein die PATCH-Antwort im Member.
    #>
    param(
        [Parameter(Mandatory)]
        [object[]] $Accepted,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-SessionKind -Kind Master -Operation 'Confirm-AcceptedRelationship'

    $verified = @{}
    $waitParameters = @{
        Description    = 'Die Beziehungen sind im Master noch nicht aktiv (Propagation)'
        TimeoutSeconds = $TimeoutSeconds
        Condition      = {
            $relationships = @(Get-GovernanceRelationship -GovernedTenantId $MemberTenantId -GoverningTenantId $MasterTenantId)

            foreach ($entry in $Accepted) {
                if ($verified.ContainsKey($entry.RequestId)) {
                    continue
                }

                $findParameters = @{
                    Relationship    = $relationships
                    PolicyId        = [string] $entry.Template.Id
                    ExpectedVersion = $entry.ExpectedVersion
                }

                if ($null -ne (Find-ActiveRelationship @findParameters)) {
                    $verified[$entry.RequestId] = $true
                }
            }

            return ($verified.Count -ge @($Accepted).Count)
        }
    }
    $null = Wait-GovernanceCondition @waitParameters

    return [pscustomobject]@{
        Verified   = @($Accepted | Where-Object { $verified.ContainsKey($_.RequestId) })
        Unverified = @($Accepted | Where-Object { -not $verified.ContainsKey($_.RequestId) })
    }
}

function Get-GovernanceComparisonOverview {
    <#
    .SYNOPSIS
    Aggregiert strukturierte Vergleichsergebnisse je Member und über alle ausgewählten Member hinweg.

    .DESCRIPTION
    Diese rein lokale Auswertungsfunktion verarbeitet die Ergebnisobjekte von
    Invoke-GovernanceRelationshipComparison. Sie zählt Member separat von den Klassifikationstreffern Current, Missing,
    Stale, PendingRequest, Orphan, Empty und OtherGroup. OtherGroup gilt ausdrücklich nicht als Handlungsbedarf. Fehler
    werden aus Error gelesen und bleiben in separaten Memberzeilen erhalten; die ursprünglichen ErrorRecords bleiben im
    Diagnosespeicher. Die Funktion ruft keinen Graph-Endpunkt auf und verändert keine Ergebnisobjekte.

    .PARAMETER Result
    Vergleichsergebnisse mit Member, MemberTenantId, Reconciliation und Error.

    .OUTPUTS
    PSCustomObject mit Gesamtsummen, FailedMembers sowie einer kompakten Zeile je eindeutigem Member.

    .NOTES
    Die Memberzählung ist eine eindeutige Tenant-Zählung; die Klassifikationszählung zählt einzelne fachliche Treffer.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $memberRows = [System.Collections.Generic.List[object]]::new()
    $failedMembers = [System.Collections.Generic.List[object]]::new()
    $seenKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $successfulMembers = 0
    $actionableMembers = 0
    $noActionMembers = 0
    $totals = [ordered]@{
        Current        = 0
        Missing        = 0
        Stale          = 0
        PendingRequest = 0
        Orphan         = 0
        Empty          = 0
        OtherGroup     = 0
    }

    foreach ($item in @($Result | Where-Object { $null -ne $_ })) {
        $member = [string] (Get-SafeProperty -InputObject $item -Name 'Member')
        $memberTenantId = [string] (Get-SafeProperty -InputObject $item -Name 'MemberTenantId')
        $key = if ($memberTenantId) { $memberTenantId } else { $member }

        if ([string]::IsNullOrWhiteSpace($key)) {
            $key = "member-$($memberRows.Count + $failedMembers.Count)"
        }

        if (-not $seenKeys.Add($key)) {
            continue
        }

        $errorText = [string] (Get-SafeProperty -InputObject $item -Name 'Error')
        $reconciliation = Get-SafeProperty -InputObject $item -Name 'Reconciliation'

        if (-not [string]::IsNullOrWhiteSpace($errorText) -or $null -eq $reconciliation) {
            $failureText = if ([string]::IsNullOrWhiteSpace($errorText)) {
                'Abgleichsergebnis ist nicht verfügbar.'
            }
            else {
                $errorText
            }
            $failedMembers.Add([pscustomobject]@{
                    Member         = $member
                    MemberTenantId = $memberTenantId
                    Message        = $failureText
                })
            $memberRows.Add([pscustomobject]@{
                    Member         = $member
                    MemberTenantId = $memberTenantId
                    Current        = 0
                    Missing        = 0
                    Stale          = 0
                    PendingRequest = 0
                    Orphan         = 0
                    Empty          = 0
                    OtherGroup     = 0
                    ErrorCount     = 1
                    Actionable     = $false
                })
            continue
        }

        $counts = [ordered]@{
            Current        = @(Get-SafeArray -InputObject $reconciliation -Name 'Current').Count
            Missing        = @(Get-SafeArray -InputObject $reconciliation -Name 'Missing').Count
            Stale          = @(Get-SafeArray -InputObject $reconciliation -Name 'Stale').Count
            PendingRequest = @(Get-SafeArray -InputObject $reconciliation -Name 'PendingRequest').Count
            Orphan         = @(Get-SafeArray -InputObject $reconciliation -Name 'Orphan').Count
            Empty          = @(Get-SafeArray -InputObject $reconciliation -Name 'Empty').Count
            OtherGroup     = @(Get-SafeArray -InputObject $reconciliation -Name 'OtherGroup').Count
        }

        foreach ($countName in @($totals.Keys)) {
            $totals[$countName] += [int] $counts[$countName]
        }

        $isActionable = (
            [int] $counts.Missing +
            [int] $counts.Stale +
            [int] $counts.PendingRequest +
            [int] $counts.Orphan +
            [int] $counts.Empty
        ) -gt 0
        $successfulMembers++

        if ($isActionable) {
            $actionableMembers++
        }
        else {
            $noActionMembers++
        }

        $memberRows.Add([pscustomobject]@{
                Member         = $member
                MemberTenantId = $memberTenantId
                Current        = [int] $counts.Current
                Missing        = [int] $counts.Missing
                Stale          = [int] $counts.Stale
                PendingRequest = [int] $counts.PendingRequest
                Orphan         = [int] $counts.Orphan
                Empty          = [int] $counts.Empty
                OtherGroup     = [int] $counts.OtherGroup
                ErrorCount     = 0
                Actionable     = [bool] $isActionable
            })
    }

    return [pscustomobject]@{
        ProcessedMembers  = $memberRows.Count
        SuccessfulMembers = $successfulMembers
        FailedMembers     = $failedMembers.Count
        ActionableMembers = $actionableMembers
        NoActionMembers   = $noActionMembers
        Current           = [int] $totals.Current
        Missing           = [int] $totals.Missing
        Stale             = [int] $totals.Stale
        PendingRequest    = [int] $totals.PendingRequest
        Orphan            = [int] $totals.Orphan
        Empty             = [int] $totals.Empty
        OtherGroup        = [int] $totals.OtherGroup
        FailedMember      = $failedMembers.ToArray()
        MemberRows        = $memberRows.ToArray()
    }
}

function Get-GovernanceRequestCreationOverview {
    <#
    .SYNOPSIS
    Aggregiert die strukturierten Ergebnisse von Missing-/Stale-Request-Erstellung für mehrere Member.

    .DESCRIPTION
    Diese rein lokale Funktion unterscheidet Verarbeitungsfehler vom Member-Zähler und vorhandene PendingRequest-
    Treffer von tatsächlich neu angelegten Requests. Sie liest ausschließlich die expliziten Resultate Missing, Stale,
    ExistingPending, RequestsRequired, RequestsCreated, RequestsFailed, RequestsStillPending und ProcessingFailed.
    Microsoft Graph wird nicht erneut aufgerufen und die Ergebnisobjekte werden nicht verändert.

    .PARAMETER Result
    Strukturierte Ergebnisse aus Invoke-StandaloneRequestCreation.

    .OUTPUTS
    PSCustomObject mit Gesamt- und Memberzeilen für die Request-Erstellung.

    .NOTES
    Ein bereits vorhandener PendingRequest zählt nie als neu erstellter Request.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $items = @($Result | Where-Object { $null -ne $_ })
    $memberRows = [System.Collections.Generic.List[object]]::new()
    $failedMembers = 0
    $successfulMembers = 0
    $missing = 0
    $stale = 0
    $existingPending = 0
    $required = 0
    $created = 0
    $failed = 0
    $stillPending = 0

    foreach ($item in $items) {
        $sentCount = @(Get-SafeArray -InputObject $item -Name 'Sent').Count
        $itemMissing = [int] (Get-SafeProperty -InputObject $item -Name 'Missing' -Default 0)
        $itemStale = [int] (Get-SafeProperty -InputObject $item -Name 'Stale' -Default 0)
        $itemRequired = [int] (Get-SafeProperty -InputObject $item -Name 'RequestsRequired' -Default ($itemMissing + $itemStale))
        $itemCreated = [int] (Get-SafeProperty -InputObject $item -Name 'RequestsCreated' -Default $sentCount)
        $itemFailed = [int] (Get-SafeProperty -InputObject $item -Name 'RequestsFailed' -Default 0)
        $itemExistingPending = [int] (
            Get-SafeProperty -InputObject $item -Name 'ExistingPending' -Default (
                [Math]::Max(0, [int] (Get-SafeProperty -InputObject $item -Name 'Pending' -Default 0) - $sentCount)
            )
        )
        $itemStillPending = [int] (
            Get-SafeProperty -InputObject $item -Name 'RequestsStillPending' -Default (
                [int] (Get-SafeProperty -InputObject $item -Name 'Pending' -Default 0)
            )
        )
        $processingFailedProperty = $item.PSObject.Properties['ProcessingFailed']
        $processingFailed = if ($null -ne $processingFailedProperty) {
            [bool] $processingFailedProperty.Value
        }
        else {
            [string] (Get-SafeProperty -InputObject $item -Name 'Status') -eq 'Failed' -and $itemFailed -gt 0
        }

        if ($processingFailed) {
            $failedMembers++
        }
        else {
            $successfulMembers++
        }

        $missing += $itemMissing
        $stale += $itemStale
        $existingPending += $itemExistingPending
        $required += $itemRequired
        $created += $itemCreated
        $failed += $itemFailed
        $stillPending += $itemStillPending
        $memberRows.Add([pscustomobject]@{
                Member          = [string] (Get-SafeProperty -InputObject $item -Name 'Member')
                Missing         = $itemMissing
                Stale           = $itemStale
                ExistingPending = $itemExistingPending
                Created         = $itemCreated
                Failed          = $itemFailed
                StillPending    = $itemStillPending
                Required        = $itemRequired
                ProcessingFailed = [bool] $processingFailed
                Message         = [string] (Get-SafeProperty -InputObject $item -Name 'Message')
            })
    }

    return [pscustomobject]@{
        ProcessedMembers = $items.Count
        SuccessfulMembers = $successfulMembers
        FailedMembers = $failedMembers
        Missing = $missing
        Stale = $stale
        ExistingPending = $existingPending
        RequestsRequired = $required
        RequestsCreated = $created
        RequestsFailed = $failed
        RequestsStillPending = $stillPending
        MemberRows = $memberRows.ToArray()
    }
}

function Get-GovernanceRequestAcceptanceOverview {
    <#
    .SYNOPSIS
    Aggregiert Annahme-, Übersprung-, Fehler- und Verifikationszahlen für Governance-Requests je Member.

    .DESCRIPTION
    Diese rein lokale Funktion verarbeitet die expliziten Ergebnisfelder aus
    Invoke-StandaloneRequestAcceptance. RequestsFound und RequestsStillPending sind getrennt von RequestsAccepted;
    abgelehnte und nicht verarbeitete Requests bleiben im Pending-Bestand. Ein Member gilt nur bei explizitem
    ProcessingFailed als fehlgeschlagen; eine reine Operatorablehnung ist kein technischer Verarbeitungsfehler. Die
    zugrunde liegenden Graph-Objekte werden nicht erneut gelesen oder verändert.

    .PARAMETER Result
    Strukturierte Ergebnisse aus Invoke-StandaloneRequestAcceptance.

    .OUTPUTS
    PSCustomObject mit Gesamt- und Memberzeilen für Annahme und Verifikation.

    .NOTES
    Die Verifikationszahlen beziehen sich ausschließlich auf erfolgreich angenommene Requests.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $items = @($Result | Where-Object { $null -ne $_ })
    $memberRows = [System.Collections.Generic.List[object]]::new()
    $successfulMembers = 0
    $failedMembers = 0
    $found = 0
    $accepted = 0
    $skipped = 0
    $acceptanceFailed = 0
    $verified = 0
    $verificationFailed = 0
    $stillPending = 0

    foreach ($item in $items) {
        $itemFound = [int] (
            Get-SafeProperty -InputObject $item -Name 'RequestsFound' -Default (
                @(Get-SafeArray -InputObject $item -Name 'Accepted').Count +
                [int] (Get-SafeProperty -InputObject $item -Name 'Pending' -Default 0)
            )
        )
        $itemAccepted = [int] (
            Get-SafeProperty -InputObject $item -Name 'RequestsAccepted' -Default (
                @(Get-SafeArray -InputObject $item -Name 'Accepted').Count
            )
        )
        $itemSkipped = [int] (Get-SafeProperty -InputObject $item -Name 'RequestsSkipped' -Default 0)
        $itemAcceptanceFailed = [int] (Get-SafeProperty -InputObject $item -Name 'RequestAcceptanceFailed' -Default 0)
        $itemVerified = [int] (
            Get-SafeProperty -InputObject $item -Name 'RelationshipsVerified' -Default (
                @(Get-SafeArray -InputObject $item -Name 'Verified').Count
            )
        )
        $itemVerificationFailed = [int] (
            Get-SafeProperty -InputObject $item -Name 'RelationshipVerificationFailed' -Default (
                @(Get-SafeArray -InputObject $item -Name 'Unverified').Count
            )
        )
        $itemStillPending = [int] (
            Get-SafeProperty -InputObject $item -Name 'RequestsStillPending' -Default (
                [int] (Get-SafeProperty -InputObject $item -Name 'Pending' -Default 0)
            )
        )
        $processingFailedProperty = $item.PSObject.Properties['ProcessingFailed']
        $processingFailed = if ($null -ne $processingFailedProperty) {
            [bool] $processingFailedProperty.Value
        }
        else {
            $itemAcceptanceFailed -gt 0 -or $itemVerificationFailed -gt 0
        }

        if ($processingFailed) {
            $failedMembers++
        }
        else {
            $successfulMembers++
        }

        $found += $itemFound
        $accepted += $itemAccepted
        $skipped += $itemSkipped
        $acceptanceFailed += $itemAcceptanceFailed
        $verified += $itemVerified
        $verificationFailed += $itemVerificationFailed
        $stillPending += $itemStillPending
        $memberRows.Add([pscustomobject]@{
                Member                     = [string] (Get-SafeProperty -InputObject $item -Name 'Member')
                RequestsFound              = $itemFound
                RequestsAccepted           = $itemAccepted
                RequestsSkipped            = $itemSkipped
                RequestAcceptanceFailed    = $itemAcceptanceFailed
                RelationshipsVerified      = $itemVerified
                RelationshipVerificationFailed = $itemVerificationFailed
                RequestsStillPending       = $itemStillPending
                ProcessingFailed           = [bool] $processingFailed
                Message                    = [string] (Get-SafeProperty -InputObject $item -Name 'Message')
            })
    }

    return [pscustomobject]@{
        ProcessedMembers = $items.Count
        SuccessfulMembers = $successfulMembers
        FailedMembers = $failedMembers
        RequestsFound = $found
        RequestsAccepted = $accepted
        RequestsSkipped = $skipped
        RequestAcceptanceFailed = $acceptanceFailed
        RelationshipsVerified = $verified
        RelationshipVerificationFailed = $verificationFailed
        RequestsStillPending = $stillPending
        MemberRows = $memberRows.ToArray()
    }
}

# ---------------------------------------------------------------------------
# Fokussierte Onboarding-Kandidaten, Initial-Handshake und Onboarding-Ergebnisse
# ---------------------------------------------------------------------------

function New-GovernanceOnboardingCandidate {
    <#
    .SYNOPSIS
    Erstellt das feste Ergebnisobjekt eines schreibfrei ermittelten Onboarding-Kandidaten.

    .DESCRIPTION
    Diese lokale Fabrikfunktion normalisiert den Onboarding-Discovery-Status je konfiguriertem Member-Tenant. Mindestens
    eine aktive Beziehung bedeutet bereits dabei fachlich bereits onboardet; Missing oder Stale gehört anschließend
    ausschließlich zur Beziehungspflege. Die Funktion ruft weder Microsoft Graph noch AzureApiEngine auf und verändert
    weder Tenant- noch Sitzungszustand. Sie wird vor jeder Auswahl und vor einer möglichen Member-Anmeldung verwendet.

    .PARAMETER MemberName
    Anzeigename aus einem vorhandenen Graph-Objekt oder, falls keiner vorliegt, der konfigurierte Member-FQDN.

    .PARAMETER MemberTenantFqdn
    Der primäre, konfigurierte FQDN des Member-Tenants.

    .PARAMETER MemberTenantId
    Die kanonisch aufgelöste Tenant-GUID oder leer bei ResolutionFailed.

    .PARAMETER Status
    Einer der Zustände AlreadyOnboarded, NotOnboarded, PendingOnboarding oder ResolutionFailed.

    .PARAMETER ActiveRelationshipCount
    Anzahl der ausschließlich über governedTenantId passend ermittelten aktiven Beziehungen.

    .PARAMETER PendingInitialRequestCount
    Anzahl gültiger, offener Initial-Requests für verwaltete Templates dieses Members.

    .PARAMETER InvitationId
    ID der gültigen oder zuletzt beobachteten Einladung, falls vorhanden.

    .PARAMETER InvitationStatus
    Valid, Expired oder None.

    .PARAMETER Reason
    Verständliche fachliche Begründung des Kandidatenstatus.

    .PARAMETER ErrorText
    Technischer Fehlertext bei ResolutionFailed; sonst $null.
    Der Kompatibilitätsalias Error bleibt für vorhandene Aufrufer erhalten.

    .PARAMETER Diagnostics
    Ausschließlich bereinigte, tokenfreie Diagnosehinweise.

    .OUTPUTS
    PSCustomObject mit dem verbindlichen Onboarding-Kandidatenvertrag.

    .NOTES
    Matchentscheidungen dürfen niemals aus Anzeigenamen oder FQDN-Textgleichheit statt governedTenantId abgeleitet werden.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $MemberName,

        [Parameter(Mandatory)]
        [string] $MemberTenantFqdn,

        [string] $MemberTenantId = '',

        [Parameter(Mandatory)]
        [ValidateSet('AlreadyOnboarded', 'NotOnboarded', 'PendingOnboarding', 'ResolutionFailed')]
        [string] $Status,

        [int] $ActiveRelationshipCount = 0,

        [int] $PendingInitialRequestCount = 0,

        [string] $InvitationId = '',

        [ValidateSet('Valid', 'Expired', 'None')]
        [string] $InvitationStatus = 'None',

        [string] $Reason = '',

        [Alias('Error')]
        [AllowNull()]
        [object] $ErrorText = $null,

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Diagnostics = @()
    )

    return [pscustomobject]@{
        MemberName               = $MemberName
        MemberTenantFqdn         = $MemberTenantFqdn
        MemberTenantId           = $MemberTenantId
        Status                   = $Status
        ActiveRelationshipCount = $ActiveRelationshipCount
        PendingInitialRequestCount = $PendingInitialRequestCount
        InvitationId             = $InvitationId
        InvitationStatus         = $InvitationStatus
        Reason                   = $Reason
        Error                    = $ErrorText
        Diagnostics              = @($Diagnostics)
    }
}

function New-GovernanceOnboardingResult {
    <#
    .SYNOPSIS
    Erstellt das feste, onboarding-spezifische Ergebnisobjekt eines ausgewählten Member-Tenants.

    .DESCRIPTION
    Diese reine Fabrikfunktion trennt den Initial-Handshake von Wartungsfeldern wie Stale, Orphan oder Terminated. Sie
    wird von Invoke-GovernanceTenantOnboarding für bereits onboardete, erfolgreiche, ausstehende, übersprungene und
    fehlgeschlagene Member verwendet. Sie ruft keine Microsoft-Graph-Ressource auf, enthält keine Tokens und ändert
    keinen Tenant-Zustand; Zeitzähler und sichere Diagnosehinweise werden ausschließlich lokal berechnet.

    .PARAMETER MemberName
    Anzeigename des Members oder der konfigurierte FQDN als sicherer Fallback.

    .PARAMETER MemberTenantFqdn
    Der konfigurierte Member-FQDN.

    .PARAMETER MemberTenantId
    Die kanonische Tenant-GUID, falls auflösbar.

    .PARAMETER Status
    Onboarded, AlreadyOnboarded, PendingOnboarding, Skipped oder Failed.

    .PARAMETER Reason
    Optionaler fachlicher Nicht-Fehler-Grund, insbesondere RolePropagationPending nach bewusst abgebrochener oder nicht
    interaktiver Token-Neuausstellung.

    .PARAMETER InvitationId
    Verwendete oder erzeugte Einladungs-ID.

    .PARAMETER InvitationCreated
    Kennzeichnet, dass während dieses Laufs eine Einladung erzeugt wurde.

    .PARAMETER InvitationReused
    Kennzeichnet, dass eine gültige Einladung unverändert wiederverwendet wurde.

    .PARAMETER TemplatesRequired
    Anzahl der für die initiale Beziehungserstellung erwarteten verwalteten Templates.

    .PARAMETER InitialRequestsFound
    Anzahl vor dem Lauf vorhandener, gültiger Initial-Requests.

    .PARAMETER InitialRequestsCreated
    Anzahl in diesem Lauf erzeugter Initial-Requests.

    .PARAMETER RequestsAccepted
    Anzahl bestätigter Initial-Request-Annahmen.

    .PARAMETER RequestsSkipped
    Anzahl vom Operator abgelehnter oder angehaltener Initial-Requests.

    .PARAMETER RequestsFailed
    Anzahl technisch fehlgeschlagener Request-Erstellungen oder -Annahmen.

    .PARAMETER RelationshipsExpected
    Anzahl erwarteter initialer aktiver Beziehungen.

    .PARAMETER RelationshipsVerified
    Anzahl final mit erwarteter Template-ID und Version geprüfter aktiver Beziehungen.

    .PARAMETER AuthenticationIdentity
    Sicherer Anzeigename des für diesen Member verwendeten Kontos; niemals Tokeninhalt.

    .PARAMETER StartedAt
    UTC-Startzeit des Member-Laufs.

    .PARAMETER CompletedAt
    UTC-Abschlusszeit des Member-Laufs.

    .PARAMETER Duration
    Optional übergebene Laufdauer; andernfalls CompletedAt minus StartedAt.

    .PARAMETER ErrorText
    Technischer Fehlertext für Failed oder $null bei fachlich gültigem Ergebnis.
    Der Kompatibilitätsalias Error bleibt für vorhandene Aufrufer erhalten.

    .PARAMETER Diagnostics
    Tokenfreie Diagnosedaten zum Tenant, der Operation und dem sicheren Identitätskontext.

    .OUTPUTS
    PSCustomObject mit dem verbindlichen Onboarding-Ergebnisvertrag ohne Wartungszähler.

    .NOTES
    Ein PendingOnboarding ist gültiger, unvollständiger Zustand und wird nur bei tatsächlich ausgeschaltetem oder
    abgelehntem Folgearbeitsschritt ohne technischen Fehler verwendet.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $MemberName,

        [Parameter(Mandatory)]
        [string] $MemberTenantFqdn,

        [string] $MemberTenantId = '',

        [Parameter(Mandatory)]
        [ValidateSet('Onboarded', 'AlreadyOnboarded', 'PendingOnboarding', 'Skipped', 'Failed')]
        [string] $Status,

        [string] $Reason = '',

        [string] $InvitationId = '',

        [bool] $InvitationCreated = $false,

        [bool] $InvitationReused = $false,

        [int] $TemplatesRequired = 0,

        [int] $InitialRequestsFound = 0,

        [int] $InitialRequestsCreated = 0,

        [int] $RequestsAccepted = 0,

        [int] $RequestsSkipped = 0,

        [int] $RequestsFailed = 0,

        [int] $RelationshipsExpected = 0,

        [int] $RelationshipsVerified = 0,

        [string] $AuthenticationIdentity = '',

        [AllowNull()]
        [object] $StartedAt = $null,

        [AllowNull()]
        [object] $CompletedAt = $null,

        [AllowNull()]
        [object] $Duration = $null,

        [Alias('Error')]
        [AllowNull()]
        [object] $ErrorText = $null,

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Diagnostics = @()
    )

    $started = if ($null -eq $StartedAt) { [DateTime]::UtcNow } else { [DateTime] $StartedAt }
    $completed = if ($null -eq $CompletedAt) { [DateTime]::UtcNow } else { [DateTime] $CompletedAt }
    $elapsed = if ($Duration -is [TimeSpan]) { [TimeSpan] $Duration } else { $completed - $started }

    return [pscustomobject]@{
        MemberName             = $MemberName
        MemberTenantFqdn       = $MemberTenantFqdn
        MemberTenantId         = $MemberTenantId
        Status                 = $Status
        Reason                 = $Reason
        InvitationId           = $InvitationId
        InvitationCreated      = $InvitationCreated
        InvitationReused       = $InvitationReused
        TemplatesRequired      = $TemplatesRequired
        InitialRequestsFound   = $InitialRequestsFound
        InitialRequestsCreated = $InitialRequestsCreated
        RequestsAccepted       = $RequestsAccepted
        RequestsSkipped        = $RequestsSkipped
        RequestsFailed         = $RequestsFailed
        RelationshipsExpected  = $RelationshipsExpected
        RelationshipsVerified  = $RelationshipsVerified
        AuthenticationIdentity = $AuthenticationIdentity
        StartedAt              = $started
        CompletedAt            = $completed
        Duration               = $elapsed
        Error                  = $ErrorText
        Diagnostics            = @($Diagnostics)
    }
}

function Get-GovernanceOnboardingMemberState {
    <#
    .SYNOPSIS
    Liest und klassifiziert den vollständigen Initial-Onboarding-Zustand genau eines konfigurierten Members.

    .DESCRIPTION
    Diese rein lesende Master001-Funktion löst den FQDN kanonisch auf, gleicht aktive Beziehungen ausschließlich über
    governedTenantId ab und trennt bereits onboardete Member vor jeder Template-Versionsprüfung. Nur ohne aktive
    Beziehung werden Gruppe, verwaltete Templates, gültige Einladungen und passende offene Initial-Requests gelesen.
    Dadurch bleibt ein fehlendes zusätzliches Template eines bereits onboardeten Members Wartungsarbeit und niemals
    Onboarding. Die Funktion gibt neben dem öffentlichen Kandidaten interne, unveränderte Zustandsdaten für die direkte
    Wiederverwendung im Onboarding-Plan zurück.

    .PARAMETER MasterSession
    Die aktive, rollenbereite Master001-Sitzung.

    .PARAMETER GoverningTenantFqdn
    Der FQDN von Master001 zur Konfigurationsprüfung.

    .PARAMETER ConfigurationPath
    Pfad oder Verzeichnis der Datei governanceRelationships.json.

    .PARAMETER MemberTenantFqdn
    Ein zuvor aus der Konfiguration ausgewählter Member-FQDN.

    .PARAMETER TenantGroup
    Bereits gelesene, normalisierte Gruppen aus Get-TenantGroupList.

    .PARAMETER TemplateByPrefix
    Cache der pro Präfix einmal aus Graph gelesenen verwalteten Templates.

    .OUTPUTS
    PSCustomObject mit Candidate sowie internen Templates, Invitations, PendingRequests und Relationships.

    .NOTES
    Führt nur GET-Aufrufe in Master001 aus; Anzeigenamen werden ausschließlich dargestellt und nie für Tenant-Matches
    verwendet. Ein aufgelöster Member muss sich zwingend von Master001 unterscheiden.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [string] $ConfigurationPath,

        [Parameter(Mandatory)]
        [string] $MemberTenantFqdn,

        [Parameter(Mandatory)]
        [object[]] $TenantGroup,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $TemplateByPrefix
    )

    Assert-SessionKind -Kind Master -Operation 'Get-GovernanceOnboardingMemberState'

    $memberTenantId = [string] (Resolve-GovernanceTenantId -Tenant $MemberTenantFqdn)
    $preflightError = Get-MemberPreflightError -MemberFqdn $MemberTenantFqdn -MemberTenantId $memberTenantId -MasterTenantId $MasterSession.TenantId

    if ($preflightError) {
        throw $preflightError
    }

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $allRelationships = @(Get-GovernanceRelationship -GovernedTenantId $memberTenantId -GoverningTenantId $MasterSession.TenantId)
    $memberRelationships = @(
        $allRelationships | Where-Object {
            [string]::Equals(
                [string] (Get-SafeProperty -InputObject $_ -Name 'governedTenantId'),
                $memberTenantId,
                $comparison
            )
        }
    )
    $activeRelationships = @(
        $memberRelationships | Where-Object {
            [string]::Equals(
                [string] (Get-SafeProperty -InputObject $_ -Name 'status'),
                'active',
                $comparison
            )
        }
    )
    $firstName = if ($activeRelationships.Count -gt 0) {
        [string] (Get-SafeProperty -InputObject $activeRelationships[0] -Name 'governedTenantName')
    }
    else {
        ''
    }

    if ([string]::IsNullOrWhiteSpace($firstName)) {
        $firstName = $MemberTenantFqdn
    }

    # Eine einzige aktive Beziehung beendet die Onboarding-Discovery; Template-Versionspflege gehört zu Option [5]/[6].
    if ($activeRelationships.Count -gt 0) {
        $candidate = New-GovernanceOnboardingCandidate -MemberName $firstName -MemberTenantFqdn $MemberTenantFqdn -MemberTenantId $memberTenantId -Status 'AlreadyOnboarded' -ActiveRelationshipCount $activeRelationships.Count -Reason 'Mindestens eine aktive Governance-Beziehung besteht; Beziehungs-Pflege ist kein Initial-Onboarding.' -Diagnostics @("governedTenantId=$memberTenantId", 'Aktive Beziehung(en) fachlich per Tenant-ID zugeordnet.')

        return [pscustomobject]@{
            Candidate       = $candidate
            Templates       = @()
            Invitations     = @()
            ValidInvitation = $null
            PendingRequests = @()
            Relationships   = $memberRelationships
            Group           = ''
            Prefix          = ''
        }
    }

    $assignment = Resolve-MemberTenantGroup -MemberFqdn $MemberTenantFqdn -MemberTenantId $memberTenantId -TenantGroup $TenantGroup -ConfigurationPath $ConfigurationPath

    if ($assignment.Error) {
        throw [string] $assignment.Error
    }

    $prefix = [string] $assignment.Prefix

    # Verwaltete Templates je Präfix nur einmal lesen; dieselbe Tenant-Gruppe darf mehrere Member umfassen.
    if (-not $TemplateByPrefix.Contains($prefix)) {
        $TemplateByPrefix[$prefix] = @(Get-ManagedTemplate -Prefix $prefix)
    }

    $templates = @($TemplateByPrefix[$prefix])

    if ($templates.Count -eq 0) {
        $templateFailure = (
            "Für die Tenant-Gruppe $($assignment.Group) (Präfix $prefix) wurden keine verwalteten Templates gefunden; " +
            'das Initial-Onboarding kann nicht zuverlässig geplant werden.'
        )
        $failedCandidateParameters = @{
            MemberName       = $MemberTenantFqdn
            MemberTenantFqdn = $MemberTenantFqdn
            MemberTenantId   = $memberTenantId
            Status           = 'ResolutionFailed'
            Reason           = 'Die Templates der Tenant-Gruppe des ausgewählten Members fehlen.'
            Error            = $templateFailure
            Diagnostics      = @(
                "governedTenantId=$memberTenantId"
                "Tenant-Gruppe=$($assignment.Group)"
                "Präfix=$prefix"
                'Erwartete Templates=0'
            )
        }
        $failedCandidate = New-GovernanceOnboardingCandidate @failedCandidateParameters

        return [pscustomobject]@{
            Candidate       = $failedCandidate
            Templates       = @()
            Invitations     = @()
            ValidInvitation = $null
            PendingRequests = @()
            Relationships   = $memberRelationships
            Group           = [string] $assignment.Group
            Prefix          = $prefix
        }
    }

    $allInvitations = @(Get-GovernanceInvitation -GoverningTenantId $MasterSession.TenantId -GovernedTenantId $memberTenantId)
    $now = [DateTime]::UtcNow
    $validInvitations = @(
        $allInvitations | Where-Object {
            $null -ne $_.ExpirationUtc -and $_.ExpirationUtc -gt $now
        } | Sort-Object -Property ExpirationUtc -Descending
    )
    $latestInvitation = @($allInvitations | Sort-Object -Property ExpirationUtc -Descending | Select-Object -First 1)
    $pendingRequests = @(Get-GovernanceRequest -Kind Master -GoverningTenantId $MasterSession.TenantId -GovernedTenantId $memberTenantId -PendingOnly)
    $templateIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($template in $templates) {
        $templateId = [string] $template.Id

        if ($templateId) {
            $null = $templateIds.Add($templateId)
        }
    }

    # Maintenance-Requests bleiben ausgeschlossen; ohne aktive Beziehung ist jeder passende PendingRequest initial.
    $initialPending = @(
        $pendingRequests | Where-Object {
            $templateIds.Contains([string] $_.PolicyId)
        }
    )
    $validInvitation = if ($validInvitations.Count -gt 0) { $validInvitations[0] } else { $null }
    $invitationId = ''
    $invitationStatus = 'None'

    if ($null -ne $validInvitation) {
        $invitationId = [string] $validInvitation.Id
        $invitationStatus = 'Valid'
    }
    elseif ($latestInvitation.Count -gt 0) {
        $invitationId = [string] $latestInvitation[0].Id
        $invitationStatus = 'Expired'
    }

    if ([string]::IsNullOrWhiteSpace($firstName) -and $null -ne $validInvitation) {
        $firstName = [string] $validInvitation.GovernedTenantName
    }

    if ([string]::IsNullOrWhiteSpace($firstName) -and $latestInvitation.Count -gt 0) {
        $firstName = [string] $latestInvitation[0].GovernedTenantName
    }

    if ([string]::IsNullOrWhiteSpace($firstName)) {
        $firstName = $MemberTenantFqdn
    }

    $status = if ($null -ne $validInvitation -or $initialPending.Count -gt 0) {
        'PendingOnboarding'
    }
    else {
        'NotOnboarded'
    }
    $reason = if ($status -eq 'PendingOnboarding') {
        "Keine aktive Beziehung; Einladung '$invitationStatus' und $($initialPending.Count) initiale Pending-Request(s) erlauben die Fortsetzung."
    }
    else {
        'Keine aktive Beziehung, keine gültige Einladung und kein passender offener Initial-Request.'
    }
    $candidate = New-GovernanceOnboardingCandidate -MemberName $firstName -MemberTenantFqdn $MemberTenantFqdn -MemberTenantId $memberTenantId -Status $status -PendingInitialRequestCount $initialPending.Count -InvitationId $invitationId -InvitationStatus $invitationStatus -Reason $reason -Diagnostics @("governedTenantId=$memberTenantId", "Tenant-Gruppe=$($assignment.Group)", "Präfix=$prefix", "Erwartete Templates=$($templates.Count)")

    return [pscustomobject]@{
        Candidate       = $candidate
        Templates       = $templates
        Invitations     = $allInvitations
        ValidInvitation = $validInvitation
        PendingRequests = $initialPending
        Relationships   = $memberRelationships
        Group           = [string] $assignment.Group
        Prefix          = $prefix
    }
}

function Find-GovernanceTenantOnboardingCandidate {
    <#
    .SYNOPSIS
    Ermittelt in Master001 für jeden konfigurierten Member den fachlichen Initial-Onboarding-Kandidatenstatus.

    .DESCRIPTION
    Diese schreibfreie Fokusfunktion lädt die konfigurierte Member-Liste, löst jeden Member-FQDN auf und gleicht aktive
    Beziehungen ausschließlich nach der kanonischen governedTenantId ab. Bereits onboardete Member werden vor
    Template-Versionsanalyse abgeschlossen. Nur ohne aktive Beziehung werden gültige Einladungen und für die
    Tenant-Gruppe passende Pending Requests als fortsetzbarer Initial-Onboarding-Zustand geprüft. Auflösungs- oder
    Member-spezifische Graph-Fehler werden als ResolutionFailed-Objekt zurückgegeben, damit andere Member weiterlaufen.

    .PARAMETER MasterSession
    Die aktive Master001-Sitzung.

    .PARAMETER GoverningTenantFqdn
    Der FQDN von Master001, zu dem die Konfiguration gehören muss.

    .PARAMETER ConfigurationPath
    Pfad oder Verzeichnis der governanceRelationships.json.

    .PARAMETER GovernedTenantFqdn
    Optionale Auswahl von genau oder mehreren konfigurierten FQDNs; leer bedeutet alle konfigurierten Member.

    .OUTPUTS
    PSCustomObject je ausgewähltem konfiguriertem Member im Schema von New-GovernanceOnboardingCandidate.

    .NOTES
    Niemals Member-Anmeldung, keine Einladung, kein Request, kein Beziehungs-PATCH und kein Termination-Aufruf. Dublette
    oder mehrdeutige Anzeigenamen haben keine Auswirkung; Matchschlüssel ist allein die Tenant-GUID.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [string] $ConfigurationPath,

        [string[]] $GovernedTenantFqdn = @()
    )

    Assert-SessionKind -Kind Master -Operation 'Find-GovernanceTenantOnboardingCandidate'

    $configuration = Read-GovernanceConfiguration -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
    $tenantGroups = @(Get-TenantGroupList -Configuration $configuration)
    $members = @(Get-GovernedTenantList -GovernedTenantFqdn $GovernedTenantFqdn -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn)
    $templateByPrefix = @{}

    foreach ($member in $members) {
        try {
            $stateParameters = @{
                MasterSession     = $MasterSession
                GoverningTenantFqdn = $GoverningTenantFqdn
                ConfigurationPath = $ConfigurationPath
                MemberTenantFqdn  = $member
                TenantGroup       = $tenantGroups
                TemplateByPrefix  = $templateByPrefix
            }
            $state = Get-GovernanceOnboardingMemberState @stateParameters
            $state.Candidate
        }
        catch {
            Register-GovernanceOperationError -ErrorRecord $_ -Tenant $member
            $friendly = Protect-SensitiveText -Value ([string] $_.Exception.Message)
            $diagnosticDetails = @(
                "MemberTenantFqdn=$member"
                "Operation=Find-GovernanceTenantOnboardingCandidate"
                $friendly
            )
            New-GovernanceOnboardingCandidate -MemberName $member -MemberTenantFqdn $member -Status 'ResolutionFailed' -Reason 'Der Initial-Onboarding-Zustand konnte nicht zuverlässig ermittelt werden.' -Error $friendly -Diagnostics $diagnosticDetails
        }
    }
}

function Get-GovernanceOnboardingPlan {
    <#
    .SYNOPSIS
    Revalidiert unmittelbar vor einem Onboarding-Schritt den Kandidaten- und Initial-Request-Zustand eines Members.

    .DESCRIPTION
    Diese Master001-Funktion wird nach der Auswahl und vor der ersten Member-Anmeldung erneut aufgerufen. Sie erzwingt,
    dass neu entstandene aktive Beziehungen als AlreadyOnboarded gestoppt werden, und liefert Templates, Einladung,
    Initial-Requests und Beziehungen für die eng begrenzte Initial-Handshake-Ausführung. Sie ruft keine
    Reconciliation-, Orphan-, Empty- oder Termination-Funktion und verändert keinen Zustand.

    .PARAMETER MasterSession
    Die aktive Master001-Sitzung.

    .PARAMETER GoverningTenantFqdn
    Der Master-FQDN zur Konfigurationsprüfung.

    .PARAMETER ConfigurationPath
    Pfad zur governanceRelationships.json.

    .PARAMETER MemberTenantFqdn
    Der einzelne ausgewählte, konfigurierte Member-FQDN.

    .PARAMETER TenantGroup
    Bereits normalisierte Konfigurationsgruppen.

    .PARAMETER TemplateByPrefix
    Präfix-Cache für die in diesem Batch einmal gelesenen Templates.

    .OUTPUTS
    Interner Onboarding-Plan aus Get-GovernanceOnboardingMemberState.

    .NOTES
    Diese zweite Lesung ist die verbindliche Sperre: Bei mindestens einer aktiven Beziehung startet kein Member-Login,
    keine Einladung und kein Initial-Request.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [string] $ConfigurationPath,

        [Parameter(Mandatory)]
        [string] $MemberTenantFqdn,

        [Parameter(Mandatory)]
        [object[]] $TenantGroup,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $TemplateByPrefix
    )

    $stateParameters = @{
        MasterSession       = $MasterSession
        GoverningTenantFqdn = $GoverningTenantFqdn
        ConfigurationPath   = $ConfigurationPath
        MemberTenantFqdn    = $MemberTenantFqdn
        TenantGroup         = $TenantGroup
        TemplateByPrefix    = $TemplateByPrefix
    }

    return Get-GovernanceOnboardingMemberState @stateParameters
}

function Get-OrCreateGovernanceInvitation {
    <#
    .SYNOPSIS
    Verwendet im Member eine vorhandene gültige Governance-Einladung oder erstellt sie nach Bestätigung neu.

    .DESCRIPTION
    Diese zustandsändernde Onboarding-Hilfsfunktion wiederholt ausschließlich Schritt 1 des Drei-Wege-Handshakes. Sie
    liest gültige Einladungen im aktiven Member-Kontext, bevorzugt eine vorhandene Einladung und ruft bei Fehlen
    New-GovernanceInvitation nur nach ShouldProcess-Freigabe auf. Es gibt keinen Reconciliation-, Request- oder
    Termination-Zweig. Die Master-Sichtbarkeit wird anschließend separat durch Confirm-GovernanceInvitation geprüft.

    .PARAMETER GoverningTenantId
    Kanonische Tenant-GUID von Master001.

    .PARAMETER GovernedTenantId
    Kanonische Tenant-GUID des Members.

    .PARAMETER KnownValidInvitation
    Optional bereits im Master gültig bestätigtes Einladungsobjekt, das bei nicht replizierter Member-Lesung nicht
    unnötig dupliziert wird.

    .OUTPUTS
    PSCustomObject mit Invitation, InvitationId, Created, Reused und Skipped.

    .NOTES
    Assert-InvitationsEnabled muss vor dem ersten Neuversand einmal in der Master-Sitzung erfolgreich geprüft worden
    sein. Die tatsächliche Schreiboperation bleibt New-GovernanceInvitation.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param(
        [Parameter(Mandatory)]
        [string] $GoverningTenantId,

        [Parameter(Mandatory)]
        [string] $GovernedTenantId,

        [AllowNull()]
        [object] $KnownValidInvitation = $null
    )

    Assert-SessionKind -Kind Member -Operation 'Get-OrCreateGovernanceInvitation'

    $valid = @(
        Get-GovernanceInvitation -GoverningTenantId $GoverningTenantId -GovernedTenantId $GovernedTenantId -ValidOnly
    )
    $existing = if ($valid.Count -gt 0) {
        $valid[0]
    }
    elseif ($null -ne $KnownValidInvitation) {
        $KnownValidInvitation
    }
    else {
        $null
    }

    if ($null -ne $existing) {
        return [pscustomobject]@{
            Invitation   = $existing
            InvitationId = [string] $existing.Id
            Created      = $false
            Reused       = $true
            Skipped      = $false
        }
    }

    if (-not $PSCmdlet.ShouldProcess($GovernedTenantId, "Governance-Einladung an $GoverningTenantId senden")) {
        return [pscustomobject]@{
            Invitation   = $null
            InvitationId = ''
            Created      = $false
            Reused       = $false
            Skipped      = $true
        }
    }

    $created = New-GovernanceInvitation -GoverningTenantId $GoverningTenantId

    return [pscustomobject]@{
        Invitation   = $created
        InvitationId = [string] $created.Id
        Created      = $true
        Reused       = $false
        Skipped      = $false
    }
}

function New-GovernanceInitialRequest {
    <#
    .SYNOPSIS
    Erzeugt ausschließlich noch fehlende Initial-Requests eines Members ohne aktive Governance-Beziehung.

    .DESCRIPTION
    Diese zustandsändernde Master001-Hilfsfunktion ordnet vorhandene Pending Requests per Policy-ID den erwarteten
    verwalteten Templates zu. Bereits vorhandene Initial-Requests werden nicht erneut erstellt. Nur Templates ohne
    passenden Pending Request bilden Work-Einträge mit Kind Initial. Die tatsächliche POST-Logik und Duplikatbehandlung
    bleiben unverändert in Invoke-RequestCreation und New-GovernanceRequest. Stale-, Orphan- und Empty-Logik ist nicht
    aufrufbar.

    .PARAMETER RequiredTemplate
    Vollständige Liste der für den Initial-Handshake erwarteten verwalteten Templates.

    .PARAMETER ExistingPendingRequest
    Bereits in Master001 gültig ermittelte Pending-Requests dieses Members.

    .PARAMETER MasterTenantId
    Kanonische Tenant-GUID von Master001.

    .PARAMETER MemberTenantId
    Kanonische Tenant-GUID des Members.

    .PARAMETER MemberFqdn
    Member-FQDN für Diagnose- und Statusmeldungen.

    .OUTPUTS
    PSCustomObject mit Sent, InitialRequestsFound, Created, Current, FailedCount und Problems.

    .NOTES
    Darf nur aus einem zuvor verifizierten NotOnboarded- oder PendingOnboarding-Plan ohne aktive Beziehung aufgerufen
    werden. Work enthält niemals Stale-Beziehungen.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $RequiredTemplate,

        [AllowEmptyCollection()]
        [object[]] $ExistingPendingRequest = @(),

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [string] $MemberFqdn
    )

    Assert-SessionKind -Kind Master -Operation 'New-GovernanceInitialRequest'

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $templates = @($RequiredTemplate)
    $existingRequests = @($ExistingPendingRequest)
    $existingSent = [System.Collections.Generic.List[object]]::new()
    $coveredTemplateIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    # Jeden vorhandenen Initial-Request genau dem erwarteten Template zuordnen und niemals duplizieren.
    foreach ($request in $existingRequests) {
        $matchingTemplate = @(
            $templates | Where-Object {
                [string]::Equals([string] $_.Id, [string] $request.PolicyId, $comparison)
            }
        ) | Select-Object -First 1

        if ($null -eq $matchingTemplate) {
            continue
        }

        $null = $coveredTemplateIds.Add([string] $matchingTemplate.Id)
        $existingSent.Add([pscustomobject]@{
                Template  = $matchingTemplate
                Kind      = 'Initial'
                RequestId = [string] $request.Id
                Request   = $request
            })
    }

    $work = @(
        foreach ($template in $templates) {
            if (-not $coveredTemplateIds.Contains([string] $template.Id)) {
                [pscustomobject]@{
                    Template     = $template
                    Kind         = 'Initial'
                    Relationship = $null
                }
            }
        }
    )
    $creation = if ($work.Count -gt 0) {
        $creationParameters = @{
            Work           = $work
            MasterTenantId = $MasterTenantId
            MemberTenantId = $MemberTenantId
            MemberFqdn     = $MemberFqdn
        }
        Invoke-RequestCreation @creationParameters
    }
    else {
        [pscustomobject]@{
            Sent        = @()
            Current     = 0
            FailedCount = 0
            Problems    = @()
        }
    }

    return [pscustomobject]@{
        Sent                 = @($existingSent.ToArray()) + @($creation.Sent)
        InitialRequestsFound = $existingRequests.Count
        Created              = @($creation.Sent).Count
        Current              = [int] $creation.Current
        FailedCount          = [int] $creation.FailedCount
        Problems             = @($creation.Problems)
        Work                 = $work
    }
}

function Invoke-GovernanceInitialRequestAcceptance {
    <#
    .SYNOPSIS
    Nimmt initiale Governance Requests im Member einzeln an und verifiziert die erwarteten Beziehungen im Master.

    .DESCRIPTION
    Diese Fachfunktion verwendet ausschließlich den bereits vorhandenen Annahme- und Verifikationspfad:
    Invoke-RequestAcceptance mit seinen J/A/N/K/S/?-Entscheidungen und Confirm-AcceptedRelationship mit Template-ID und
    Version. Sie wird nur für NotOnboarded- oder PendingOnboarding-Pläne aufgerufen. Orphan-, Empty-, Stale- und
    Termination-Logik ist in dieser Funktion weder erreichbar noch aufrufbar.

    .PARAMETER MemberSession
    Die aktive, rollenbereite Member-Sitzung.

    .PARAMETER MasterSession
    Die aktive Master001-Sitzung.

    .PARAMETER Sent
    Bestehende und neu erzeugte Initial-Request-Einträge.

    .PARAMETER TimeoutSeconds
    Maximale Propagationswartezeit für Member und Master.

    .OUTPUTS
    PSCustomObject mit Acceptance, Accepted, Skipped, Failed, Verified und Unverified.

    .NOTES
    Die Annahme erfolgt ausschließlich im Member über PATCH status = accepted; die fachliche Erfolgskontrolle ist die
    aktive Beziehung mit erwarteter Template-ID und Version in Master001.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MemberSession,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [AllowEmptyCollection()]
        [object[]] $Sent = @(),

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-SessionKind -Kind Member -Operation 'Invoke-GovernanceInitialRequestAcceptance'
    $null = Assert-SessionLifetime -Session $MemberSession -MinimumMinutes $script:Phase2MinimumMinutes
    $null = Assert-SessionLifetime -Session $MasterSession -MinimumMinutes $script:Phase2MinimumMinutes

    $entries = @($Sent)

    if ($entries.Count -eq 0) {
        return [pscustomobject]@{
            Acceptance = [pscustomobject]@{ Accepted = @(); Skipped = @(); Failed = @(); Pending = 0; Stopped = $false; Problems = @() }
            Accepted   = @()
            Skipped    = @()
            Failed     = @()
            Verified   = @()
            Unverified = @()
        }
    }

    $acceptanceParameters = @{
        Sent           = $entries
        MasterTenantId = [string] $MasterSession.TenantId
        MemberTenantId = [string] $MemberSession.TenantId
        MemberFqdn     = [string] $MemberSession.TenantFqdn
        TimeoutSeconds = $TimeoutSeconds
    }
    $acceptance = Invoke-RequestAcceptance @acceptanceParameters
    $accepted = @($acceptance.Accepted)
    $verified = @()
    $unverified = @()

    if ($accepted.Count -gt 0) {
        $confirmationParameters = @{
            Accepted       = $accepted
            MasterTenantId = [string] $MasterSession.TenantId
            MemberTenantId = [string] $MemberSession.TenantId
            TimeoutSeconds = $TimeoutSeconds
        }
        $confirmation = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
            Confirm-AcceptedRelationship @confirmationParameters
        }
        $verified = @($confirmation.Verified)
        $unverified = @($confirmation.Unverified)
    }

    return [pscustomobject]@{
        Acceptance = $acceptance
        Accepted   = $accepted
        Skipped    = @($acceptance.Skipped)
        Failed     = @($acceptance.Failed)
        Verified   = $verified
        Unverified = $unverified
    }
}

function Test-GovernanceOnboardingResult {
    <#
    .SYNOPSIS
    Prüft final in Master001 alle erwarteten initialen Governance-Beziehungen nach Template-ID und Version.

    .DESCRIPTION
    Diese schreibfreie Verifikationsfunktion liest die aktiven Beziehungen des Members erneut und ordnet jedes erwartete
    verwaltete Template über Find-ActiveRelationship zu. Sie bewertet keine Stale-Version als Updateauftrag, sondern
    ausschließlich die Vollständigkeit des initialen Onboardings. Ergebnis ist vollständig, sobald zu jedem erwarteten
    Template eine aktive Beziehung mit exakt erwarteter Snapshot-Version vorhanden ist.

    .PARAMETER MasterTenantId
    Kanonische Tenant-GUID von Master001.

    .PARAMETER MemberTenantId
    Kanonische Tenant-GUID des Members.

    .PARAMETER RequiredTemplate
    Alle verwalteten Templates, die nach dem Initial-Handshake aktive Beziehungen besitzen müssen.

    .PARAMETER Accepted
    Angenommene Initial-Requests mit ihrer Snapshot-Version. Existiert ein Eintrag, ist diese bei einem vorab vorhandenen
    Pending Request maßgebliche Initial-Version; eine spätere Template-Version ist Beziehungspflege, nicht Onboarding.

    .OUTPUTS
    PSCustomObject mit Complete, Relationships, Expected, Verified und Missing.

    .NOTES
    Der Aufruf muss in der Master001-Sitzung erfolgen. Die Funktion verändert keine Beziehung und ruft keine
    Termination- oder Reconciliation-Funktion auf.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $RequiredTemplate,

        [AllowEmptyCollection()]
        [object[]] $Accepted = @()
    )

    Assert-SessionKind -Kind Master -Operation 'Test-GovernanceOnboardingResult'

    $relationships = @(Get-GovernanceRelationship -GovernedTenantId $MemberTenantId -GoverningTenantId $MasterTenantId)
    $verified = [System.Collections.Generic.List[object]]::new()
    $missing = [System.Collections.Generic.List[object]]::new()
    $acceptedVersionByPolicyId = @{}

    foreach ($acceptedEntry in @($Accepted)) {
        $policyId = [string] (Get-SafeProperty -InputObject (Get-SafeProperty -InputObject $acceptedEntry -Name 'Template') -Name 'Id')

        if ($policyId) {
            $acceptedVersionByPolicyId[$policyId] = Get-SafeProperty -InputObject $acceptedEntry -Name 'ExpectedVersion'
        }
    }

    # Jedes Initial-Template unabhängig anhand ID und exakter Version gegen die aktiven Beziehungen prüfen.
    foreach ($template in @($RequiredTemplate)) {
        $policyId = [string] $template.Id
        $expectedVersion = if ($acceptedVersionByPolicyId.ContainsKey($policyId)) {
            $acceptedVersionByPolicyId[$policyId]
        }
        else {
            $template.Version
        }
        $matchParameters = @{
            Relationship    = $relationships
            PolicyId        = $policyId
            ExpectedVersion = $expectedVersion
        }
        $relationship = Find-ActiveRelationship @matchParameters

        if ($null -ne $relationship) {
            $verified.Add([pscustomobject]@{
                    Template     = $template
                    Relationship = $relationship
                })
        }
        else {
            $missing.Add($template)
        }
    }

    return [pscustomobject]@{
        Complete      = ($missing.Count -eq 0)
        Relationships = $relationships
        Expected      = @($RequiredTemplate)
        Verified      = $verified.ToArray()
        Missing       = $missing.ToArray()
    }
}

function ConvertTo-GovernanceOnboardingCandidateResult {
    <#
    .SYNOPSIS
    Überführt nicht auszuführende Discovery-Kandidaten in das verbindliche Onboarding-Ergebnis-Schema.

    .DESCRIPTION
    Diese lokale Konvertierungsfunktion wird für AlreadyOnboarded- und ResolutionFailed-Kandidaten verwendet, damit das
    Toolkit auch bei ausgelassener Member-Anmeldung strukturierte Ergebnisse liefern kann. AlreadyOnboarded ist ein
    erfolgreicher No-change-Zustand ohne Error; ResolutionFailed wird als Failed ohne Mutation abgebildet. Sie ruft weder
    AzureApiEngine noch Microsoft Graph auf und verändert keinen Kandidaten.

    .PARAMETER Candidate
    Ein Kandidatenobjekt aus Find-GovernanceTenantOnboardingCandidate.

    .OUTPUTS
    New-GovernanceOnboardingResult-Objekt oder eine klare Ausnahme für einen ausführbaren Kandidatenstatus.

    .NOTES
    NotOnboarded und PendingOnboarding müssen weiterhin durch Invoke-GovernanceTenantOnboardingBatch verarbeitet werden;
    ihre fehlende Ausführung darf nicht fälschlich als AlreadyOnboarded dargestellt werden.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Candidate
    )

    switch ([string] $Candidate.Status) {
        'AlreadyOnboarded' {
            return New-GovernanceOnboardingResult -MemberName ([string] $Candidate.MemberName) -MemberTenantFqdn ([string] $Candidate.MemberTenantFqdn) -MemberTenantId ([string] $Candidate.MemberTenantId) -Status 'AlreadyOnboarded' -RelationshipsExpected 0 -RelationshipsVerified ([int] $Candidate.ActiveRelationshipCount) -StartedAt ([DateTime]::UtcNow) -CompletedAt ([DateTime]::UtcNow) -Diagnostics @($Candidate.Diagnostics)
        }
        'ResolutionFailed' {
            return New-GovernanceOnboardingResult -MemberName ([string] $Candidate.MemberName) -MemberTenantFqdn ([string] $Candidate.MemberTenantFqdn) -MemberTenantId ([string] $Candidate.MemberTenantId) -Status 'Failed' -Error $Candidate.Error -StartedAt ([DateTime]::UtcNow) -CompletedAt ([DateTime]::UtcNow) -Diagnostics @($Candidate.Diagnostics)
        }
        default {
            throw "Kandidatenstatus '$($Candidate.Status)' darf nicht ohne Onboarding-Ausführung konvertiert werden."
        }
    }
}

function Invoke-GovernanceTenantOnboardingBatch {
    <#
    .SYNOPSIS
    Führt für ausgewählte konfigurierte Member ausschließlich den Initial-Handshake bis zur verifizierten aktiven Beziehung aus.

    .DESCRIPTION
    Diese Orchestrierungsfunktion ist der einzige Fachpfad des neuen Menüpunktes [1]. Sie revalidiert je Member die
    kanonische Tenant-ID und fordert zuvor bereits onboardete Member nicht nochmals an. Ohne aktive Beziehung verwendet
    sie vorhandene oder neue Einladungen, erzeugt nur fehlende Initial-Requests, übergibt ausschließlich diese Requests
    an die bestehende Member-Annahme und verifiziert jeden erwarteten Template-Snapshot in Master001. Sie ruft nie
    Get-ReconciliationPlan, Invoke-MemberPhase2, Stale-Logik oder Termination auf. Member-Sitzungen bleiben über den
    bestehenden Invoke-MemberGovernanceOperation-Pfad und AzureApiEngine-Kontexte getrennt.

    .PARAMETER MasterSession
    Die aktive Master001-Sitzung des Toolkits oder Direktaufrufs.

    .PARAMETER Engine
    Die gemeinsam verwendete AzureApiEngine.

    .PARAMETER GoverningTenantFqdn
    Der Master-FQDN.

    .PARAMETER ConfigurationPath
    Pfad zur governanceRelationships.json.

    .PARAMETER GovernedTenantFqdn
    Ausgewählte konfigurierte Member-FQDNs; leer bedeutet alle konfigurierten Member.

    .PARAMETER RoleActivationDurationMinutes
    Veralteter Kompatibilitätsparameter. Bei expliziter Übergabe wird ausschließlich 120 Minuten akzeptiert;
    die PIM-Aktivierung verwendet immer den zentralen Atruvia-Standard von genau zwei Stunden.
    .PARAMETER RoleActivationJustification
    PIM-Begründung für Master-/Member-Aktivierungen.

    .PARAMETER RoleActivationTicketNumber
    Optionale PIM-Ticketnummer.

    .PARAMETER RoleActivationTicketSystem
    Optionales PIM-Ticketsystem.

    .PARAMETER RenewExpiringRole
    Erlaubt die bestehende PIM-Erneuerungslogik.

    .PARAMETER TimeoutSeconds
    Maximale PIM-, Propagations- und Verifikationswartezeit.

    .OUTPUTS
    Ein New-GovernanceOnboardingResult-Objekt je angefordertem Member.

    .NOTES
    Tenantübergreifende Konten werden ausschließlich nach target-tenant tid und denselben Sicherheitsprüfungen der
    vorhandenen Authentifizierung behandelt. AlreadyOnboarded führt weder Member-Anmeldung noch Mutation aus.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param(
        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object] $Engine,

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [string] $ConfigurationPath,

        [string[]] $GovernedTenantFqdn = @(),

        [ValidateRange(120, 120)]
        [int] $RoleActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [switch] $RenewExpiringRole,

        [Parameter(Mandatory)]
        [ValidateRange(1, 14400)]
        [int] $TimeoutSeconds
    )

    Assert-SessionKind -Kind Master -Operation 'Invoke-GovernanceTenantOnboardingBatch'

    $configuration = Read-GovernanceConfiguration -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
    $tenantGroups = @(Get-TenantGroupList -Configuration $configuration)
    $selectedMembers = @(Get-GovernedTenantList -GovernedTenantFqdn $GovernedTenantFqdn -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn)
    $templateByPrefix = @{}

    foreach ($memberFqdn in $selectedMembers) {
        $startedAt = [DateTime]::UtcNow
        $candidate = $null

        try {
            # Kandidat unmittelbar vor jeglicher Anmeldung und Mutation erneut lesen; Active beendet Option [1].
            $planParameters = @{
                MasterSession       = $MasterSession
                GoverningTenantFqdn = $GoverningTenantFqdn
                ConfigurationPath   = $ConfigurationPath
                MemberTenantFqdn    = $memberFqdn
                TenantGroup         = $tenantGroups
                TemplateByPrefix    = $templateByPrefix
            }
            $plan = Get-GovernanceOnboardingPlan @planParameters
            $candidate = $plan.Candidate

            if ($candidate.Status -eq 'AlreadyOnboarded') {
                Write-GovernanceAlreadyOnboarded -Member $candidate.MemberTenantFqdn -ActiveRelationshipCount $candidate.ActiveRelationshipCount
                $completedAt = [DateTime]::UtcNow
                New-GovernanceOnboardingResult -MemberName $candidate.MemberName -MemberTenantFqdn $candidate.MemberTenantFqdn -MemberTenantId $candidate.MemberTenantId -Status 'AlreadyOnboarded' -TemplatesRequired 0 -InitialRequestsFound 0 -RelationshipsExpected 0 -RelationshipsVerified $candidate.ActiveRelationshipCount -StartedAt $startedAt -CompletedAt $completedAt -Diagnostics $candidate.Diagnostics
                continue
            }

            if ($candidate.Status -eq 'ResolutionFailed') {
                $completedAt = [DateTime]::UtcNow
                New-GovernanceOnboardingResult -MemberName $candidate.MemberName -MemberTenantFqdn $candidate.MemberTenantFqdn -MemberTenantId $candidate.MemberTenantId -Status 'Failed' -StartedAt $startedAt -CompletedAt $completedAt -Error $candidate.Error -Diagnostics $candidate.Diagnostics
                continue
            }

            if ($WhatIfPreference) {
                $templateCount = @($plan.Templates).Count
                Write-Log -Message (
                    "WhatIf: ${memberFqdn}: $templateCount initiale Template-Beziehung(en) würden nach " +
                    'Einladungsprüfung, Request-Erstellung, expliziter Annahme und Master-Verifikation verarbeitet; ' +
                    'es wird nichts geschrieben.'
                )
                $completedAt = [DateTime]::UtcNow
                New-GovernanceOnboardingResult -MemberName $candidate.MemberName -MemberTenantFqdn $candidate.MemberTenantFqdn -MemberTenantId $candidate.MemberTenantId -Status 'Skipped' -InvitationId $candidate.InvitationId -InvitationReused ($candidate.InvitationStatus -eq 'Valid') -TemplatesRequired @($plan.Templates).Count -InitialRequestsFound @($plan.PendingRequests).Count -RelationshipsExpected @($plan.Templates).Count -StartedAt $startedAt -CompletedAt $completedAt -Diagnostics @($candidate.Diagnostics + "WhatIf; keine Member-Anmeldung und keine Mutation.")
                continue
            }

            $pendingPolicyIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

            foreach ($pendingRequest in @($plan.PendingRequests)) {
                $null = $pendingPolicyIds.Add([string] $pendingRequest.PolicyId)
            }

            $hasUncoveredTemplate = @(
                $plan.Templates | Where-Object {
                    -not $pendingPolicyIds.Contains([string] $_.Id)
                }
            ).Count -gt 0
            $requiresNewInvitation = (
                $null -eq $plan.ValidInvitation -and
                $hasUncoveredTemplate
            )

            # Die Master-Einstellung nur lesen, wenn tatsächlich eine neue Einladung versendet werden könnte.
            if ($requiresNewInvitation) {
                Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                    $null = Assert-InvitationsEnabled
                }
            }

            $memberOperationParameters = @{
                MasterSession               = $MasterSession
                Engine                      = $Engine
                GovernedTenantFqdn          = $memberFqdn
                AccessCapability            = 'RequestAcceptance'
                RoleActivationJustification = $RoleActivationJustification
                RoleActivationTicketNumber  = $RoleActivationTicketNumber
                RoleActivationTicketSystem  = $RoleActivationTicketSystem
                RenewExpiringRole           = [bool] $RenewExpiringRole
                TimeoutSeconds              = $TimeoutSeconds
                Operation                   = {
                    param($memberSession)

                    # Nach der möglicherweise längeren Member-Anmeldung erneut prüfen: eine parallele aktive Beziehung
                    # beendet die Onboarding-Operation und darf niemals in Pflege- oder Terminierungslogik kippen.
                    $activeNow = @(
                        Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                            $relationships = @(Get-GovernanceRelationship -GovernedTenantId $memberSession.TenantId -GoverningTenantId $MasterSession.TenantId)
                            @(
                                $relationships | Where-Object {
                                    [string]::Equals(
                                        [string] (Get-SafeProperty -InputObject $_ -Name 'governedTenantId'),
                                        [string] $memberSession.TenantId,
                                        [System.StringComparison]::OrdinalIgnoreCase
                                    ) -and
                                    [string]::Equals(
                                        [string] (Get-SafeProperty -InputObject $_ -Name 'status'),
                                        'active',
                                        [System.StringComparison]::OrdinalIgnoreCase
                                    )
                                }
                            )
                        }
                    )

                    if ($activeNow.Count -gt 0) {
                        return [pscustomobject]@{
                            Outcome             = 'AlreadyOnboarded'
                            ActiveCount         = $activeNow.Count
                            AuthenticationIdentity = [string] $memberSession.Account
                            InvitationId        = [string] $candidate.InvitationId
                            InvitationCreated   = $false
                            InvitationReused    = $false
                            Problems            = @()
                        }
                    }

                    $invitationId = [string] $candidate.InvitationId
                    $invitationCreated = $false
                    $invitationReused = $false

                    # Eine gültige Einladung wird wiederverwendet. Fehlt sie und decken vorhandene Pending-Requests
                    # nicht sämtliche erwarteten Templates ab, muss die Einladung vor neuen Initial-Requests nach
                    # ShouldProcess-Freigabe erzeugt oder im Member wiedergefunden werden.
                    if ($null -ne $plan.ValidInvitation) {
                        $invitationId = [string] $plan.ValidInvitation.Id
                        $invitationReused = $true
                    }
                    elseif ($requiresNewInvitation) {
                        $invitation = Get-OrCreateGovernanceInvitation -GoverningTenantId $MasterSession.TenantId -GovernedTenantId $memberSession.TenantId

                        if ($invitation.Skipped) {
                            return [pscustomobject]@{
                                Outcome                = 'Skipped'
                                AuthenticationIdentity = [string] $memberSession.Account
                                InvitationId           = ''
                                InvitationCreated      = $false
                                InvitationReused       = $false
                                Problems               = @()
                            }
                        }

                        $invitationId = [string] $invitation.InvitationId
                        $invitationCreated = [bool] $invitation.Created
                        $invitationReused = [bool] $invitation.Reused
                    }

                    if ($invitationId) {
                        $confirmation = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                            Confirm-GovernanceInvitation -MasterTenantId $MasterSession.TenantId -MemberTenantId $memberSession.TenantId -ExpectedInvitationId $invitationId -TimeoutSeconds $TimeoutSeconds
                        }

                        if ($null -eq $confirmation) {
                            throw 'Die Initial-Einladung ist nach dem Wartezeitlimit in Master001 nicht gültig sichtbar.'
                        }

                        $invitationId = [string] $confirmation.Id
                    }

                    $initialRequest = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                        New-GovernanceInitialRequest -RequiredTemplate @($plan.Templates) -ExistingPendingRequest @($plan.PendingRequests) -MasterTenantId $MasterSession.TenantId -MemberTenantId $memberSession.TenantId -MemberFqdn $memberSession.TenantFqdn
                    }
                    $acceptance = Invoke-GovernanceInitialRequestAcceptance -MemberSession $memberSession -MasterSession $MasterSession -Sent @($initialRequest.Sent) -TimeoutSeconds $TimeoutSeconds
                    $verification = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                        Test-GovernanceOnboardingResult -MasterTenantId $MasterSession.TenantId -MemberTenantId $memberSession.TenantId -RequiredTemplate @($plan.Templates) -Accepted @($acceptance.Accepted)
                    }

                    return [pscustomobject]@{
                        Outcome                = 'Completed'
                        AuthenticationIdentity = [string] $memberSession.Account
                        InvitationId           = $invitationId
                        InvitationCreated      = $invitationCreated
                        InvitationReused       = $invitationReused
                        InitialRequest         = $initialRequest
                        Acceptance             = $acceptance
                        Verification           = $verification
                        Problems               = @($initialRequest.Problems) + @($acceptance.Acceptance.Problems)
                    }
                }
            }

            $outcome = Invoke-MemberGovernanceOperation @memberOperationParameters

            if ($null -eq $outcome -or [string] $outcome.Outcome -eq 'Skipped') {
                $completedAt = [DateTime]::UtcNow
                New-GovernanceOnboardingResult -MemberName $candidate.MemberName -MemberTenantFqdn $candidate.MemberTenantFqdn -MemberTenantId $candidate.MemberTenantId -Status 'Skipped' -InvitationId ([string] (Get-SafeProperty -InputObject $outcome -Name 'InvitationId')) -TemplatesRequired @($plan.Templates).Count -InitialRequestsFound @($plan.PendingRequests).Count -RelationshipsExpected @($plan.Templates).Count -AuthenticationIdentity ([string] (Get-SafeProperty -InputObject $outcome -Name 'AuthenticationIdentity')) -StartedAt $startedAt -CompletedAt $completedAt -Diagnostics @("Initial-Onboarding übersprungen; kein technischer Fehler.")
                continue
            }

            if ([string] $outcome.Outcome -eq 'AlreadyOnboarded') {
                Write-GovernanceAlreadyOnboarded -Member $candidate.MemberTenantFqdn -ActiveRelationshipCount ([int] $outcome.ActiveCount)
                $completedAt = [DateTime]::UtcNow
                New-GovernanceOnboardingResult -MemberName $candidate.MemberName -MemberTenantFqdn $candidate.MemberTenantFqdn -MemberTenantId $candidate.MemberTenantId -Status 'AlreadyOnboarded' -InvitationId ([string] $outcome.InvitationId) -TemplatesRequired @($plan.Templates).Count -RelationshipsExpected @($plan.Templates).Count -RelationshipsVerified ([int] $outcome.ActiveCount) -AuthenticationIdentity ([string] $outcome.AuthenticationIdentity) -StartedAt $startedAt -CompletedAt $completedAt -Diagnostics @('Zwischen Discovery und erster Mutation wurde eine aktive Beziehung erkannt.')
                continue
            }

            $initialRequest = $outcome.InitialRequest
            $acceptance = $outcome.Acceptance
            $verification = $outcome.Verification
            $problems = [System.Collections.Generic.List[string]]::new()

            foreach ($problem in @($outcome.Problems)) {
                if (-not [string]::IsNullOrWhiteSpace([string] $problem)) {
                    $problems.Add([string] $problem)
                }
            }

            if ([int] $initialRequest.FailedCount -gt 0) {
                $problems.Add("$($initialRequest.FailedCount) Initial-Request(s) konnten nicht angelegt werden.")
            }

            if (@($acceptance.Unverified).Count -gt 0) {
                $problems.Add("$(@($acceptance.Unverified).Count) angenommene Initial-Request(s) konnten nicht als aktive Beziehung verifiziert werden.")
            }

            $requestsFailed = [int] $initialRequest.FailedCount + @($acceptance.Failed).Count
            $requestsSkipped = @($acceptance.Skipped).Count
            $completedAt = [DateTime]::UtcNow
            $resultStatus = if ($requestsFailed -gt 0 -or $problems.Count -gt 0) {
                'Failed'
            }
            elseif ([bool] $verification.Complete) {
                'Onboarded'
            }
            else {
                'PendingOnboarding'
            }
            $errorText = if ($resultStatus -eq 'Failed') { Protect-SensitiveText -Value ($problems -join ' ') } else { $null }
            $diagnostics = [System.Collections.Generic.List[string]]::new()

            foreach ($diagnosticItem in @($candidate.Diagnostics)) {
                $diagnostics.Add([string] $diagnosticItem)
            }

            if (@($verification.Missing).Count -gt 0) {
                $diagnostics.Add(
                    "Nicht verifizierte Template-IDs=$(@($verification.Missing | ForEach-Object { [string] $_.Id }) -join ',')"
                )
            }

            New-GovernanceOnboardingResult -MemberName $candidate.MemberName -MemberTenantFqdn $candidate.MemberTenantFqdn -MemberTenantId $candidate.MemberTenantId -Status $resultStatus -InvitationId ([string] $outcome.InvitationId) -InvitationCreated ([bool] $outcome.InvitationCreated) -InvitationReused ([bool] $outcome.InvitationReused) -TemplatesRequired @($plan.Templates).Count -InitialRequestsFound ([int] $initialRequest.InitialRequestsFound) -InitialRequestsCreated ([int] $initialRequest.Created) -RequestsAccepted @($acceptance.Accepted).Count -RequestsSkipped $requestsSkipped -RequestsFailed $requestsFailed -RelationshipsExpected @($plan.Templates).Count -RelationshipsVerified @($verification.Verified).Count -AuthenticationIdentity ([string] $outcome.AuthenticationIdentity) -StartedAt $startedAt -CompletedAt $completedAt -Error $errorText -Diagnostics $diagnostics.ToArray()
        }
        catch {
            $propagationPending = (
                $null -ne $_.Exception.Data -and
                $_.Exception.Data.Contains('GovernanceRolePropagationPending') -and
                [bool] $_.Exception.Data['GovernanceRolePropagationPending']
            )

            if ($propagationPending) {
                $memberName = if ($null -ne $candidate) { [string] $candidate.MemberName } else { $memberFqdn }
                $memberId = if ($null -ne $candidate) { [string] $candidate.MemberTenantId } else { '' }
                $propagationMetadata = if ($_.Exception.Data.Contains('GovernanceTokenMetadata')) {
                    $_.Exception.Data['GovernanceTokenMetadata']
                }
                else {
                    $null
                }
                $reason = if ($_.Exception.Data.Contains('GovernanceReason')) {
                    [string] $_.Exception.Data['GovernanceReason']
                }
                else {
                    'RolePropagationPending'
                }
                $completedAt = [DateTime]::UtcNow
                New-GovernanceOnboardingResult -MemberName $memberName -MemberTenantFqdn $memberFqdn -MemberTenantId $memberId -Status 'PendingOnboarding' -Reason $reason -InvitationId ([string] (Get-SafeProperty -InputObject $candidate -Name 'InvitationId')) -TemplatesRequired @(Get-SafeArray -InputObject $plan -Name 'Templates').Count -InitialRequestsFound @(Get-SafeArray -InputObject $plan -Name 'PendingRequests').Count -RelationshipsExpected @(Get-SafeArray -InputObject $plan -Name 'Templates').Count -AuthenticationIdentity ([string] (Get-SafeProperty -InputObject $propagationMetadata -Name 'Account')) -StartedAt $startedAt -CompletedAt $completedAt -Diagnostics @($propagationMetadata)
                continue
            }

            Register-GovernanceOperationError -ErrorRecord $_ -Tenant $memberFqdn
            $failure = if ($null -ne $_.Exception.Data -and $_.Exception.Data.Contains('GovernanceFriendlyMessage')) {
                Protect-SensitiveText -Value ([string] $_.Exception.Data['GovernanceFriendlyMessage'])
            }
            else {
                Protect-SensitiveText -Value (
                    Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MemberForbiddenMessage
                )
            }
            $memberName = if ($null -ne $candidate) { [string] $candidate.MemberName } else { $memberFqdn }
            $memberId = if ($null -ne $candidate) { [string] $candidate.MemberTenantId } else { '' }
            $completedAt = [DateTime]::UtcNow
            New-GovernanceOnboardingResult -MemberName $memberName -MemberTenantFqdn $memberFqdn -MemberTenantId $memberId -Status 'Failed' -StartedAt $startedAt -CompletedAt $completedAt -Error $failure -Diagnostics @("Operation=Invoke-GovernanceTenantOnboardingBatch", $failure)
        }
    }
}

# ---------------------------------------------------------------------------
# Fokussierte Fachoperationen für Vergleich, Request-Erstellung und Request-Annahme
# ---------------------------------------------------------------------------

function Get-GovernanceTemplatePrefixForName {
    <#
    .SYNOPSIS
    Ordnet einen verwalteten Template-Namen eindeutig einem konfigurierten Toolkit-Präfix zu.

    .DESCRIPTION
    Diese reine Hilfsfunktion wird beim gemeinsamen Policy-Template-Batchvergleich verwendet. Sie prüft die bereits
    bekannten Bnk-, Atr- und Rss-Präfixmuster ausschließlich lokal, ruft Microsoft Graph nicht auf und rät niemals ein
    Präfix aus einem unklaren Namen. Für nicht verwaltete oder mehrdeutige Namen liefert sie eine leere Zeichenfolge.

    .PARAMETER DisplayName
    Der Anzeigename des Policy Templates.

    .PARAMETER Prefix
    Die im Vergleich tatsächlich benötigten Präfixe.

    .OUTPUTS
    System.String. Das eindeutige Präfix oder eine leere Zeichenfolge.

    .NOTES
    Tier und Part werden ausschließlich aus dem bestätigten Namensmuster validiert.
    #>
    param(
        [AllowNull()]
        [string] $DisplayName,

        [Parameter(Mandatory)]
        [string[]] $Prefix
    )

    $nameMatch = Get-GovernanceManagedTemplateNameMatch -DisplayName $DisplayName -Prefix $Prefix
    $templatePrefixMatches = @(
        foreach ($candidate in @($Prefix)) {
            if (
                $nameMatch.Success -and
                [string]::Equals([string] $nameMatch.Prefix, [string] $candidate, [System.StringComparison]::OrdinalIgnoreCase)
            ) {
                $candidate
            }
        }
    )

    if ($templatePrefixMatches.Count -eq 1) {
        return [string] $templatePrefixMatches[0]
    }

    return ''
}

function Get-GovernanceComparisonRequestState {
    <#
    .SYNOPSIS
    Trennt gültig ausstehende Governance Requests von abgelaufenen, abgeschlossenen und unvollständigen Zuständen.

    .DESCRIPTION
    Diese rein lokale Auswertungsfunktion verarbeitet die bereits vollständig in Master001 gelesenen Requests eines
    Members. Sie zählt nur status pending mit gültigem, zukünftigem Ablauf als Pending. Fehlende Ablaufzeit, unbekannter
    Status und mehrere gültige Pending-Requests bleiben als sichere Diagnose erhalten. Sie ruft Microsoft Graph nicht auf
    und verändert keine Request-Objekte.

    .PARAMETER Request
    Bereits aus Microsoft Graph gelesene, konvertierte Requests.

    .PARAMETER TemplateId
    Die Template-ID des zu bewertenden Managed Templates.

    .OUTPUTS
    PSCustomObject mit State, MatchingRequests, PendingRequests, RequestIds, Diagnostics und PendingRequestCount.

    .NOTES
    RequestState ist None, Pending, DuplicatePending oder Unknown.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $Request = @(),

        [Parameter(Mandatory)]
        [string] $TemplateId
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $now = [DateTime]::UtcNow
    $matching = @(
        $Request |
            Where-Object {
                $null -ne $_ -and
                [string]::Equals(
                    [string] (Get-SafeProperty -InputObject $_ -Name 'PolicyId'),
                    $TemplateId,
                    $comparison
                )
            }
    )
    $pending = [System.Collections.Generic.List[object]]::new()
    $diagnostics = [System.Collections.Generic.List[string]]::new()
    $hasUnknownState = $false

    foreach ($candidate in $matching) {
        $requestId = [string] (Get-SafeProperty -InputObject $candidate -Name 'Id')

        if ([string]::IsNullOrWhiteSpace($requestId)) {
            $diagnostics.Add(
                "Ein Request für Template '$TemplateId' besitzt keine gültige Request-ID und ist deshalb nicht als Pending bewertbar."
            )
            $hasUnknownState = $true
            continue
        }

        $status = [string] (Get-SafeProperty -InputObject $candidate -Name 'Status')

        if (-not [string]::Equals($status, 'pending', $comparison)) {
            if ($status -notin @('accepted', 'rejected', 'expired', 'canceled', 'cancelled', 'failed')) {
                $diagnostics.Add("Unbekannter Governance-Request-Status '$status' bei Request '$requestId'.")
                $hasUnknownState = $true
            }

            continue
        }

        $expiration = Get-SafeProperty -InputObject $candidate -Name 'ExpirationUtc'

        if ($null -eq $expiration) {
            $diagnostics.Add(
                "Pending Request '$requestId' besitzt keine lesbare Ablaufzeit und gilt deshalb nicht als gültig ausstehend."
            )
            $hasUnknownState = $true
            continue
        }

        if (([DateTime] $expiration).ToUniversalTime() -le $now) {
            $diagnostics.Add("Pending Request '$requestId' ist abgelaufen.")
            continue
        }

        $pending.Add($candidate)
    }

    $state = if ($pending.Count -gt 1) {
        'DuplicatePending'
    }
    elseif ($pending.Count -eq 1) {
        'Pending'
    }
    elseif ($hasUnknownState) {
        'Unknown'
    }
    else {
        'None'
    }

    if ($pending.Count -gt 1) {
        $diagnostics.Add(
            "Für Template '$TemplateId' liegen $($pending.Count) gültige Pending Requests gleichzeitig vor."
        )
    }

    return [pscustomobject]@{
        State              = $state
        MatchingRequests   = [object[]] $matching
        PendingRequests    = [object[]] $pending.ToArray()
        RequestIds         = [string[]] @($matching | ForEach-Object { [string] $_.Id })
        PendingRequestIds  = [string[]] @($pending | ForEach-Object { [string] $_.Id })
        PendingRequestCount = $pending.Count
        Diagnostics        = [string[]] $diagnostics.ToArray()
    }
}

function New-GovernanceMaintenanceAssessmentItem {
    <#
    .SYNOPSIS
    Erzeugt eine orthogonale Beziehungs- und Requestbewertung für genau eine Member/Template-Kombination.

    .DESCRIPTION
    Diese reine Klassifizierungsfunktion trennt Beziehungszustand, Requestzustand, Duplikate und Datenverfügbarkeit.
    Sie verwendet bereits gelesene Rohbeziehungen, konvertierte Requests und das verwaltete Templateobjekt aus der
    gemeinsamen Batch-Ermittlung. Unbekannte, fehlende oder ungültige Zuweisungsdaten werden als DataUnavailable
    diagnostiziert und niemals als Empty bewertet. Die normalisierte Member-Identität wird unverändert vom Parent-Result
    geerbt; MemberName, FQDN und Tenant-ID werden hier nicht erneut aufgelöst oder aus Graph-Anzeigenamen abgeleitet. Die
    Funktion ruft Microsoft Graph nicht auf und verändert keine Eingabe.

    .PARAMETER Member
    Konfiguriertes Member-Metadatenobjekt mit Anzeigename, FQDN, Tenant-ID und Order.

    .PARAMETER Template
    Das verwaltete Policy-Template aus Get-ManagedTemplate.

    .PARAMETER Relationship
    Bereits vollständig gelesene Beziehungen des Members.

    .PARAMETER Request
    Bereits vollständig gelesene Requests des Members.

    .PARAMETER TemplateManagementState
    Informative Template-Klassifikation des referenzierten Templates. Sie entscheidet nie über die Wartungszulässigkeit.

    .PARAMETER MaintenanceEligibility
    Optionales Ergebnis von Test-GovernanceRelationshipMaintenanceEligibility für die ausgewählte Beziehung. Fehlt es,
    bleiben die additiven Wartungsfelder leer und die bestehende Klassifikation ist unverändert.

    .OUTPUTS
    PSCustomObject mit Template, Beziehungen, Requests, separaten Zuständen, IDs, Zählern, Grund und Diagnostik sowie
    additiv TemplateManagementState, MaintenanceEligible, MaintenanceState, MaintenanceBlockingReasons und
    MaintenanceBlockingReasonCodes.

    .NOTES
    Der Legacy-Reconciliation-Plan bleibt unverändert; dieses Objekt ist die additive Quelle für sichtbare Option [4].
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Member,

        [Parameter(Mandatory)]
        [object] $Template,

        [AllowEmptyCollection()]
        [object[]] $Relationship = @(),

        [AllowEmptyCollection()]
        [object[]] $Request = @(),

        [AllowEmptyString()]
        [string] $TemplateManagementState = '',

        [AllowNull()]
        [object] $MaintenanceEligibility = $null
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $templateId = [string] (Get-SafeProperty -InputObject $Template -Name 'Id')
    $templateName = [string] (Get-SafeProperty -InputObject $Template -Name 'DisplayName')
    $memberName = Get-SafeProperty -InputObject $Member -Name 'MemberName'
    $memberTenantId = [string] (Get-SafeProperty -InputObject $Member -Name 'MemberTenantId')

    if ([string]::IsNullOrWhiteSpace($memberTenantId)) {
        $memberTenantId = [string] (Get-SafeProperty -InputObject $Member -Name 'TenantId')
    }
    $desiredVersion = Get-SafeProperty -InputObject $Template -Name 'Version'
    $roleAvailability = Get-SafeProperty -InputObject $Template -Name 'RoleAssignmentsAvailable'
    $applicationAvailability = Get-SafeProperty -InputObject $Template -Name 'ApplicationAssignmentsAvailable'
    $roleAvailable = $null -ne $roleAvailability -and [bool] $roleAvailability
    $applicationAvailable = $null -ne $applicationAvailability -and [bool] $applicationAvailability
    $templateDataAvailable = $roleAvailable -and $applicationAvailable -and $null -ne $desiredVersion
    $activeMatching = @(
        $Relationship |
            Where-Object {
                $null -ne $_ -and
                (Test-ManagedRelationship -Relationship $_) -and
                [string]::Equals(
                    [string] ((Get-RelationshipPolicy -Relationship $_).PolicyId),
                    $templateId,
                    $comparison
                )
            }
    )
    $requestState = Get-GovernanceComparisonRequestState -Request $Request -TemplateId $templateId
    $diagnostics = [System.Collections.Generic.List[string]]::new()
    $missingRelationshipIdCount = @(
        $activeMatching |
            Where-Object {
                [string]::IsNullOrWhiteSpace(
                    [string] (Get-SafeProperty -InputObject $_ -Name 'id')
                )
            }
    ).Count
    $dataAvailable = $templateDataAvailable -and $missingRelationshipIdCount -eq 0

    foreach ($requestDiagnostic in @($requestState.Diagnostics)) {
        $diagnostics.Add([string] $requestDiagnostic)
    }

    if (-not $roleAvailable) {
        $diagnostics.Add(
            "Rollenzuweisungen des Templates '$templateName' sind nicht verfügbar: " +
            [string] (Get-SafeProperty -InputObject $Template -Name 'RoleAssignmentsIssue')
        )
    }

    if (-not $applicationAvailable) {
        $diagnostics.Add(
            "Anwendungszuweisungen des Templates '$templateName' sind nicht verfügbar: " +
            [string] (Get-SafeProperty -InputObject $Template -Name 'ApplicationAssignmentsIssue')
        )
    }

    if ($null -eq $desiredVersion) {
        $diagnostics.Add("Die aktuelle Version des Templates '$templateName' ist nicht lesbar.")
    }

    if ($missingRelationshipIdCount -gt 0) {
        $diagnostics.Add(
            "Für Template '$templateName' fehlen bei $missingRelationshipIdCount aktiven Beziehung(en) gültige IDs."
        )
    }

    $matchingVersions = @(
        $activeMatching |
            ForEach-Object {
                $policy = Get-RelationshipPolicy -Relationship $_
                [pscustomobject]@{
                    Relationship = $_
                    Version      = $policy.Version
                    Current      = Test-VersionEqual -Left $policy.Version -Right $desiredVersion
                }
            }
    )
    $relationshipState = 'DataUnavailable'
    $selected = $null
    $reason = ''
    $templateEmpty = (
        $roleAvailable -and
        $applicationAvailable -and
        [int] (Get-SafeProperty -InputObject $Template -Name 'RoleCount' -Default 0) -eq 0 -and
        [int] (Get-SafeProperty -InputObject $Template -Name 'ApplicationCount' -Default 0) -eq 0
    )

    if ($dataAvailable) {
        if ($activeMatching.Count -eq 0) {
            $relationshipState = 'Missing'
            $reason = if ($templateEmpty) {
                'Das gültige Template ist leer und besitzt keine aktive Beziehung; ein Request ist nicht erforderlich.'
            }
            else {
                'Für das Template fehlt eine aktive Governance-Beziehung.'
            }
        }
        elseif ($templateEmpty) {
            $relationshipState = 'Empty'
            $selected = $activeMatching[0]
            $reason = 'Das zugehörige aktive Template besitzt weder Rollen- noch Anwendungszuweisungen.'
        }
        else {
            $current = @($matchingVersions | Where-Object { $_.Current })

            if ($current.Count -gt 0) {
                $relationshipState = 'Current'
                $selected = $current[0].Relationship
                $reason = "Mindestens eine aktive Beziehung verwendet Version $desiredVersion."
            }
            else {
                $relationshipState = 'Stale'
                $selected = $activeMatching[0]
                $actual = [string] (Get-RelationshipPolicy -Relationship $selected).Version
                $reason = "Die aktive Beziehung verwendet Version '$actual', das aktuelle Template Version '$desiredVersion'."
            }
        }
    }
    elseif ($activeMatching.Count -gt 0) {
        $selected = $activeMatching[0]
        $reason = 'Beziehungs- oder Template-Zuweisungsdaten sind für eine verlässliche Bewertung nicht vollständig verfügbar.'
    }
    else {
        $reason = 'Template-Daten sind für eine verlässliche Bewertung nicht vollständig verfügbar.'
    }

    if ($activeMatching.Count -gt 1) {
        $diagnostics.Add(
            "Für Template '$templateName' bestehen $($activeMatching.Count) aktive Beziehungen."
        )
    }

    if ($requestState.State -eq 'Pending') {
        $diagnostics.Add(
            "Für Template '$templateName' besteht ein gültiger Pending Request '$($requestState.PendingRequestIds[0])'."
        )
    }

    $selectedVersion = if ($null -ne $selected) {
        (Get-RelationshipPolicy -Relationship $selected).Version
    }
    else {
        $null
    }
    $actionRequired = (
        ($relationshipState -in @('Missing', 'Stale', 'Empty', 'DataUnavailable') -and -not $templateEmpty) -or
        ($relationshipState -eq 'Empty' -and $templateEmpty) -or
        $requestState.State -in @('Pending', 'DuplicatePending', 'Unknown') -or
        $activeMatching.Count -gt 1
    )

    return [pscustomobject]@{
        MemberName                         = $memberName
        MemberTenantFqdn                   = [string] (Get-SafeProperty -InputObject $Member -Name 'MemberTenantFqdn')
        MemberTenantId                     = $memberTenantId
        TemplateId                         = $templateId
        TemplateDisplayName                = $templateName
        DesiredTemplateVersion             = $desiredVersion
        RelationshipState                  = $relationshipState
        RequestState                       = [string] $requestState.State
        RelationshipIds                    = [string[]] @($activeMatching | ForEach-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'id') })
        ActiveRelationshipCount            = $activeMatching.Count
        SelectedRelationshipId             = if ($null -ne $selected) { [string] (Get-SafeProperty -InputObject $selected -Name 'id') } else { '' }
        CurrentRelationshipVersion         = $selectedVersion
        RequestIds                         = [string[]] $requestState.RequestIds
        PendingRequestIds                  = [string[]] $requestState.PendingRequestIds
        PendingRequestCount                = [int] $requestState.PendingRequestCount
        DuplicateActiveRelationships       = $activeMatching.Count -gt 1
        DuplicatePendingRequests           = $requestState.State -eq 'DuplicatePending'
        AssignmentDataAvailable            = $roleAvailable -and $applicationAvailable
        TemplateDataAvailable              = $templateDataAvailable
        TemplateEmpty                      = $templateEmpty
        ActionRequired                     = [bool] $actionRequired
        ClassificationReason               = $reason
        Diagnostics                        = [string[]] $diagnostics.ToArray()
        Template                           = $Template
        Relationships                      = [object[]] $activeMatching
        Requests                           = [object[]] $requestState.MatchingRequests
        TemplateManagementState            = $TemplateManagementState
        MaintenanceEligible                = if ($null -ne $MaintenanceEligibility) {
            [bool] (Get-SafeProperty -InputObject $MaintenanceEligibility -Name 'MaintenanceEligible' -Default $false)
        }
        else {
            $null
        }
        MaintenanceState                   = if ($null -ne $MaintenanceEligibility) {
            [string] (Get-SafeProperty -InputObject $MaintenanceEligibility -Name 'MaintenanceState')
        }
        else {
            ''
        }
        MaintenanceBlockingReasons         = if ($null -ne $MaintenanceEligibility) {
            [string[]] @(Get-SafeArray -InputObject $MaintenanceEligibility -Name 'BlockingReasons')
        }
        else {
            [string[]] @()
        }
        MaintenanceBlockingReasonCodes     = if ($null -ne $MaintenanceEligibility) {
            [string[]] @(Get-SafeArray -InputObject $MaintenanceEligibility -Name 'BlockingReasonCodes')
        }
        else {
            [string[]] @()
        }
    }
}

function Get-GovernanceComparisonCounts {
    <#
    .SYNOPSIS
    Aggregiert normalisierte Vergleichsbewertungen zu stabilen Beziehungs- und Requestzählern.

    .DESCRIPTION
    Diese rein lokale Funktion zählt die orthogonalen Zustände eines Members. Current, Missing, Stale und
    DataUnavailable werden je Template gezählt; Orphan/OtherGroup und Empty zählen betroffene Beziehungen; PendingRequest
    zählt Templatebewertungsobjekte mit gültig ausstehendem Request; UnknownRequest zählt nicht verlässlich auswertbare
    Status- oder Ablaufdaten. Duplikate werden separat ausgewiesen. Sie ruft Microsoft Graph nicht auf und verändert
    keine Bewertung.

    .PARAMETER Assessment
    Normalisierte Template- und Ausnahmebewertungen des Members.

    .OUTPUTS
    PSCustomObject mit Current, Missing, Stale, PendingRequest, Orphan, Empty, OtherGroup, DuplicateRelationships,
    DuplicateRequests, UnknownRequest und DataUnavailable.

    .NOTES
    Die Zähler messen unterschiedliche fachliche Einheiten; Members werden separat aggregiert.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $Assessment = @()
    )

    $items = @($Assessment | Where-Object { $null -ne $_ })

    return [pscustomobject]@{
        Current                = @($items | Where-Object { [string] $_.RelationshipState -eq 'Current' }).Count
        Missing                = @($items | Where-Object { [string] $_.RelationshipState -eq 'Missing' -and -not [bool] $_.TemplateEmpty }).Count
        Stale                  = @($items | Where-Object { [string] $_.RelationshipState -eq 'Stale' }).Count
        PendingRequest         = @($items | Where-Object { [string] $_.RequestState -in @('Pending', 'DuplicatePending') }).Count
        Orphan                 = @($items | Where-Object { [string] $_.RelationshipState -eq 'Orphan' }).Count
        Empty                  = @($items | Where-Object { [string] $_.RelationshipState -eq 'Empty' }).Count
        OtherGroup             = @($items | Where-Object { [string] $_.RelationshipState -eq 'OtherGroup' }).Count
        DuplicateRelationships = @($items | Where-Object { [bool] $_.DuplicateActiveRelationships }).Count
        DuplicateRequests      = @($items | Where-Object { [bool] $_.DuplicatePendingRequests }).Count
        UnknownRequest         = @($items | Where-Object { [string] $_.RequestState -eq 'Unknown' }).Count
        DataUnavailable        = @($items | Where-Object { [string] $_.RelationshipState -eq 'DataUnavailable' }).Count
    }
}

function Get-GovernanceMaintenanceOverview {
    <#
    .SYNOPSIS
    Aggregiert den finalen, normalisierten Beziehungswartungszustand ohne Onboarding als gewöhnliches Missing zu zählen.

    .DESCRIPTION
    Diese rein lokale Auswertungsfunktion verarbeitet die erweiterten Ergebnisse von
    Invoke-GovernanceMaintenanceAssessment. Sie trennt Maintenance, InitialOnboardingRequired, PendingOnboarding und
    Failed auf Memberebene und summiert orthogonale Beziehungs-/Requestklassifikationen. Doppelte Ergebniszeilen eines
    Tenant werden über MemberTenantId dedupliziert. MemberName bleibt ein separater, optionaler Konfigurationswert; der
    FQDN wird weder ersetzt noch in MemberName kopiert. Die Funktion ruft keinen Graph-Endpunkt auf.

    .PARAMETER Result
    Erweiterte Vergleichsergebnisse mit AssessmentState, Counts und Assessments.

    .OUTPUTS
    PSCustomObject mit Gesamtzählern, Memberzeilen, Onboarding- und Fehlerlisten. Zusätzlich trägt das Ergebnis den
    operationellen UntrackedTenant-Befund (UntrackedTenantClassificationState, UntrackedTenants, UntrackedTenantCount,
    UntrackedRelationshipCount, UntrackedTenantSuppressed, UntrackedTenantReason, UntrackedTenantDiagnostics,
    RelationshipInventoryComplete, RelationshipInventoryIssue). Dieser Befund wird ausschließlich aus dem einen
    autoritativen Ergebnis (UntrackedTenantOwner = $true) übernommen und nie über die Memberergebnisse summiert.

    .NOTES
    OtherGroup wird sichtbar gezählt, aber nicht als Handlungsbedarf gewertet. UntrackedTenant erhöht weder
    ProcessedMembers noch ActionableMembers, weil es den Tenant und nicht den Member beschreibt.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $memberRows = [System.Collections.Generic.List[object]]::new()
    $failedMembers = [System.Collections.Generic.List[object]]::new()
    $onboardingRequired = [System.Collections.Generic.List[object]]::new()
    $pendingOnboarding = [System.Collections.Generic.List[object]]::new()
    $totals = [ordered]@{
        Current                = 0
        Missing                = 0
        Stale                  = 0
        PendingRequest         = 0
        Orphan                 = 0
        Empty                  = 0
        OtherGroup             = 0
        DuplicateRelationships = 0
        DuplicateRequests      = 0
        UnknownRequest         = 0
        DataUnavailable        = 0
    }
    $successfulMembers = 0
    $maintenanceMembers = 0
    $actionableMembers = 0
    $noActionMembers = 0

    # Der UntrackedTenant-Befund gehört der Operation, nicht einem Member. Er wird deshalb ausschließlich vom
    # autoritativen Ergebnis übernommen und niemals über die Memberzeilen summiert.
    $untrackedOwner = $null

    foreach ($item in @($Result | Where-Object { $null -ne $_ })) {
        if (
            $null -eq $untrackedOwner -and
            [bool] (Get-SafeProperty -InputObject $item -Name 'UntrackedTenantOwner' -Default $false)
        ) {
            $untrackedOwner = $item
        }

        $memberTenantId = [string] (Get-SafeProperty -InputObject $item -Name 'MemberTenantId')

        if ([string]::IsNullOrWhiteSpace($memberTenantId)) {
            $memberTenantId = [string] (Get-SafeProperty -InputObject $item -Name 'TenantId')
        }

        $memberFqdn = [string] (Get-SafeProperty -InputObject $item -Name 'MemberTenantFqdn')

        if ([string]::IsNullOrWhiteSpace($memberFqdn)) {
            $memberFqdn = [string] (Get-SafeProperty -InputObject $item -Name 'Member')
        }

        $memberName = Get-SafeProperty -InputObject $item -Name 'MemberName'
        $key = if ($memberTenantId) { $memberTenantId } else { $memberFqdn }

        if ([string]::IsNullOrWhiteSpace($key)) {
            $key = "member-$($memberRows.Count)"
        }

        if (-not $seen.Add($key)) {
            continue
        }

        $state = [string] (Get-SafeProperty -InputObject $item -Name 'AssessmentState')
        $counts = Get-SafeProperty -InputObject $item -Name 'Counts'

        if ($null -eq $counts) {
            $counts = Get-GovernanceComparisonCounts -Assessment @(
                Get-SafeArray -InputObject $item -Name 'Assessments'
            )
        }

        foreach ($countName in @($totals.Keys)) {
            $totals[$countName] += [int] (Get-SafeProperty -InputObject $counts -Name $countName -Default 0)
        }

        $row = [pscustomobject]@{
            MemberName                = $memberName
            MemberTenantFqdn          = $memberFqdn
            MemberTenantId            = $memberTenantId
            AssessmentState           = $state
            AssessmentReason          = [string] (Get-SafeProperty -InputObject $item -Name 'AssessmentReason')
            MaintenanceEligible       = [bool] (Get-SafeProperty -InputObject $item -Name 'MaintenanceEligible' -Default $false)
            Current                   = [int] (Get-SafeProperty -InputObject $counts -Name 'Current' -Default 0)
            Missing                   = [int] (Get-SafeProperty -InputObject $counts -Name 'Missing' -Default 0)
            Stale                     = [int] (Get-SafeProperty -InputObject $counts -Name 'Stale' -Default 0)
            PendingRequest            = [int] (Get-SafeProperty -InputObject $counts -Name 'PendingRequest' -Default 0)
            Orphan                    = [int] (Get-SafeProperty -InputObject $counts -Name 'Orphan' -Default 0)
            Empty                     = [int] (Get-SafeProperty -InputObject $counts -Name 'Empty' -Default 0)
            OtherGroup                = [int] (Get-SafeProperty -InputObject $counts -Name 'OtherGroup' -Default 0)
            DuplicateRelationships    = [int] (Get-SafeProperty -InputObject $counts -Name 'DuplicateRelationships' -Default 0)
            DuplicateRequests         = [int] (Get-SafeProperty -InputObject $counts -Name 'DuplicateRequests' -Default 0)
            UnknownRequest            = [int] (Get-SafeProperty -InputObject $counts -Name 'UnknownRequest' -Default 0)
            DataUnavailable           = [int] (Get-SafeProperty -InputObject $counts -Name 'DataUnavailable' -Default 0)
            Actionable                = $false
            ErrorCount                = 0
        }

        switch ($state) {
            'Maintenance' {
                $successfulMembers++
                $maintenanceMembers++
                $row.Actionable = (
                    $row.Missing +
                    $row.Stale +
                    $row.PendingRequest +
                    $row.Orphan +
                    $row.Empty +
                    $row.DuplicateRelationships +
                    $row.DuplicateRequests +
                    $row.UnknownRequest +
                    $row.DataUnavailable
                ) -gt 0

                if ($row.Actionable) {
                    $actionableMembers++
                }
                else {
                    $noActionMembers++
                }
            }
            'InitialOnboardingRequired' {
                $successfulMembers++
                $onboardingRequired.Add($row)
            }
            'PendingOnboarding' {
                $successfulMembers++
                $pendingOnboarding.Add($row)
            }
            default {
                $row.ErrorCount = 1
                $failedMembers.Add([pscustomobject]@{
                        MemberName       = $memberName
                        MemberTenantFqdn = $memberFqdn
                        MemberTenantId   = $memberTenantId
                        Message          = [string] (Get-SafeProperty -InputObject $item -Name 'Error' -Default 'Bewertung fehlgeschlagen.')
                    })
            }
        }

        $memberRows.Add($row)
    }

    return [pscustomobject]@{
        ProcessedMembers            = $memberRows.Count
        SuccessfulMembers           = $successfulMembers
        FailedMembers               = $failedMembers.Count
        MaintenanceMembers          = $maintenanceMembers
        OnboardingRequiredMembers   = $onboardingRequired.Count
        PendingOnboardingMembers    = $pendingOnboarding.Count
        ActionableMembers           = $actionableMembers
        NoActionMembers             = $noActionMembers
        Current                     = [int] $totals.Current
        Missing                     = [int] $totals.Missing
        Stale                       = [int] $totals.Stale
        PendingRequest              = [int] $totals.PendingRequest
        Orphan                      = [int] $totals.Orphan
        Empty                       = [int] $totals.Empty
        OtherGroup                  = [int] $totals.OtherGroup
        DuplicateRelationships      = [int] $totals.DuplicateRelationships
        DuplicateRequests           = [int] $totals.DuplicateRequests
        UnknownRequest              = [int] $totals.UnknownRequest
        DataUnavailable             = [int] $totals.DataUnavailable
        FailedMember                = $failedMembers.ToArray()
        OnboardingRequired          = $onboardingRequired.ToArray()
        PendingOnboarding           = $pendingOnboarding.ToArray()
        MemberRows                  = $memberRows.ToArray()
        UntrackedTenantClassificationState = if ($null -ne $untrackedOwner) {
            [string] (Get-SafeProperty -InputObject $untrackedOwner -Name 'UntrackedTenantClassificationState')
        }
        else {
            ''
        }
        UntrackedTenants            = if ($null -ne $untrackedOwner) {
            [object[]] @(Get-SafeArray -InputObject $untrackedOwner -Name 'UntrackedTenants')
        }
        else {
            [object[]] @()
        }
        UntrackedTenantCount        = if ($null -ne $untrackedOwner) {
            [int] (Get-SafeProperty -InputObject $untrackedOwner -Name 'UntrackedTenantCount' -Default 0)
        }
        else {
            0
        }
        UntrackedRelationshipCount  = if ($null -ne $untrackedOwner) {
            [int] (Get-SafeProperty -InputObject $untrackedOwner -Name 'UntrackedRelationshipCount' -Default 0)
        }
        else {
            0
        }
        UntrackedTenantSuppressed   = if ($null -ne $untrackedOwner) {
            [bool] (Get-SafeProperty -InputObject $untrackedOwner -Name 'UntrackedTenantSuppressed' -Default $false)
        }
        else {
            $false
        }
        UntrackedTenantReason       = if ($null -ne $untrackedOwner) {
            [string] (Get-SafeProperty -InputObject $untrackedOwner -Name 'UntrackedTenantReason')
        }
        else {
            ''
        }
        UntrackedTenantDiagnostics  = if ($null -ne $untrackedOwner) {
            [string[]] @(Get-SafeArray -InputObject $untrackedOwner -Name 'UntrackedTenantDiagnostics')
        }
        else {
            [string[]] @()
        }
        RelationshipInventoryComplete = if ($null -ne $untrackedOwner) {
            [bool] (Get-SafeProperty -InputObject $untrackedOwner -Name 'RelationshipInventoryComplete' -Default $false)
        }
        else {
            $false
        }
        RelationshipInventoryIssue  = if ($null -ne $untrackedOwner) {
            [string] (Get-SafeProperty -InputObject $untrackedOwner -Name 'RelationshipInventoryIssue')
        }
        else {
            ''
        }
    }
}

function New-GovernanceComparisonFailedResult {
    <#
    .SYNOPSIS
    Erzeugt einen vollständigen, sicheren Failed-Vertrag für genau einen Vergleichs-Member.

    .DESCRIPTION
    Diese rein lokale Hilfsfunktion stellt sicher, dass ein Memberfehler dieselben additiven Assessment-Felder wie ein
    erfolgreicher Vergleich erhält. Sie speichert ausschließlich bereinigte Meldung, sichere Diagnostik und Identitäten,
    niemals Tokens oder Autorisierungsheader. MemberName bleibt $null, wenn die Konfiguration keinen freundlichen Namen
    liefert; der FQDN wird dafür nicht kopiert. Die historischen Felder bleiben vollständig erhalten.

    .PARAMETER Member
    Member-Metadaten oder Ergebnisobjekt mit Anzeigename, FQDN, Tenant-ID, Gruppe und Präfix.

    .PARAMETER ErrorText
    Bereits bereinigter fachlicher Fehlertext.

    .PARAMETER Diagnostics
    Optionale sichere Diagnosezeilen.

    .OUTPUTS
    PSCustomObject im erweiterten Vergleichsvertrag mit AssessmentState = Failed.

    .NOTES
    Der originale ErrorRecord wird durch den Aufrufer separat registriert, falls er vorhanden ist.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Member,

        [Parameter(Mandatory)]
        [string] $ErrorText,

        [string[]] $Diagnostics = @()
    )

    $memberFqdn = [string] (Get-SafeProperty -InputObject $Member -Name 'MemberTenantFqdn')

    if ([string]::IsNullOrWhiteSpace($memberFqdn)) {
        $memberFqdn = [string] (Get-SafeProperty -InputObject $Member -Name 'MemberFqdn')
    }

    if ([string]::IsNullOrWhiteSpace($memberFqdn)) {
        $memberFqdn = [string] (Get-SafeProperty -InputObject $Member -Name 'TenantPrimaryDomain')
    }

    if ([string]::IsNullOrWhiteSpace($memberFqdn)) {
        $memberFqdn = [string] (Get-SafeProperty -InputObject $Member -Name 'Member')
    }

    $memberName = Get-SafeProperty -InputObject $Member -Name 'MemberName'
    $memberTenantId = [string] (Get-SafeProperty -InputObject $Member -Name 'MemberTenantId')

    if ([string]::IsNullOrWhiteSpace($memberTenantId)) {
        $memberTenantId = [string] (Get-SafeProperty -InputObject $Member -Name 'TenantId')
    }
    $counts = Get-GovernanceComparisonCounts -Assessment @()

    return [pscustomobject]@{
        Member              = $memberFqdn
        MemberTenantId      = $memberTenantId
        Mode                = [string] (Get-SafeProperty -InputObject $Member -Name 'Mode')
        Group               = [string] (Get-SafeProperty -InputObject $Member -Name 'Group')
        Prefix              = [string] (Get-SafeProperty -InputObject $Member -Name 'Prefix')
        TemplatesLoaded     = $false
        Templates           = @()
        Reconciliation      = $null
        Error               = Protect-SensitiveText -Value $ErrorText
        MemberName          = $memberName
        MemberTenantFqdn    = $memberFqdn
        AssessmentState     = 'Failed'
        AssessmentReason    = Protect-SensitiveText -Value $ErrorText
        MaintenanceEligible = $false
        Counts              = $counts
        Assessments         = @()
        PendingRequestIds   = [string[]] @()
        Requests            = [object[]] @()
        Diagnostics         = [string[]] @($Diagnostics | ForEach-Object { Protect-SensitiveText -Value $_ })
        StartedAt           = [DateTime]::UtcNow
        CompletedAt         = [DateTime]::UtcNow
        Duration            = [TimeSpan]::Zero
    }
}

function Get-GovernanceUntrackedTenantReconciliation {
    <#
    .SYNOPSIS
    Ermittelt rein lesend aktive Master-Beziehungen von Tenants, die in der vollständigen Konfiguration fehlen.

    .DESCRIPTION
    Diese rein lesende Abgleichsfunktion ergänzt den Option-[4]-Vergleich um die Richtung Master→Konfiguration. Sie
    verwendet ausschließlich den bereits vollständig gelesenen Master-Beziehungsbestand und die vollständige
    Konfiguration; es entsteht kein zusätzlicher Microsoft-Graph-Aufruf. Qualifizierend ist ausschließlich eine aktive
    Beziehung, deren governingTenantId der aktuelle Master ist und deren kanonische governedTenantId in keiner
    verlässlich aufgelösten konfigurierten Member-Identität vorkommt. Die Zuordnung erfolgt ausschließlich über die
    kanonische Tenant-ID; Anzeigenamen, FQDNs, Template-Namen, Gruppenpräfixe und Arraypositionen entscheiden nie.
    UntrackedTenant beschreibt den Tenant, nicht die einzelne Beziehung: je kanonischer Tenant-ID entsteht genau ein
    Eintrag mit allen aktiven Beziehungen. Die Template-Klassifikation stammt unverändert aus dem vollständigen
    Template-Inventar über exakte PolicyTemplateId. Bei unvollständigem Beziehungsinventar, nicht auflösbarer oder
    mehrdeutiger Konfiguration wird die Einstufung vollständig unterdrückt; es wird nie eine fehlende Konfiguration
    angenommen. Die Funktion verändert keinen Zustand und erzeugt keine ausführbare Bewertung.

    .PARAMETER MasterTenantId
    Kanonische Tenant-ID des Masters; Beziehungen anderer Governing Tenants werden nicht berücksichtigt.

    .PARAMETER Relationship
    Bereits vollständig gelesener Master-Beziehungsbestand aller Status.

    .PARAMETER RelationshipInventoryComplete
    Kennzeichnet, ob der Beziehungsbestand vollständig paginiert gelesen wurde. Bei $false wird die Einstufung unterdrückt.

    .PARAMETER RelationshipInventoryIssue
    Vorhandener Diagnosetext des Beziehungsinventars; wird unverändert weitergereicht.

    .PARAMETER ConfiguredMember
    Vollständige konfigurierte Member-Sammlung; ausdrücklich nicht die ausgewählte Vergleichsteilmenge.

    .PARAMETER TemplateById
    Vollständiger Template-Index des bereits gelesenen Inventars für die exakte Template-Klassifikation.

    .PARAMETER TemplateInventoryComplete
    Kennzeichnet, ob das Template-Inventar vollständig gelesen wurde.

    .PARAMETER TemplateInventoryIssue
    Vorhandener Diagnosetext des Template-Inventars; wird unverändert weitergereicht.

    .OUTPUTS
    PSCustomObject mit ClassificationState, UntrackedTenants, UntrackedTenantCount, UntrackedRelationshipCount,
    ClassificationSuppressed, SuppressionReason, ConfiguredTenantIdCount, UnresolvedMembers, AmbiguousMembers,
    ForeignGoverningRelationshipCount, InactiveRelationshipCount, MalformedRelationshipCount,
    RelationshipInventoryComplete, RelationshipInventoryIssue, TemplateInventoryComplete, TemplateInventoryIssue und
    Diagnostics. ClassificationState ist Verified, Empty oder Suppressed und trennt einen belegten Leerbefund von einer
    unterdrückten Aussage.

    .NOTES
    Die Einstufung ist rein informativ. Sie erzeugt kein Assessment-Item, keinen Update-Plan-Eintrag und keinen
    Bereinigungskandidaten.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [AllowEmptyCollection()]
        [object[]] $Relationship = @(),

        [bool] $RelationshipInventoryComplete = $true,

        [string] $RelationshipInventoryIssue = '',

        [AllowEmptyCollection()]
        [object[]] $ConfiguredMember = @(),

        [AllowNull()]
        [object] $TemplateById = $null,

        [bool] $TemplateInventoryComplete = $true,

        [string] $TemplateInventoryIssue = ''
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $comparer = [System.StringComparer]::OrdinalIgnoreCase
    $diagnostics = [System.Collections.Generic.List[string]]::new()
    $suppressed = $false
    $suppressionReason = ''

    # Fail-closed: ohne vollständiges Beziehungsinventar ist die Abwesenheit eines Tenants nicht belegbar.
    if (-not $RelationshipInventoryComplete) {
        $suppressed = $true
        $suppressionReason = (
            'Das Beziehungsinventar ist unvollständig; eine fehlende Konfiguration ist nicht belegbar.'
        )
        $diagnostics.Add($suppressionReason)

        if (-not [string]::IsNullOrWhiteSpace($RelationshipInventoryIssue)) {
            $diagnostics.Add([string] $RelationshipInventoryIssue)
        }
    }

    # Die vollständige, verlässlich aufgelöste Konfiguration ist die einzige Mitgliedschaftsgrenze. Ein nicht
    # aufgelöster oder mehrdeutiger Member verhindert jede UntrackedTenant-Aussage, weil seine Beziehungen sonst
    # fälschlich als unkonfiguriert gälten.
    $configuredTenantIds = [System.Collections.Generic.HashSet[string]]::new($comparer)
    $unresolvedMembers = [System.Collections.Generic.List[object]]::new()
    $ambiguousMembers = [System.Collections.Generic.List[object]]::new()

    foreach ($member in @($ConfiguredMember | Where-Object { $null -ne $_ })) {
        $memberFqdn = [string] (Get-SafeProperty -InputObject $member -Name 'MemberTenantFqdn')
        $memberTenantId = [string] (Get-SafeProperty -InputObject $member -Name 'MemberTenantId')

        if ([string]::IsNullOrWhiteSpace($memberTenantId)) {
            $memberTenantId = [string] (Get-SafeProperty -InputObject $member -Name 'TenantId')
        }

        $memberTenantId = $memberTenantId.Trim()
        $configurationResolved = [bool] (
            Get-SafeProperty -InputObject $member -Name 'ConfigurationResolved' -Default $true
        )

        if (-not $configurationResolved) {
            $ambiguousMembers.Add($member)
            continue
        }

        if ([string]::IsNullOrWhiteSpace($memberTenantId)) {
            # Fehlende Tenant-ID ausschließlich über den vorhandenen kanonischen Resolver und Sitzungs-Cache auflösen.
            # Der Resolver liefert bei fehlgeschlagener Auflösung $null; die Umwandlung in [string] ergibt dann
            # ebenfalls $null, sodass ein direktes Trim() eine NullReferenceException auslösen würde. Deshalb wird
            # das Ergebnis zuerst auf null geprüft und erst danach bereinigt.
            try {
                $resolvedTenantId = Resolve-GovernanceTenantId -Tenant $memberFqdn
            }
            catch {
                $resolvedTenantId = $null
            }

            $memberTenantId = if ($null -eq $resolvedTenantId) { '' } else { ([string] $resolvedTenantId).Trim() }
        }

        if ($memberTenantId -notmatch $script:GuidPattern) {
            $unresolvedMembers.Add([pscustomobject]@{
                    MemberName       = [string] (Get-SafeProperty -InputObject $member -Name 'MemberName')
                    MemberTenantFqdn = $memberFqdn
                    Reason           = "Die Tenant-ID von '$memberFqdn' konnte nicht aufgelöst werden."
                })
            continue
        }

        $null = $configuredTenantIds.Add($memberTenantId.ToLowerInvariant())
    }

    if ($ambiguousMembers.Count -gt 0) {
        $suppressed = $true
        $suppressionReason = (
            "$($ambiguousMembers.Count) mehrdeutig konfigurierte(r) Member verhindert eine UntrackedTenant-Aussage."
        )
        $diagnostics.Add($suppressionReason)
    }

    if ($unresolvedMembers.Count -gt 0) {
        $suppressed = $true
        $suppressionReason = (
            "$($unresolvedMembers.Count) konfigurierte(r) Member ohne auflösbare Tenant-ID verhindert eine " +
            'UntrackedTenant-Aussage.'
        )
        $diagnostics.Add($suppressionReason)
    }

    if ($configuredTenantIds.Count -eq 0) {
        $suppressed = $true
        $suppressionReason = 'Es ist keine einzige konfigurierte Tenant-ID verlässlich bekannt.'
        $diagnostics.Add($suppressionReason)
    }

    if (-not $TemplateInventoryComplete) {
        $diagnostics.Add(
            'Das Template-Inventar ist unvollständig; die Template-Klassifikation der unkonfigurierten Tenants ist ' +
            "nicht belastbar. $TemplateInventoryIssue"
        )
    }

    # Beziehungen je kanonischer governedTenantId gruppieren. Nur aktive Beziehungen des aktuellen Masters zählen;
    # beendete, fremd regierte und nicht zuordenbare Beziehungen bleiben unverändert im Inventar und werden nur gezählt.
    $tenants = [System.Collections.Generic.Dictionary[string, object]]::new($comparer)
    $seenRelationshipIds = [System.Collections.Generic.HashSet[string]]::new($comparer)
    $foreignCount = 0
    $inactiveCount = 0
    $malformedCount = 0

    foreach ($entry in @($Relationship | Where-Object { $null -ne $_ })) {
        $governingId = [string] (Get-SafeProperty -InputObject $entry -Name 'governingTenantId')

        if (
            -not [string]::IsNullOrWhiteSpace($MasterTenantId) -and
            -not [string]::Equals($governingId, $MasterTenantId, $comparison)
        ) {
            $foreignCount++
            continue
        }

        $status = [string] (Get-SafeProperty -InputObject $entry -Name 'status')

        if (-not [string]::Equals($status, 'active', $comparison)) {
            $inactiveCount++
            continue
        }

        $governedTenantId = ([string] (Get-SafeProperty -InputObject $entry -Name 'governedTenantId')).Trim()

        # Ohne gültige kanonische Tenant-ID entsteht keine Gruppierung; es wird keine Tenant-ID erfunden.
        if ($governedTenantId -notmatch $script:GuidPattern) {
            $malformedCount++
            continue
        }

        $governedTenantId = $governedTenantId.ToLowerInvariant()

        if ($configuredTenantIds.Contains($governedTenantId)) {
            continue
        }

        $relationshipId = [string] (Get-SafeProperty -InputObject $entry -Name 'id')

        if (
            -not [string]::IsNullOrWhiteSpace($relationshipId) -and
            -not $seenRelationshipIds.Add($relationshipId)
        ) {
            continue
        }

        if (-not $tenants.ContainsKey($governedTenantId)) {
            $tenants[$governedTenantId] = [pscustomobject]@{
                TenantId                = $governedTenantId
                TenantName              = ''
                ConfigurationState      = 'UntrackedTenant'
                ActiveRelationshipCount = 0
                Relationships           = [System.Collections.Generic.List[object]]::new()
            }
        }

        $tenantEntry = $tenants[$governedTenantId]
        $governedTenantName = [string] (Get-SafeProperty -InputObject $entry -Name 'governedTenantName')

        # Derselbe Tenant kann unter verschiedenen Anzeigenamen erscheinen; die kanonische Tenant-ID gruppiert ihn
        # genau einmal, der erste nicht leere Anzeigename bleibt erhalten.
        if (
            [string]::IsNullOrWhiteSpace([string] $tenantEntry.TenantName) -and
            -not [string]::IsNullOrWhiteSpace($governedTenantName)
        ) {
            $tenantEntry.TenantName = $governedTenantName
        }

        $snapshot = Get-SafeProperty -InputObject $entry -Name 'policySnapshot'
        $policyId = [string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId')
        $templateEntry = $null

        if (
            $null -ne $TemplateById -and
            -not [string]::IsNullOrWhiteSpace($policyId) -and
            $TemplateById.ContainsKey($policyId)
        ) {
            $templateEntry = $TemplateById[$policyId]
        }

        $templateState = if ($null -ne $templateEntry) {
            [string] (Get-SafeProperty -InputObject $templateEntry -Name 'TemplateManagementState')
        }
        else {
            ''
        }

        # Fehlt die additiv mitgeführte Klassifikation, wird sie aus demselben Inventarobjekt nachgezogen; der
        # Anzeigename entscheidet nie über die Template-Klassifikation.
        if ($null -ne $templateEntry -and [string]::IsNullOrWhiteSpace($templateState)) {
            $templateState = [string] (
                Get-GovernanceTemplateManagementClassification -Template $templateEntry
            ).TemplateManagementState
        }

        $createdType = [string] (Get-SafeProperty -InputObject $entry -Name 'createdType')
        $isSystemRelationship = [string]::Equals($policyId, $script:DefaultTemplateId, $comparison) -or
            [string]::Equals($createdType, 'addOnTenant', $comparison) -or
            [string]::Equals($templateState, 'DefaultTemplate', $comparison)

        $tenantEntry.Relationships.Add([pscustomobject]@{
                RelationshipId            = $relationshipId
                PolicyTemplateId          = $policyId
                PolicyTemplateDisplayName = if ($null -ne $templateEntry) {
                    [string] (Get-SafeProperty -InputObject $templateEntry -Name 'DisplayName')
                }
                else {
                    ''
                }
                PolicyTemplateVersion     = ConvertTo-TemplateVersionNumber -Value (
                    Get-SafeProperty -InputObject $snapshot -Name 'version'
                )
                TemplateManagementState   = $templateState
                TemplateExists            = $null -ne $templateEntry
                Status                    = $status
                CreatedType               = $createdType
                IsSystemRelationship      = [bool] $isSystemRelationship
                OriginalObject            = $entry
            })
        $tenantEntry.ActiveRelationshipCount++
    }

    # Deterministische Reihenfolge: Tenants nach Anzeigename und Tenant-ID, Beziehungen nach Template, Version und ID.
    $orderedTenants = [System.Collections.Generic.List[object]]::new()

    foreach ($tenantKey in @($tenants.Keys)) {
        $tenantEntry = $tenants[$tenantKey]

        # Ohne von Graph gelieferten Anzeigenamen bleibt die kanonische Tenant-ID der einzige belastbare Name. Ein
        # Template-Name wird nie als Tenant-Name verwendet.
        if ([string]::IsNullOrWhiteSpace([string] $tenantEntry.TenantName)) {
            $tenantEntry.TenantName = [string] $tenantEntry.TenantId
        }

        $tenantEntry.Relationships = @(
            $tenantEntry.Relationships |
                Sort-Object -Property @(
                    @{ Expression = { [string] $_.PolicyTemplateDisplayName } }
                    @{ Expression = {
                            if ($null -eq $_.PolicyTemplateVersion) { [int]::MaxValue }
                            else { [int] $_.PolicyTemplateVersion }
                        }
                    }
                    @{ Expression = { [string] $_.RelationshipId } }
                )
        )
        $orderedTenants.Add($tenantEntry)
    }

    $orderedTenants = @(
        $orderedTenants |
            Sort-Object -Property @(
                @{ Expression = { [string] $_.TenantName } }
                @{ Expression = { [string] $_.TenantId } }
            )
    )

    # Bei unterdrückter Einstufung bleibt der Befund leer; es entstehen keine Teilaussagen, die als vollständig
    # erscheinen könnten.
    if ($suppressed) {
        $orderedTenants = @()
    }

    $relationshipCount = 0

    foreach ($orderedTenant in $orderedTenants) {
        $relationshipCount += [int] $orderedTenant.ActiveRelationshipCount
    }

    # Der Zustand unterscheidet drei Lagen: ein belegter Befund, ein belegter Leerbefund und eine unterdrückte Aussage.
    # Nur Verified und Empty beruhen auf vollständigen Inventaren; Suppressed ist ausdrücklich keine Aussage darüber,
    # dass keine unkonfigurierten Tenants existieren.
    $classificationState = if ($suppressed) {
        'Suppressed'
    }
    elseif (@($orderedTenants).Count -gt 0) {
        'Verified'
    }
    else {
        'Empty'
    }

    return [pscustomobject]@{
        ClassificationState               = $classificationState
        UntrackedTenants                  = [object[]] $orderedTenants
        UntrackedTenantCount              = @($orderedTenants).Count
        UntrackedRelationshipCount        = $relationshipCount
        ClassificationSuppressed          = $suppressed
        SuppressionReason                 = $suppressionReason
        ConfiguredTenantIdCount           = $configuredTenantIds.Count
        UnresolvedMembers                 = [object[]] $unresolvedMembers.ToArray()
        AmbiguousMembers                  = [object[]] $ambiguousMembers.ToArray()
        ForeignGoverningRelationshipCount = $foreignCount
        InactiveRelationshipCount         = $inactiveCount
        MalformedRelationshipCount        = $malformedCount
        RelationshipInventoryComplete     = $RelationshipInventoryComplete
        RelationshipInventoryIssue        = $RelationshipInventoryIssue
        TemplateInventoryComplete         = $TemplateInventoryComplete
        TemplateInventoryIssue            = $TemplateInventoryIssue
        Diagnostics                       = [string[]] $diagnostics.ToArray()
    }
}

function Invoke-GovernanceMaintenanceAssessment {
    <#
    .SYNOPSIS
    Führt den finalen gebündelten, rein lesenden Wartungsvergleich eines oder mehrerer konfigurierter Member aus.

    .DESCRIPTION
    Diese Master-only-Fachfunktion trennt Onboarding-Eignung, Beziehungszustand und Requestzustand. Sie liest die
    vollständige Master-Beziehungssammlung höchstens einmal, lädt verwaltete Templates aller benötigten Präfixe einmal,
    indiziert nach Tenant-/Template-/Request-ID und liest Requests einmal je ausgewähltem Member. Konfigurierte
    Member-Identitäten werden einmalig nach Tenant-ID mit FQDN-Fallback indiziert und an alle Assessment-Ebenen vererbt.
    Der FQDN wird niemals als MemberName erzeugt. Jeder Member erhält AssessmentState Maintenance,
    InitialOnboardingRequired, PendingOnboarding oder Failed. Bestehende Beziehungen zu nicht nachverfolgten Templates
    werden über die gemeinsame Wartungszulässigkeit als Current oder Stale bewertet, statt als OtherGroup oder Orphan zu
    verschwinden; ein nicht nachverfolgtes Template ohne Beziehung erzeugt kein Missing. Die Funktion erzeugt nur sichere
    Diagnosedaten, führt keine Member-Anmeldung aus und sendet keine Schreibanforderung.

    .PARAMETER MasterSession
    Aktive Master001-Sitzung.

    .PARAMETER GoverningTenantFqdn
    Primärer Domänenname des Masters zur Konfigurationsprüfung.

    .PARAMETER ConfigurationPath
    Pfad oder Verzeichnis der governanceRelationships.json.

    .PARAMETER GovernedTenantFqdn
    Optionale Eingrenzung auf konfigurierte Member.

    .PARAMETER PrefetchedRelationship
    Optional bereits vollständig gelesener Master-Beziehungsbestand des sichtbaren Menühandlers.

    .PARAMETER PrefetchedMember
    Optionale, bereits konfigurationstreu geordnete und tenant-id-aufgelöste Member-Metadaten.

    .PARAMETER RelationshipInventoryComplete
    Kennzeichnet, ob ein vorab übergebener Beziehungsbestand nachweislich vollständig paginiert gelesen wurde. Ohne
    diesen Beleg wird die UntrackedTenant-Einstufung unterdrückt, statt Vollständigkeit anzunehmen.

    .PARAMETER RelationshipInventoryIssue
    Vorhandener Diagnosetext des vorab übergebenen Beziehungsinventars; wird unverändert weitergereicht.

    .OUTPUTS
    PSCustomObject je ausgewähltem Member im erweiterten, abwärtskompatiblen Vergleichsvertrag. Jedes Ergebnis trägt
    additiv den gemeinsamen Inventarnachweis (TemplateInventoryAvailable, TemplateInventoryComplete,
    TemplateInventoryIssue, TemplatesRead, TemplatesWithValidIdentity, TemplatesWithInvalidIdentity,
    TemplateInventoryCapturedAt, TemplateInventoryIds); bewertete Member zusätzlich RelationshipInventory mit allen
    gelesenen Rohbeziehungen des Members in jedem Status. Genau ein Ergebnis führt den operationellen
    UntrackedTenant-Befund (UntrackedTenantClassificationState, UntrackedTenants, UntrackedTenantCount,
    UntrackedRelationshipCount, UntrackedTenantSuppressed, UntrackedTenantReason, UntrackedTenantDiagnostics,
    UntrackedTenantOwner, RelationshipInventoryComplete, RelationshipInventoryIssue); alle weiteren Ergebnisse tragen
    dieselbe Sammlung, aber Nullzähler und UntrackedTenantOwner = $false.

    .NOTES
    Ein gemeinsamer Template-Inventarfehler kann den vollständigen Lauf abbrechen, weil Orphan-Bewertung dann unsicher ist.
    Die Inventar- und Rohbeziehungsfelder dienen ausschließlich der Bereinigung (Option [4] bleibt unverändert) und
    erzeugen keinen zusätzlichen Microsoft-Graph-Aufruf. Nicht nachverfolgte Templates werden ausschließlich lesend
    bewertet; eine bestehende Beziehung erreicht danach denselben Wartungslebenszyklus wie eine verwaltete Beziehung,
    ein nicht nachverfolgtes Template ohne Beziehung erzeugt jedoch nie ein Missing. Der UntrackedTenant-Befund ist
    informativ und erhöht weder ProcessedMembers noch ActionableMembers.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [string] $ConfigurationPath,

        [string[]] $GovernedTenantFqdn = @(),

        [AllowEmptyCollection()]
        [object[]] $PrefetchedRelationship = @(),

        [AllowEmptyCollection()]
        [object[]] $PrefetchedMember = @(),

        [bool] $RelationshipInventoryComplete = $false,

        [string] $RelationshipInventoryIssue = ''
    )

    Assert-SessionKind -Kind Master -Operation 'Invoke-GovernanceMaintenanceAssessment'
    $configuredMembers = if ($PSBoundParameters.ContainsKey('PrefetchedMember')) {
        @($PrefetchedMember | Where-Object { $null -ne $_ })
    }
    else {
        $configuredMemberParameters = @{
            ConfigurationPath   = $ConfigurationPath
            GoverningTenantFqdn = $GoverningTenantFqdn
        }
        @(Get-GovernanceConfiguredMemberMetadata @configuredMemberParameters)
    }
    $requested = @(
        $GovernedTenantFqdn |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            ForEach-Object { $_.Trim() } |
            Select-Object -Unique
    )
    $selectedMembers = [System.Collections.Generic.List[object]]::new()

    if ($requested.Count -eq 0) {
        foreach ($configuredMember in $configuredMembers) {
            $selectedMembers.Add($configuredMember)
        }
    }
    else {
        foreach ($requestedFqdn in $requested) {
            $configuredMatch = @(
                $configuredMembers |
                    Where-Object {
                        [string]::Equals(
                            [string] $_.MemberTenantFqdn,
                            $requestedFqdn,
                            [System.StringComparison]::OrdinalIgnoreCase
                        )
                    }
            )

            if ($configuredMatch.Count -ne 1) {
                throw "Der Member '$requestedFqdn' steht nicht eindeutig in der geladenen Konfiguration."
            }

            $selectedMembers.Add($configuredMatch[0])
        }
    }

    if ($selectedMembers.Count -eq 0) {
        throw 'Es ist kein konfigurierter Member für den Governance-Vergleich ausgewählt.'
    }

    $memberIdentityIndex = New-GovernanceConfiguredMemberIdentityIndex -ConfiguredMember $configuredMembers
    $memberOrder = @{}

    for ($memberIndex = 0; $memberIndex -lt $selectedMembers.Count; $memberIndex++) {
        $selectedFqdn = [string] $selectedMembers[$memberIndex].MemberTenantFqdn
        $memberOrder[$selectedFqdn.ToLowerInvariant()] = $memberIndex
    }

    $validMembers = [System.Collections.Generic.List[object]]::new()
    $initialResults = [System.Collections.Generic.List[object]]::new()
    $resolvedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $memberWasPrefetched = $PSBoundParameters.ContainsKey('PrefetchedMember')

    foreach ($configuredMember in $selectedMembers) {
        $memberFqdn = [string] $configuredMember.MemberTenantFqdn
        $memberTenantId = [string] (Get-SafeProperty -InputObject $configuredMember -Name 'TenantId')
        $identityParameters = @{
            IdentityIndex   = $memberIdentityIndex
            MemberTenantId  = $memberTenantId
            MemberTenantFqdn = $memberFqdn
        }
        $memberIdentity = Resolve-GovernanceConfiguredMemberIdentity @identityParameters

        if ($memberTenantId -notmatch $script:GuidPattern -and -not $memberWasPrefetched) {
            try {
                $memberTenantId = [string] (Resolve-GovernanceTenantId -Tenant $memberFqdn)
            }
            catch {
                Register-GovernanceOperationError -ErrorRecord $_ -Tenant $memberFqdn
                $failedMember = [pscustomobject]@{
                    MemberName       = $memberIdentity.MemberName
                    MemberTenantFqdn = [string] $memberIdentity.MemberTenantFqdn
                    MemberTenantId   = ''
                    TenantId         = ''
                    Group            = [string] $memberIdentity.Group
                    Prefix           = [string] $memberIdentity.Prefix
                    Mode             = ''
                }
                $resolutionFailure = Protect-SensitiveText -Value $_.Exception.Message
                $resolutionFailureParameters = @{
                    Member      = $failedMember
                    ErrorText   = "Die Tenant-ID von '$memberFqdn' konnte nicht aufgelöst werden: $resolutionFailure"
                    Diagnostics = @(
                        'Konfigurations-Member konnte nicht bewertet werden.'
                    ) + @($memberIdentity.Diagnostics)
                }
                $initialResults.Add((New-GovernanceComparisonFailedResult @resolutionFailureParameters))
                continue
            }
        }
        $resolvedIdentityParameters = @{
            IdentityIndex    = $memberIdentityIndex
            MemberTenantId   = $memberTenantId
            MemberTenantFqdn = $memberFqdn
        }
        $memberIdentity = Resolve-GovernanceConfiguredMemberIdentity @resolvedIdentityParameters

        if (
            $memberIdentity.IdentityResolved -and
            -not [string]::IsNullOrWhiteSpace($memberTenantId) -and
            -not $memberIdentityIndex.AmbiguousTenantId.Contains($memberTenantId) -and
            -not $memberIdentityIndex.MemberByTenantId.ContainsKey($memberTenantId)
        ) {
            $memberIdentityIndex.MemberByTenantId.Add($memberTenantId, $memberIdentity)
        }

        $preflightParameters = @{
            MemberFqdn     = $memberFqdn
            MemberTenantId = $memberTenantId
            MasterTenantId = $MasterSession.TenantId
        }
        $preflight = Get-MemberPreflightError @preflightParameters

        if ($preflight) {
            $failedMember = [pscustomobject]@{
                MemberName       = $memberIdentity.MemberName
                MemberTenantFqdn = [string] $memberIdentity.MemberTenantFqdn
                MemberTenantId   = $memberTenantId
                TenantId         = $memberTenantId
                Group            = [string] $memberIdentity.Group
                Prefix           = [string] $memberIdentity.Prefix
                Mode             = ''
            }

            # Die Diagnosezeilen werden vor dem Aufruf zusammengeführt. In einer Befehlsaufruf-Zeile würde ein
            # ungeklammerter + Operator als Positionsargument gelesen und die Parameterbindung abbrechen; die
            # vorherige Zuweisung hält die Verkettung in Ausdrucksform. Eine nicht auflösbare konfigurierte Identität
            # muss zu einem strukturierten Failed-Ergebnis führen, damit der Vergleich fortgesetzt werden kann und
            # der tatsächliche Grund sichtbar bleibt.
            $preflightDiagnostics = @(
                "Member-Tenant-ID konnte nicht für $memberFqdn bestätigt werden."
            ) + @($memberIdentity.Diagnostics)
            $initialResults.Add(
                (New-GovernanceComparisonFailedResult -Member $failedMember -ErrorText $preflight -Diagnostics $preflightDiagnostics)
            )
            continue
        }

        $memberCopy = $configuredMember.PSObject.Copy()
        $memberGroup = if ($memberIdentity.IdentityResolved) {
            [string] $memberIdentity.Group
        }
        else {
            [string] $configuredMember.Group
        }
        $memberPrefix = if ($memberIdentity.IdentityResolved) {
            [string] $memberIdentity.Prefix
        }
        else {
            [string] $configuredMember.Prefix
        }
        $memberCopy | Add-Member -MemberType NoteProperty -Name 'TenantId' -Value $memberTenantId -Force
        $memberCopy | Add-Member -MemberType NoteProperty -Name 'MemberTenantFqdn' -Value (
            [string] $memberIdentity.MemberTenantFqdn
        ) -Force
        $memberCopy | Add-Member -MemberType NoteProperty -Name 'MemberName' -Value $memberIdentity.MemberName -Force
        $memberCopy | Add-Member -MemberType NoteProperty -Name 'MemberTenantId' -Value $memberTenantId -Force
        $memberCopy | Add-Member -MemberType NoteProperty -Name 'Group' -Value $memberGroup -Force
        $memberCopy | Add-Member -MemberType NoteProperty -Name 'Prefix' -Value $memberPrefix -Force
        $memberCopy | Add-Member -MemberType NoteProperty -Name 'IdentityDiagnostics' -Value @(
            $memberIdentity.Diagnostics
        ) -Force
        $validMembers.Add($memberCopy)
        $null = $resolvedIds.Add($memberTenantId)
    }

    if ($validMembers.Count -eq 0) {
        # Ohne gültigen Member wird kein Template gelesen; das fehlende Inventar bleibt für Option [6] sichtbar.
        foreach ($initialResult in $initialResults) {
            $initialResult | Add-Member -Force -NotePropertyMembers ([ordered]@{
                    TemplateInventoryAvailable   = $false
                    TemplateInventoryComplete    = $false
                    TemplateInventoryIssue       = 'Das Template-Inventar wurde nicht gelesen, weil kein Member gültig ausgewählt war.'
                    TemplatesRead                = 0
                    TemplatesWithValidIdentity   = 0
                    TemplatesWithInvalidIdentity = 0
                    TemplateInventoryCapturedAt  = $null
                    TemplateInventoryIds         = [string[]] @()
                })
        }

        return $initialResults.ToArray()
    }

    # Der Beziehungsbestand wird genau einmal vollständig paginiert gelesen. Die Vollständigkeit stammt ausschließlich
    # aus dem Nachweis von Get-GovernanceCompleteGraphCollection (Complete, Error, NextLinkRepeated) und wird nie
    # angenommen. Ein vorab übergebener Bestand gilt nur dann als vollständig, wenn der Aufrufer die Vollständigkeit
    # ausdrücklich belegt; ohne diesen Beleg wird die UntrackedTenant-Einstufung unterdrückt.
    if ($PSBoundParameters.ContainsKey('PrefetchedRelationship')) {
        $relationshipInventory = @($PrefetchedRelationship | Where-Object { $null -ne $_ })
        $relationshipInventoryComplete = [bool] $RelationshipInventoryComplete
        $relationshipInventoryIssue = [string] $RelationshipInventoryIssue

        if (-not $relationshipInventoryComplete -and [string]::IsNullOrWhiteSpace($relationshipInventoryIssue)) {
            $relationshipInventoryIssue = (
                'Der vorab übergebene Beziehungsbestand belegt seine Vollständigkeit nicht.'
            )
        }
    }
    else {
        $relationshipRead = Get-GovernanceCompleteGraphCollection -Uri $script:RelationshipsEndpoint
        $relationshipInventoryComplete = [bool] $relationshipRead.Complete
        $relationshipInventoryIssue = [string] $relationshipRead.Error
        $relationshipInventory = [System.Collections.Generic.List[object]]::new()

        foreach ($readRelationship in @($relationshipRead.Items)) {
            if ($null -eq $readRelationship) {
                continue
            }

            $readGoverningId = [string] (Get-SafeProperty -InputObject $readRelationship -Name 'governingTenantId')

            if (
                -not [string]::IsNullOrWhiteSpace([string] $MasterSession.TenantId) -and
                -not [string]::Equals(
                    $readGoverningId,
                    [string] $MasterSession.TenantId,
                    [System.StringComparison]::OrdinalIgnoreCase
                )
            ) {
                continue
            }

            Register-SnapshotRoleId -Snapshot (Get-SafeProperty -InputObject $readRelationship -Name 'policySnapshot')
            $relationshipInventory.Add($readRelationship)
        }

        $relationshipInventory = @($relationshipInventory)
    }
    $relationshipsByMember = @{}

    foreach ($relationship in $relationshipInventory) {
        $governedTenantId = [string] (Get-SafeProperty -InputObject $relationship -Name 'governedTenantId')

        if (-not $resolvedIds.Contains($governedTenantId)) {
            continue
        }

        if (-not $relationshipsByMember.ContainsKey($governedTenantId)) {
            $relationshipsByMember[$governedTenantId] = [System.Collections.Generic.List[object]]::new()
        }

        $relationshipsByMember[$governedTenantId].Add($relationship)
    }

    $requiredPrefixes = @(
        $validMembers |
            ForEach-Object { [string] $_.Prefix } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            Select-Object -Unique
    )
    $allKnownTemplates = [System.Collections.Generic.List[object]]::new()
    $allManagedTemplates = @()
    $templateStatistic = @{}

    if ($requiredPrefixes.Count -gt 0) {
        $templateParameters = @{
            Prefix      = $requiredPrefixes
            AllTemplate = $allKnownTemplates
            Statistic   = $templateStatistic
        }
        $allManagedTemplates = @(Get-ManagedTemplate @templateParameters)
    }
    else {
        $allKnownTemplates = [System.Collections.Generic.List[object]]::new()
    }

    if ($allKnownTemplates.Count -eq 0) {
        $message = (
            'Master001 hat kein einziges Governance-Policy-Template geliefert. Orphan- und Empty-Bewertung ist ' +
            'ohne zuverlässige Template-Basis nicht möglich.'
        )
        throw $message
    }

    # Nachweis des vollständig gelesenen Template-Inventars für die Orphan-/Empty-Bereinigung der Option [6] festhalten.
    # Ein gelesenes Template ohne gültige ID verhindert jeden Orphan-Nachweis, weil es die gesuchte Policy sein könnte.
    $templateInventoryCapturedAt = [DateTime]::UtcNow
    $templateInventoryIds = [System.Collections.Generic.List[string]]::new()
    $templatesWithInvalidIdentity = 0

    foreach ($inventoryTemplate in $allKnownTemplates) {
        $inventoryTemplateId = [string] (Get-SafeProperty -InputObject $inventoryTemplate -Name 'Id')

        if ($inventoryTemplateId -match $script:SafeIdPattern) {
            $templateInventoryIds.Add($inventoryTemplateId)
        }
        else {
            $templatesWithInvalidIdentity++
        }
    }

    $templateInventoryEvidence = [ordered]@{
        TemplateInventoryAvailable   = $true
        TemplateInventoryComplete    = $templatesWithInvalidIdentity -eq 0
        TemplateInventoryIssue       = if ($templatesWithInvalidIdentity -eq 0) {
            ''
        }
        else {
            "$templatesWithInvalidIdentity gelesene(s) Template(s) ohne gültige Template-ID; das Template-Inventar ist für Orphan- und Empty-Nachweise unvollständig."
        }
        TemplatesRead                = $allKnownTemplates.Count
        TemplatesWithValidIdentity   = $templateInventoryIds.Count
        TemplatesWithInvalidIdentity = $templatesWithInvalidIdentity
        TemplateInventoryCapturedAt  = $templateInventoryCapturedAt
        TemplateInventoryIds         = [string[]] $templateInventoryIds.ToArray()
    }

    $templatesByPrefix = @{}

    foreach ($requiredPrefix in $requiredPrefixes) {
        $templatesByPrefix[$requiredPrefix] = @(
            $allManagedTemplates |
                Where-Object {
                    [string]::Equals(
                        (Get-GovernanceTemplatePrefixForName -DisplayName ([string] $_.DisplayName) -Prefix $requiredPrefixes),
                        $requiredPrefix,
                        [System.StringComparison]::OrdinalIgnoreCase
                    )
                }
        )
    }

    $globalTemplateDiagnostics = [System.Collections.Generic.List[string]]::new()

    if ([int] (Get-SafeProperty -InputObject $templateStatistic -Name 'Malformed' -Default 0) -gt 0) {
        $globalTemplateDiagnostics.Add(
            'Verwaltet benannte Templates ohne gültige Template-ID wurden aus den normalisierten Ergebnissen ausgeschlossen.'
        )
    }

    $results = [System.Collections.Generic.List[object]]::new()

    foreach ($initialResult in $initialResults) {
        $results.Add($initialResult)
    }

    foreach ($member in $validMembers) {
        try {
            $memberStarted = [DateTime]::UtcNow
        $memberFqdn = [string] $member.MemberTenantFqdn
        $memberTenantId = [string] $member.TenantId
        $prefix = [string] $member.Prefix
        $templates = @($templatesByPrefix[$prefix])
        $memberRelationships = if ($relationshipsByMember.ContainsKey($memberTenantId)) {
            @($relationshipsByMember[$memberTenantId])
        }
        else {
            @()
        }
        $activeAny = @(
            $memberRelationships |
                Where-Object {
                    [string]::Equals(
                        [string] (Get-SafeProperty -InputObject $_ -Name 'status'),
                        'active',
                        [System.StringComparison]::OrdinalIgnoreCase
                    )
                }
        )
        if ($templates.Count -eq 0) {
            $failedMember = [pscustomobject]@{
                MemberName       = $member.MemberName
                MemberTenantFqdn = $memberFqdn
                MemberTenantId   = $memberTenantId
                TenantId         = $memberTenantId
                Group            = [string] $member.Group
                Prefix           = $prefix
                Mode             = if ($activeAny.Count -gt 0) { 'reconciliation' } else { 'onboarding' }
            }
            $failureParameters = @{
                Member      = $failedMember
                ErrorText   = "Für das konfigurierte Präfix '$prefix' wurde kein verwaltetes Governance-Policy-Template geliefert."
                Diagnostics = @(
                    "MemberTenantId=$memberTenantId"
                    'Der gemeinsame Template-Bestand war lesbar, aber nicht für diese Tenant-Gruppe.'
                ) + @($globalTemplateDiagnostics) + @(
                    Get-SafeArray -InputObject $member -Name 'IdentityDiagnostics'
                )
            }
            $results.Add((New-GovernanceComparisonFailedResult @failureParameters))
            continue
        }

        $requests = @()

        try {
            $requestParameters = @{
                Kind              = 'Master'
                GoverningTenantId = $MasterSession.TenantId
                GovernedTenantId  = $memberTenantId
            }
            $requests = @(Get-GovernanceRequest @requestParameters)
        }
        catch {
            Register-GovernanceOperationError -ErrorRecord $_ -Tenant $memberFqdn
            $failureText = Protect-SensitiveText -Value (
                Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
            )
            $failedMember = [pscustomobject]@{
                MemberName       = $member.MemberName
                MemberTenantFqdn = $memberFqdn
                MemberTenantId   = $memberTenantId
                TenantId         = $memberTenantId
                Group            = [string] $member.Group
                Prefix           = $prefix
                Mode             = if ($activeAny.Count -gt 0) { 'reconciliation' } else { 'onboarding' }
            }
            $failureParameters = @{
                Member      = $failedMember
                ErrorText   = "Die Governance-Requests konnten im Master nicht gelesen werden: $failureText"
                Diagnostics = @(
                    "MemberTenantId=$memberTenantId"
                    'Request-Auswertung unvollständig.'
                ) + @(Get-SafeArray -InputObject $member -Name 'IdentityDiagnostics')
            }
            $results.Add((New-GovernanceComparisonFailedResult @failureParameters))
            continue
        }

        $applicableTemplateIds = [System.Collections.Generic.HashSet[string]]::new(
            [System.StringComparer]::OrdinalIgnoreCase
        )

        foreach ($template in $templates) {
            $null = $applicableTemplateIds.Add([string] $template.Id)
        }

        $allPending = @(
            $requests |
                Where-Object {
                    $requestExpiration = Get-SafeProperty -InputObject $_ -Name 'ExpirationUtc'
                    [string]::Equals(
                        [string] (Get-SafeProperty -InputObject $_ -Name 'Status'),
                        'pending',
                        [System.StringComparison]::OrdinalIgnoreCase
                    ) -and
                    $null -ne $requestExpiration -and
                    ([DateTime] $requestExpiration).ToUniversalTime() -gt [DateTime]::UtcNow
                }
        )

        if ($activeAny.Count -eq 0) {
            $initialPending = @(
                $allPending |
                    Where-Object {
                        $applicableTemplateIds.Contains([string] (Get-SafeProperty -InputObject $_ -Name 'PolicyId'))
                    }
            )
            $assessmentState = if ($initialPending.Count -gt 0) {
                'PendingOnboarding'
            }
            else {
                'InitialOnboardingRequired'
            }
            $assessmentReason = if ($initialPending.Count -gt 0) {
                "Keine aktive Beziehung; $($initialPending.Count) ausstehende initiale Request(s) für die konfigurierte Tenant-Gruppe."
            }
            else {
                'Keine aktive Governance-Beziehung und kein passender initial ausstehender Request.'
            }
            $diagnostics = @(
                "ActiveRelationships=0"
                "ApplicablePendingRequests=$($initialPending.Count)"
                'Einladungsstatus wird durch den schreibfreien Vergleich nicht gelesen; Option [1] validiert ihn vollständig.'
            ) + @($globalTemplateDiagnostics) + @(
                Get-SafeArray -InputObject $member -Name 'IdentityDiagnostics'
            )
            $emptyReconciliation = [pscustomobject]@{
                Missing        = @()
                Stale          = @()
                Current        = @()
                PendingRequest = @()
                Orphan         = @()
                Empty          = @()
                OtherGroup     = @()
                EmptyTemplate  = @()
                Work           = @()
            }
            $completedAt = [DateTime]::UtcNow
            $counts = Get-GovernanceComparisonCounts -Assessment @()
            $counts.PendingRequest = $initialPending.Count
            $results.Add([pscustomobject]@{
                    Member              = $memberFqdn
                    MemberTenantId      = $memberTenantId
                    Mode                = 'onboarding'
                    Group               = [string] $member.Group
                    Prefix              = $prefix
                    TemplatesLoaded     = $true
                    Templates           = $templates
                    Reconciliation      = $emptyReconciliation
                    Error               = ''
                    MemberName          = $member.MemberName
                    MemberTenantFqdn    = $memberFqdn
                    AssessmentState     = $assessmentState
                    AssessmentReason    = $assessmentReason
                    MaintenanceEligible = $false
                    Counts              = $counts
                    Assessments         = @()
                    PendingRequestIds   = [string[]] @($initialPending | ForEach-Object { [string] $_.Id })
                    Requests            = [object[]] @($requests)
                    Diagnostics         = [string[]] $diagnostics
                    RelationshipInventory = [object[]] @($memberRelationships)
                    StartedAt           = $memberStarted
                    CompletedAt         = $completedAt
                    Duration            = $completedAt - $memberStarted
                })
            continue
        }

        $reconciliationParameters = @{
            Template      = $templates
            KnownTemplate = $allKnownTemplates.ToArray()
            Relationship  = $memberRelationships
            Request       = $allPending
        }
        $legacyReconciliation = Get-ReconciliationPlan @reconciliationParameters
        $assessments = [System.Collections.Generic.List[object]]::new()
        $knownIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $managedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $templateNameById = @{}

        foreach ($knownTemplate in $allKnownTemplates) {
            $knownId = [string] $knownTemplate.Id

            if (-not [string]::IsNullOrWhiteSpace($knownId)) {
                $null = $knownIds.Add($knownId)
                $templateNameById[$knownId] = [string] $knownTemplate.DisplayName
            }
        }

        foreach ($managedTemplate in $templates) {
            $managedId = [string] $managedTemplate.Id
            $null = $managedIds.Add($managedId)
            $managedTemplateState = [string] (
                Get-SafeProperty -InputObject $managedTemplate -Name 'TemplateManagementState'
            )

            # Fehlt die additiv mitgeführte Klassifikation, wird sie aus demselben Objekt nachgezogen; der Name allein
            # entscheidet nie über die Wartungszulässigkeit.
            if ([string]::IsNullOrWhiteSpace($managedTemplateState)) {
                $managedTemplateState = [string] (
                    Get-GovernanceTemplateManagementClassification -Template $managedTemplate
                ).TemplateManagementState
            }

            $assessmentParameters = @{
                Member                  = $member
                Template                = $managedTemplate
                Relationship            = $memberRelationships
                Request                 = $requests
                TemplateManagementState = $managedTemplateState
            }
            $assessmentItem = New-GovernanceMaintenanceAssessmentItem @assessmentParameters
            $assessments.Add($assessmentItem)
        }

        $anomalousRelationshipsByPolicy = @{}

        foreach ($activeRelationship in $activeAny) {
            if (-not (Test-ManagedRelationship -Relationship $activeRelationship)) {
                continue
            }

            $policyId = [string] (Get-RelationshipPolicy -Relationship $activeRelationship).PolicyId

            if ($managedIds.Contains($policyId)) {
                continue
            }

            if (-not $anomalousRelationshipsByPolicy.ContainsKey($policyId)) {
                $anomalousRelationshipsByPolicy[$policyId] =
                    [System.Collections.Generic.List[object]]::new()
            }

            $anomalousRelationshipsByPolicy[$policyId].Add($activeRelationship)
        }

        # Vollständiger Template-Bestand als Index für die gemeinsame Wartungszulässigkeit. Der Bestand enthält alle
        # gelesenen Templates einschließlich nicht nachverfolgter; die Konfiguration entfernt kein Objekt.
        $knownTemplateById = [System.Collections.Generic.Dictionary[string, object]]::new(
            [System.StringComparer]::OrdinalIgnoreCase
        )

        foreach ($knownTemplate in $allKnownTemplates) {
            $knownTemplateKey = [string] (Get-SafeProperty -InputObject $knownTemplate -Name 'Id')

            if (
                -not [string]::IsNullOrWhiteSpace($knownTemplateKey) -and
                -not $knownTemplateById.ContainsKey($knownTemplateKey)
            ) {
                $knownTemplateById[$knownTemplateKey] = $knownTemplate
            }
        }

        $templateInventoryComplete = $templatesWithInvalidIdentity -eq 0

        foreach ($policyId in @($anomalousRelationshipsByPolicy.Keys)) {
            $anomalousRelationships = @($anomalousRelationshipsByPolicy[$policyId])
            $selectedAnomaly = $anomalousRelationships[0]
            $policyIdentityAvailable = -not [string]::IsNullOrWhiteSpace([string] $policyId)
            $knownTemplateEntry = if ($policyIdentityAvailable -and $knownTemplateById.ContainsKey($policyId)) {
                $knownTemplateById[$policyId]
            }
            else {
                $null
            }
            $knownTemplateState = if ($null -ne $knownTemplateEntry) {
                [string] (Get-SafeProperty -InputObject $knownTemplateEntry -Name 'TemplateManagementState')
            }
            else {
                ''
            }

            # Fehlt die additiv mitgeführte Klassifikation, wird sie aus demselben vollständigen Bestand nachgezogen.
            if ($null -ne $knownTemplateEntry -and [string]::IsNullOrWhiteSpace($knownTemplateState)) {
                $knownTemplateState = [string] (
                    Get-GovernanceTemplateManagementClassification -Template $knownTemplateEntry
                ).TemplateManagementState
            }

            # Ein vorhandenes, aber nicht nachverfolgtes Template wird über die gemeinsame Wartungszulässigkeit als
            # Current oder Stale bewertet. OtherGroup bleibt ausschließlich einem vorhandenen verwalteten Template einer
            # anderen konfigurierten Tenant-Gruppe vorbehalten.
            if (
                $null -ne $knownTemplateEntry -and
                $knownTemplateState -eq 'UntrackedTemplate'
            ) {
                $eligibilityParameters = @{
                    Relationship                = $selectedAnomaly
                    GoverningTenantId           = [string] $MasterSession.TenantId
                    GovernedTenantId            = $memberTenantId
                    ConfiguredMember            = $member
                    TemplateInventory           = [pscustomobject]@{
                        TemplateById              = $knownTemplateById
                        TemplateInventoryComplete = $templateInventoryComplete
                    }
                    # Die Duplikatfrage ist auf genau diesen Member begrenzt. Die Member-Liste entstammt demselben
                    # vollständigen Beziehungslesevorgang und ist für diese Frage deshalb vollständig; ein zusätzlicher
                    # Graph-Aufruf entsteht nicht.
                    RelationshipInventory       = $memberRelationships
                    RelationshipInventoryComplete = $true
                }
                $eligibility = Test-GovernanceRelationshipMaintenanceEligibility @eligibilityParameters
                $untrackedRequestState = Get-GovernanceComparisonRequestState -Request $requests -TemplateId $policyId
                $untrackedRelationshipState = if ($eligibility.MaintenanceEligible) {
                    [string] $eligibility.MaintenanceState
                }
                else {
                    'DataUnavailable'
                }
                $untrackedDiagnostics = [System.Collections.Generic.List[string]]::new()

                foreach ($eligibilityReason in @($eligibility.BlockingReasons)) {
                    $untrackedDiagnostics.Add([string] $eligibilityReason)
                }

                foreach ($untrackedRequestDiagnostic in @($untrackedRequestState.Diagnostics)) {
                    $untrackedDiagnostics.Add([string] $untrackedRequestDiagnostic)
                }

                $untrackedReason = if ($eligibility.MaintenanceEligible) {
                    if ($untrackedRelationshipState -eq 'Current') {
                        "Die aktive Beziehung verwendet bereits die aktuelle Version '$($eligibility.CurrentTemplateVersion)' des nicht nachverfolgten Templates."
                    }
                    else {
                        "Die aktive Beziehung verwendet Version '$($eligibility.RelationshipVersion)', das nicht nachverfolgte Template Version '$($eligibility.CurrentTemplateVersion)'."
                    }
                }
                else {
                    (@($eligibility.BlockingReasons) -join ' ')
                }

                $assessments.Add([pscustomobject]@{
                        MemberName                       = $member.MemberName
                        MemberTenantFqdn                 = $memberFqdn
                        MemberTenantId                   = $memberTenantId
                        TemplateId                       = $policyId
                        TemplateDisplayName              = [string] (
                            Get-SafeProperty -InputObject $knownTemplateEntry -Name 'DisplayName'
                        )
                        DesiredTemplateVersion           = $eligibility.CurrentTemplateVersion
                        RelationshipState                = $untrackedRelationshipState
                        RequestState                     = [string] $untrackedRequestState.State
                        RelationshipIds                  = [string[]] @(
                            $anomalousRelationships |
                                ForEach-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'id') }
                        )
                        ActiveRelationshipCount          = $anomalousRelationships.Count
                        SelectedRelationshipId           = [string] (
                            Get-SafeProperty -InputObject $selectedAnomaly -Name 'id'
                        )
                        CurrentRelationshipVersion       = $eligibility.RelationshipVersion
                        RequestIds                       = [string[]] $untrackedRequestState.RequestIds
                        PendingRequestIds                = [string[]] $untrackedRequestState.PendingRequestIds
                        PendingRequestCount              = [int] $untrackedRequestState.PendingRequestCount
                        DuplicateActiveRelationships     = $anomalousRelationships.Count -gt 1
                        DuplicatePendingRequests         = $untrackedRequestState.State -eq 'DuplicatePending'
                        # Die Zuweisungsverfügbarkeit stammt aus demselben vollständigen Inventar wie Version und
                        # Klassifikation; sie wird nie angenommen, sondern nur aus vorhandenen Fakten abgeleitet.
                        AssignmentDataAvailable          = (
                            [bool] (Get-SafeProperty -InputObject $knownTemplateEntry -Name 'RoleAssignmentsAvailable' -Default $true) -and
                            [bool] (Get-SafeProperty -InputObject $knownTemplateEntry -Name 'ApplicationAssignmentsAvailable' -Default $true)
                        )
                        TemplateDataAvailable            = $true
                        TemplateEmpty                    = (
                            [int] (Get-SafeProperty -InputObject $knownTemplateEntry -Name 'RoleCount' -Default 0) -eq 0 -and
                            [int] (Get-SafeProperty -InputObject $knownTemplateEntry -Name 'ApplicationCount' -Default 0) -eq 0
                        )
                        ActionRequired                   = (
                            $untrackedRelationshipState -eq 'Stale' -or
                            $anomalousRelationships.Count -gt 1 -or
                            $untrackedRequestState.State -in @('Pending', 'DuplicatePending', 'Unknown')
                        )
                        ClassificationReason             = $untrackedReason
                        Diagnostics                      = [string[]] $untrackedDiagnostics.ToArray()
                        Template                         = $knownTemplateEntry
                        Relationships                    = [object[]] $anomalousRelationships
                        Requests                         = [object[]] $untrackedRequestState.MatchingRequests
                        TemplateManagementState          = 'UntrackedTemplate'
                        MaintenanceEligible              = [bool] $eligibility.MaintenanceEligible
                        MaintenanceState                 = [string] $eligibility.MaintenanceState
                        MaintenanceBlockingReasons       = [string[]] @($eligibility.BlockingReasons)
                        MaintenanceBlockingReasonCodes   = [string[]] @($eligibility.BlockingReasonCodes)
                    })
                continue
            }

            $relationshipState = if (-not $policyIdentityAvailable) {
                'DataUnavailable'
            }
            elseif ($knownIds.Contains($policyId)) {
                'OtherGroup'
            }
            else {
                'Orphan'
            }
            $anomalyRequestState = if ($policyIdentityAvailable) {
                Get-GovernanceComparisonRequestState -Request $requests -TemplateId $policyId
            }
            else {
                [pscustomobject]@{
                    State              = 'None'
                    MatchingRequests   = [object[]] @()
                    PendingRequests    = [object[]] @()
                    RequestIds         = [string[]] @()
                    PendingRequestIds  = [string[]] @()
                    PendingRequestCount = 0
                    Diagnostics        = [string[]] @(
                        'Die aktive Beziehung besitzt keine lesbare Template-ID.'
                    )
                }
            }
            $assessmentItem = [pscustomobject]@{
                MemberName                   = $member.MemberName
                MemberTenantFqdn             = $memberFqdn
                MemberTenantId               = $memberTenantId
                TemplateId                   = $policyId
                TemplateDisplayName          = if ($templateNameById.ContainsKey($policyId)) {
                    [string] $templateNameById[$policyId]
                }
                else {
                    'Nicht verfügbar'
                }
                DesiredTemplateVersion       = $null
                RelationshipState            = $relationshipState
                RequestState                 = [string] $anomalyRequestState.State
                RelationshipIds              = [string[]] @(
                    $anomalousRelationships |
                        ForEach-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'id') }
                )
                ActiveRelationshipCount      = $anomalousRelationships.Count
                SelectedRelationshipId       = [string] (Get-SafeProperty -InputObject $selectedAnomaly -Name 'id')
                CurrentRelationshipVersion   = (Get-RelationshipPolicy -Relationship $selectedAnomaly).Version
                RequestIds                   = [string[]] $anomalyRequestState.RequestIds
                PendingRequestIds            = [string[]] $anomalyRequestState.PendingRequestIds
                PendingRequestCount          = [int] $anomalyRequestState.PendingRequestCount
                DuplicateActiveRelationships = $anomalousRelationships.Count -gt 1
                DuplicatePendingRequests     = $anomalyRequestState.State -eq 'DuplicatePending'
                AssignmentDataAvailable      = $true
                TemplateDataAvailable        = $knownIds.Contains($policyId)
                TemplateEmpty                = $false
                ActionRequired               = (
                    $relationshipState -in @('Orphan', 'DataUnavailable') -or
                    $anomalousRelationships.Count -gt 1 -or
                    $anomalyRequestState.State -in @('Pending', 'DuplicatePending', 'Unknown')
                )
                ClassificationReason         = if ($relationshipState -eq 'DataUnavailable') {
                    'Die aktive Beziehung besitzt keine lesbare Template-ID.'
                }
                elseif ($relationshipState -eq 'Orphan') {
                    "Die aktive Beziehung verweist auf die unbekannte Template-ID '$policyId'."
                }
                else {
                    "Die aktive Beziehung verweist auf das bekannte Template '$policyId' außerhalb der Tenant-Gruppe."
                }
                Diagnostics                  = [string[]] $anomalyRequestState.Diagnostics
                Template                     = $null
                Relationships                = [object[]] $anomalousRelationships
                Requests                     = [object[]] $anomalyRequestState.MatchingRequests
            }
            $assessments.Add($assessmentItem)
        }

        $dataUnavailableIds = [System.Collections.Generic.HashSet[string]]::new(
            [System.StringComparer]::OrdinalIgnoreCase
        )

        foreach ($assessment in $assessments) {
            if ([string] $assessment.RelationshipState -eq 'DataUnavailable') {
                $null = $dataUnavailableIds.Add([string] $assessment.TemplateId)
            }
        }

        if ($dataUnavailableIds.Count -gt 0) {
            $legacyReconciliation = [pscustomobject]@{
                Missing = @($legacyReconciliation.Missing | Where-Object { -not $dataUnavailableIds.Contains([string] $_.Id) })
                Stale = @($legacyReconciliation.Stale | Where-Object { -not $dataUnavailableIds.Contains([string] $_.Template.Id) })
                Current = @($legacyReconciliation.Current | Where-Object { -not $dataUnavailableIds.Contains([string] $_.Template.Id) })
                PendingRequest = @($legacyReconciliation.PendingRequest | Where-Object { -not $dataUnavailableIds.Contains([string] $_.Template.Id) })
                Orphan = @(
                    $legacyReconciliation.Orphan |
                        Where-Object {
                            -not $dataUnavailableIds.Contains(
                                [string] (Get-RelationshipPolicy -Relationship $_).PolicyId
                            )
                        }
                )
                Empty = @($legacyReconciliation.Empty | Where-Object { -not $dataUnavailableIds.Contains([string] $_.Template.Id) })
                OtherGroup = @(
                    $legacyReconciliation.OtherGroup |
                        Where-Object {
                            -not $dataUnavailableIds.Contains(
                                [string] (Get-RelationshipPolicy -Relationship $_).PolicyId
                            )
                        }
                )
                EmptyTemplate = @($legacyReconciliation.EmptyTemplate | Where-Object { -not $dataUnavailableIds.Contains([string] $_.Id) })
                Work = @($legacyReconciliation.Work | Where-Object { -not $dataUnavailableIds.Contains([string] $_.Template.Id) })
            }
        }

        $counts = Get-GovernanceComparisonCounts -Assessment $assessments.ToArray()
        $memberCompleted = [DateTime]::UtcNow
        $memberDiagnostics = [System.Collections.Generic.List[string]]::new()

        foreach ($identityDiagnostic in @(
                Get-SafeArray -InputObject $member -Name 'IdentityDiagnostics'
            )) {
            $memberDiagnostics.Add([string] $identityDiagnostic)
        }

        foreach ($templateDiagnostic in $globalTemplateDiagnostics) {
            $memberDiagnostics.Add([string] $templateDiagnostic)
        }

        foreach ($assessment in $assessments) {
            foreach ($assessmentDiagnostic in @($assessment.Diagnostics)) {
                $memberDiagnostics.Add(
                    "$($assessment.TemplateId): $([string] $assessmentDiagnostic)"
                )
            }
        }

        $results.Add([pscustomobject]@{
                Member              = $memberFqdn
                MemberTenantId      = $memberTenantId
                Mode                = 'reconciliation'
                Group               = [string] $member.Group
                Prefix              = $prefix
                TemplatesLoaded     = $allKnownTemplates.Count -gt 0
                Templates           = $templates
                Reconciliation      = $legacyReconciliation
                Error               = ''
                MemberName          = $member.MemberName
                MemberTenantFqdn    = $memberFqdn
                AssessmentState     = 'Maintenance'
                AssessmentReason    = 'Mindestens eine aktive Governance-Beziehung ist vorhanden.'
                MaintenanceEligible = $true
                Counts              = $counts
                Assessments         = $assessments.ToArray()
                PendingRequestIds   = [string[]] @(
                    $assessments |
                        ForEach-Object { @($_.PendingRequestIds) } |
                        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
                )
                Requests            = [object[]] @($requests)
                Diagnostics         = [string[]] $memberDiagnostics.ToArray()
                RelationshipInventory = [object[]] @($memberRelationships)
                StartedAt           = $memberStarted
                CompletedAt         = $memberCompleted
                Duration            = $memberCompleted - $memberStarted
            })
        }
        catch {
            Register-GovernanceOperationError -ErrorRecord $_ -Tenant ([string] $member.MemberTenantFqdn)
            $failureMessage = Protect-SensitiveText -Value $_.Exception.Message
            $failedMember = [pscustomobject]@{
                MemberName       = $member.MemberName
                MemberTenantFqdn = [string] $member.MemberTenantFqdn
                MemberTenantId   = [string] $member.TenantId
                TenantId         = [string] $member.TenantId
                Group            = [string] $member.Group
                Prefix           = [string] $member.Prefix
                Mode             = 'reconciliation'
            }
            $failureParameters = @{
                Member      = $failedMember
                ErrorText   = "Der Member-Vergleich konnte nicht vollständig ausgewertet werden: $failureMessage"
                Diagnostics = @(
                    'Die übrigen ausgewählten Member werden unabhängig weiter ausgewertet.'
                ) + @(Get-SafeArray -InputObject $member -Name 'IdentityDiagnostics')
            }
            $results.Add((New-GovernanceComparisonFailedResult @failureParameters))
        }
    }

    # Den gemeinsamen Inventarnachweis additiv an jedes Member-Ergebnis anhängen; Option [4] wertet ihn nicht aus.
    foreach ($assessmentResult in $results) {
        $assessmentResult | Add-Member -Force -NotePropertyMembers $templateInventoryEvidence
    }

    # Zweite, rein lesende Abgleichsrichtung Master→Konfiguration. Sie verwendet ausschließlich den bereits gelesenen
    # Beziehungsbestand und die vollständige Konfiguration; es entsteht kein zusätzlicher Graph-Aufruf. Die
    # Mitgliedschaftsgrenze ist ausdrücklich $configuredMembers und nicht $selectedMembers: ein nicht ausgewählter
    # Member bleibt konfiguriert und wird nie als UntrackedTenant eingestuft.
    $globalTemplateById = [System.Collections.Generic.Dictionary[string, object]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )

    foreach ($globalTemplate in $allKnownTemplates) {
        $globalTemplateKey = [string] (Get-SafeProperty -InputObject $globalTemplate -Name 'Id')

        if (
            -not [string]::IsNullOrWhiteSpace($globalTemplateKey) -and
            -not $globalTemplateById.ContainsKey($globalTemplateKey)
        ) {
            $globalTemplateById[$globalTemplateKey] = $globalTemplate
        }
    }

    $reconciliationParameters = @{
        MasterTenantId                = [string] $MasterSession.TenantId
        Relationship                  = @($relationshipInventory)
        RelationshipInventoryComplete = $relationshipInventoryComplete
        RelationshipInventoryIssue    = $relationshipInventoryIssue
        ConfiguredMember              = @($configuredMembers)
        TemplateById                  = $globalTemplateById
        TemplateInventoryComplete     = [bool] $templateInventoryEvidence.TemplateInventoryComplete
        TemplateInventoryIssue        = [string] $templateInventoryEvidence.TemplateInventoryIssue
    }
    $untrackedReconciliation = Get-GovernanceUntrackedTenantReconciliation @reconciliationParameters

    # Der Befund beschreibt genau eine Vergleichsoperation und nicht einen Member. Er wird deshalb nur einmal am
    # ersten Ergebnis geführt; jedes weitere Ergebnis erhält ausschließlich den Verweis auf dieselbe Instanz. Dadurch
    # kann kein Konsument die Tenants je Member erneut zählen.
    $reconciliationOwner = if ($results.Count -gt 0) { $results[0] } else { $null }

    # Genau eine Sammlungsinstanz je Operation: alle Ergebnisse verweisen auf dasselbe Array und dieselben
    # Tenant-Objekte. Es entstehen keine je Member neu erzeugten Kopien.
    $untrackedTenantCollection = [object[]] $untrackedReconciliation.UntrackedTenants

    if ($null -ne $reconciliationOwner) {
        $reconciliationOwner | Add-Member -Force -NotePropertyMembers ([ordered]@{
                UntrackedTenantClassificationState = [string] $untrackedReconciliation.ClassificationState
                UntrackedTenants           = $untrackedTenantCollection
                UntrackedTenantCount       = [int] $untrackedReconciliation.UntrackedTenantCount
                UntrackedRelationshipCount = [int] $untrackedReconciliation.UntrackedRelationshipCount
                UntrackedTenantSuppressed  = [bool] $untrackedReconciliation.ClassificationSuppressed
                UntrackedTenantReason      = [string] $untrackedReconciliation.SuppressionReason
                UntrackedTenantDiagnostics = [string[]] $untrackedReconciliation.Diagnostics
                UntrackedTenantOwner       = $true
                RelationshipInventoryComplete = [bool] $untrackedReconciliation.RelationshipInventoryComplete
                RelationshipInventoryIssue    = [string] $untrackedReconciliation.RelationshipInventoryIssue
            })
    }

    # Jedes weitere Ergebnis trägt nur den Verweis auf die eine autoritative Sammlung derselben Operation und niemals
    # eigene Zähler. Ein Konsument, der über alle Ergebnisse summiert, zählt den Tenant dadurch genau einmal.
    for ($resultIndex = 1; $resultIndex -lt $results.Count; $resultIndex++) {
        $results[$resultIndex] | Add-Member -Force -NotePropertyMembers ([ordered]@{
                UntrackedTenantClassificationState = [string] $untrackedReconciliation.ClassificationState
                UntrackedTenants           = $untrackedTenantCollection
                UntrackedTenantCount       = 0
                UntrackedRelationshipCount = 0
                UntrackedTenantSuppressed  = [bool] $untrackedReconciliation.ClassificationSuppressed
                UntrackedTenantReason      = [string] $untrackedReconciliation.SuppressionReason
                UntrackedTenantDiagnostics = [string[]] @()
                UntrackedTenantOwner       = $false
                RelationshipInventoryComplete = [bool] $untrackedReconciliation.RelationshipInventoryComplete
                RelationshipInventoryIssue    = [string] $untrackedReconciliation.RelationshipInventoryIssue
            })
    }

    return @(
        $results |
            Sort-Object {
                $resultFqdn = [string] $_.Member
                $orderKey = $resultFqdn.ToLowerInvariant()

                if ($memberOrder.ContainsKey($orderKey)) {
                    $memberOrder[$orderKey]
                }
                else {
                    [int]::MaxValue
                }
            }
    )
}

function ConvertTo-GovernanceIdentityKeyPart {
    <#
    .SYNOPSIS
    Normalisiert einen Identitätswert für deterministische Request- und Beziehungsindizes von Option [5].

    .DESCRIPTION
    Diese reine Hilfsfunktion entfernt umgebenden Leerraum und vereinheitlicht die Schreibweise über ToLowerInvariant,
    damit Tenant-GUIDs, Policy-Template-IDs, Request- und Beziehungs-IDs sowie Statuswerte aus Microsoft Graph unabhängig
    von ihrer Groß-/Kleinschreibung denselben Schlüsselteil erzeugen. Fehlende Werte ergeben eine leere Zeichenfolge.
    Die Funktion ruft Microsoft Graph nicht auf und verändert keine Eingabe.

    .PARAMETER Value
    Der zu normalisierende Wert. Darf $null sein.

    .OUTPUTS
    System.String. Der kanonische Schlüsselteil oder eine leere Zeichenfolge.

    .NOTES
    Anzeigenamen, Rollen, Anwendungen, Berechtigungen, Beschreibungen und Zeitstempel sind nie Schlüsselteile.
    #>
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) {
        return ''
    }

    return ([string] $Value).Trim().ToLowerInvariant()
}

function Get-GovernanceRequestIdentity {
    <#
    .SYNOPSIS
    Liest die deterministische Identität eines normalisierten Governance Requests samt kanonischer Schlüsselteile.

    .DESCRIPTION
    Diese reine Lesefunktion der sichtbaren Option [5] bevorzugt die additiven Identitätsfelder aus
    ConvertTo-GovernanceRequestObject und fällt feldweise auf die bestehenden Felder Id, Status, PolicyId, Version und
    ExpirationUtc zurück. Sie liefert RequestId, GoverningTenantId, GovernedTenantId, PolicyTemplateId,
    PolicyTemplateVersion, RequestType, RequestStatus, CreatedDateTime, AcceptedDateTime, ExpirationDateTime und
    ResultingRelationshipId sowie kanonische Schlüsselteile. Anzeigenamen, Rollen, Anwendungen und Beschreibungen werden
    nicht gelesen. Die Funktion ruft Microsoft Graph nicht auf und verändert den Request nicht.

    .PARAMETER Request
    Ein normalisiertes Request-Objekt aus ConvertTo-GovernanceRequestObject oder ein gleichwertiges Testobjekt.

    .OUTPUTS
    PSCustomObject mit den Identitätsfeldern, RequestKey, GoverningKey, GovernedKey, PolicyKey, VersionKey, StatusKey,
    TenantIdentityValid und dem unveränderten Request.

    .NOTES
    TenantIdentityValid ist nur bei zwei kanonischen Tenant-GUIDs $true. Ohne Request-Datum aus Graph bleibt
    CreatedDateTime $null; ein Zeitstempel allein begründet nie eine Identität.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Request
    )

    $requestId = [string] (
        Get-SafeProperty -InputObject $Request -Name 'RequestId' -Default (
            Get-SafeProperty -InputObject $Request -Name 'Id'
        )
    )
    $policyId = [string] (
        Get-SafeProperty -InputObject $Request -Name 'PolicyTemplateId' -Default (
            Get-SafeProperty -InputObject $Request -Name 'PolicyId'
        )
    )
    $version = ConvertTo-TemplateVersionNumber -Value (
        Get-SafeProperty -InputObject $Request -Name 'PolicyTemplateVersion' -Default (
            Get-SafeProperty -InputObject $Request -Name 'Version'
        )
    )
    $status = ConvertTo-GovernanceIdentityKeyPart -Value (
        Get-SafeProperty -InputObject $Request -Name 'RequestStatus' -Default (
            Get-SafeProperty -InputObject $Request -Name 'Status'
        )
    )
    $expiration = ConvertTo-UtcDateTime -Value (
        Get-SafeProperty -InputObject $Request -Name 'ExpirationDateTime' -Default (
            Get-SafeProperty -InputObject $Request -Name 'ExpirationUtc'
        )
    )
    $originalRequest = Get-SafeProperty -InputObject $Request -Name 'OriginalObject'
    $created = ConvertTo-UtcDateTime -Value (
        Get-SafeProperty -InputObject $Request -Name 'CreatedDateTime' -Default (
            Get-SafeProperty -InputObject $originalRequest -Name 'requestDateTime'
        )
    )
    $governingTenantId = [string] (Get-SafeProperty -InputObject $Request -Name 'GoverningTenantId')
    $governedTenantId = [string] (Get-SafeProperty -InputObject $Request -Name 'GovernedTenantId')
    $governingKey = ConvertTo-GovernanceIdentityKeyPart -Value $governingTenantId
    $governedKey = ConvertTo-GovernanceIdentityKeyPart -Value $governedTenantId
    $versionKey = ''

    if ($null -ne $version) {
        $versionKey = [string] $version
    }

    return [pscustomobject]@{
        RequestId               = $requestId
        GoverningTenantId       = $governingTenantId
        GovernedTenantId        = $governedTenantId
        PolicyTemplateId        = $policyId
        PolicyTemplateVersion   = $version
        RequestType             = [string] (Get-SafeProperty -InputObject $Request -Name 'RequestType')
        RequestStatus           = $status
        CreatedDateTime         = $created
        AcceptedDateTime        = ConvertTo-UtcDateTime -Value (
            Get-SafeProperty -InputObject $Request -Name 'AcceptedDateTime'
        )
        ExpirationDateTime      = $expiration
        ResultingRelationshipId = [string] (Get-SafeProperty -InputObject $Request -Name 'ResultingRelationshipId')
        RequestKey              = ConvertTo-GovernanceIdentityKeyPart -Value $requestId
        GoverningKey            = $governingKey
        GovernedKey             = $governedKey
        PolicyKey               = ConvertTo-GovernanceIdentityKeyPart -Value $policyId
        VersionKey              = $versionKey
        StatusKey               = $status
        TenantIdentityValid     = $governingKey -match $script:GuidPattern -and $governedKey -match $script:GuidPattern
        Request                 = $Request
    }
}

function ConvertTo-GovernanceRelationshipIdentity {
    <#
    .SYNOPSIS
    Überführt eine Governance-Beziehung in die deterministische Beziehungsidentität des Update-Planers.

    .DESCRIPTION
    Diese reine Konvertierungsfunktion der sichtbaren Option [5] liest aus einer rohen Graph-Beziehung ausschließlich die
    dokumentierten Eigenschaften id, governingTenantId, governedTenantId, status, creationDateTime und policySnapshot
    (policyId, version). Bereits normalisierte Inventarobjekte mit RelationshipId werden feldgleich übernommen. Das
    Ergebnis enthält RelationshipId, GoverningTenantId, GovernedTenantId, PolicyTemplateId, PolicyTemplateVersion,
    RelationshipStatus, CreatedDateTime und OriginalObject sowie kanonische Schlüsselteile. Anzeigenamen, Rollen und
    Anwendungen des Snapshots sind nicht Teil der Identität. Microsoft Graph wird nicht aufgerufen.

    .PARAMETER Relationship
    Rohes Governance-Relationship-Objekt aus Microsoft Graph oder ein Inventarobjekt aus
    ConvertTo-GovernanceRelationshipInventoryObject.

    .OUTPUTS
    PSCustomObject mit den Identitätsfeldern, RelationshipKey, GoverningKey, GovernedKey, PolicyKey, VersionKey und
    StatusKey.

    .NOTES
    RelationshipId ist die eindeutige Beziehungsidentität; das Originalobjekt bleibt unverändert.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Relationship
    )

    $normalizedId = Get-SafeProperty -InputObject $Relationship -Name 'RelationshipId'

    if ($null -ne $normalizedId) {
        $relationshipId = [string] $normalizedId
        $governingTenantId = [string] (Get-SafeProperty -InputObject $Relationship -Name 'GoverningTenantId')
        $governedTenantId = [string] (Get-SafeProperty -InputObject $Relationship -Name 'GovernedTenantId')
        $policyId = [string] (Get-SafeProperty -InputObject $Relationship -Name 'PolicyTemplateId')
        $version = ConvertTo-TemplateVersionNumber -Value (
            Get-SafeProperty -InputObject $Relationship -Name 'PolicyTemplateVersion'
        )
        $status = Get-SafeProperty -InputObject $Relationship -Name 'RelationshipStatus' -Default (
            Get-SafeProperty -InputObject $Relationship -Name 'Status'
        )
        $created = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Relationship -Name 'CreatedDateTime')
        $original = Get-SafeProperty -InputObject $Relationship -Name 'OriginalObject' -Default $Relationship
    }
    else {
        $snapshot = Get-SafeProperty -InputObject $Relationship -Name 'policySnapshot'
        $relationshipId = [string] (Get-SafeProperty -InputObject $Relationship -Name 'id')
        $governingTenantId = [string] (Get-SafeProperty -InputObject $Relationship -Name 'governingTenantId')
        $governedTenantId = [string] (Get-SafeProperty -InputObject $Relationship -Name 'governedTenantId')
        $policyId = [string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId')
        $version = ConvertTo-TemplateVersionNumber -Value (Get-SafeProperty -InputObject $snapshot -Name 'version')
        $status = Get-SafeProperty -InputObject $Relationship -Name 'status'
        $created = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Relationship -Name 'creationDateTime')
        $original = $Relationship
    }

    $statusKey = ConvertTo-GovernanceIdentityKeyPart -Value $status
    $versionKey = ''

    if ($null -ne $version) {
        $versionKey = [string] $version
    }

    return [pscustomobject]@{
        RelationshipId        = $relationshipId
        GoverningTenantId     = $governingTenantId
        GovernedTenantId      = $governedTenantId
        PolicyTemplateId      = $policyId
        PolicyTemplateVersion = $version
        RelationshipStatus    = $statusKey
        CreatedDateTime       = $created
        OriginalObject        = $original
        RelationshipKey       = ConvertTo-GovernanceIdentityKeyPart -Value $relationshipId
        GoverningKey          = ConvertTo-GovernanceIdentityKeyPart -Value $governingTenantId
        GovernedKey           = ConvertTo-GovernanceIdentityKeyPart -Value $governedTenantId
        PolicyKey             = ConvertTo-GovernanceIdentityKeyPart -Value $policyId
        VersionKey            = $versionKey
        StatusKey             = $statusKey
    }
}

function Get-GovernanceMaintenanceLifecycleIndex {
    <#
    .SYNOPSIS
    Baut je Update-Lauf einmalig die deterministischen Request- und Beziehungsindizes der sichtbaren Option [5].

    .DESCRIPTION
    Diese rein lokale Indexfunktion liest die bereits vorhandenen Requests aller Member-Assessments (Member- und
    Template-Ebene) sowie den einmal gelesenen Master-Beziehungsbestand einschließlich beendeter Beziehungen. Sie bildet
    RequestById über RequestId, RelationshipById über RelationshipId sowie die zusammengesetzten Indizes
    RequestsByMemberTemplateVersionStatus (GoverningTenantId, GovernedTenantId, PolicyTemplateId, PolicyTemplateVersion,
    RequestStatus) und RelationshipsByMemberTemplateVersionStatus (GoverningTenantId, GovernedTenantId,
    PolicyTemplateId, PolicyTemplateVersion, RelationshipStatus). Hilfsindizes ohne Version beziehungsweise ohne Status
    vermeiden wiederholte Vollscans. Zusammengesetzte Schlüssel entstehen nur aus kanonischen Tenant-GUIDs und
    vorhandenen Template-IDs; Requests mit fehlender oder abweichender Tenant-Identität bleiben über ihren
    Member-Lesekontext für die sichere Unknown- oder Konfliktbewertung erreichbar. Ein Request oder eine Beziehung wird
    pro ID nur einmal aufgenommen. Microsoft Graph wird nicht aufgerufen und kein Objekt verändert.

    .PARAMETER Assessment
    Member-Ergebnisse aus Invoke-GovernanceMaintenanceAssessment oder gleichwertige Testobjekte.

    .PARAMETER RelationshipInventory
    Einmal gelesener Master-Beziehungsbestand aller Status, roh oder als Inventarobjekt.

    .OUTPUTS
    PSCustomObject mit RequestById, RequestsByMemberTemplateVersionStatus, RequestsByMemberTemplate,
    RequestsByContextTemplate, RelationshipById, RelationshipsByMemberTemplateVersionStatus,
    RelationshipsByMemberTemplateVersion, RequestCount, RelationshipCount, DuplicateRequestIds,
    UnassignableRequestCount, RelationshipWithoutIdCount und Diagnostics.

    .NOTES
    Schlüssel verwenden ausschließlich IDs, Versionen und Status; Anzeigenamen, Rollen, Anwendungen, Beschreibungen,
    Array-Positionen und Zeitstempel sind niemals Schlüsselbestandteile.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $Assessment = @(),

        [AllowEmptyCollection()]
        [object[]] $RelationshipInventory = @()
    )

    $ordinal = [System.StringComparer]::Ordinal
    $referenceComparer = [System.Collections.Generic.ReferenceEqualityComparer]::Instance
    $requestById = [System.Collections.Generic.Dictionary[string, object]]::new($ordinal)
    $requestsByKey = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new($ordinal)
    $requestsByMemberTemplate = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new(
        $ordinal
    )
    $requestsByContext = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new($ordinal)
    $relationshipById = [System.Collections.Generic.Dictionary[string, object]]::new($ordinal)
    $relationshipsByKey = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new(
        $ordinal
    )
    $relationshipsByVersion = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new(
        $ordinal
    )
    $seenRequests = [System.Collections.Generic.HashSet[object]]::new($referenceComparer)
    $seenRelationships = [System.Collections.Generic.HashSet[object]]::new($referenceComparer)
    $itemRelationships = [System.Collections.Generic.List[object]]::new()
    $duplicateRequestIds = [System.Collections.Generic.List[string]]::new()
    $diagnostics = [System.Collections.Generic.List[string]]::new()
    $requestCount = 0
    $unassignableRequestCount = 0
    $relationshipWithoutIdCount = 0
    $addToList = {
        param($Dictionary, [string] $Key, $Value)

        $existingList = $null

        if (-not $Dictionary.TryGetValue($Key, [ref] $existingList)) {
            $existingList = [System.Collections.Generic.List[object]]::new()
            $Dictionary.Add($Key, $existingList)
        }

        $existingList.Add($Value)
    }

    foreach ($assessmentEntry in @($Assessment | Where-Object { $null -ne $_ })) {
        $contextKey = ConvertTo-GovernanceIdentityKeyPart -Value (
            Get-SafeProperty -InputObject $assessmentEntry -Name 'MemberTenantId'
        )
        $contextRequests = [System.Collections.Generic.List[object]]::new()

        foreach ($memberRequest in @(Get-SafeArray -InputObject $assessmentEntry -Name 'Requests')) {
            $contextRequests.Add($memberRequest)
        }

        foreach ($templateAssessment in @(Get-SafeArray -InputObject $assessmentEntry -Name 'Assessments')) {
            foreach ($templateRequest in @(Get-SafeArray -InputObject $templateAssessment -Name 'Requests')) {
                $contextRequests.Add($templateRequest)
            }

            foreach ($templateRelationship in @(Get-SafeArray -InputObject $templateAssessment -Name 'Relationships')) {
                $itemRelationships.Add($templateRelationship)
            }
        }

        foreach ($contextRequest in $contextRequests) {
            if (-not $seenRequests.Add($contextRequest)) {
                continue
            }

            $identity = Get-GovernanceRequestIdentity -Request $contextRequest

            if (-not [string]::IsNullOrWhiteSpace($identity.RequestKey)) {
                if ($requestById.ContainsKey($identity.RequestKey)) {
                    $duplicateRequestIds.Add([string] $identity.RequestId)
                    continue
                }

                $requestById.Add($identity.RequestKey, $identity)
            }

            $requestCount++

            if ([string]::IsNullOrWhiteSpace($identity.PolicyKey)) {
                $unassignableRequestCount++
                continue
            }

            & $addToList $requestsByContext "$contextKey|$($identity.PolicyKey)" $identity

            if (-not $identity.TenantIdentityValid) {
                continue
            }

            $memberTemplateKey = "$($identity.GoverningKey)|$($identity.GovernedKey)|$($identity.PolicyKey)"
            & $addToList $requestsByMemberTemplate $memberTemplateKey $identity

            if (-not [string]::IsNullOrWhiteSpace($identity.VersionKey) -and
                -not [string]::IsNullOrWhiteSpace($identity.StatusKey)) {
                $compositeKey = "$memberTemplateKey|$($identity.VersionKey)|$($identity.StatusKey)"
                & $addToList $requestsByKey $compositeKey $identity
            }
        }
    }

    # Der vollständige Master-Bestand ist maßgeblich; Template-Beziehungen ergänzen nur fehlende IDs.
    $relationshipSources = [System.Collections.Generic.List[object]]::new()

    foreach ($inventoryRelationship in @($RelationshipInventory | Where-Object { $null -ne $_ })) {
        $relationshipSources.Add($inventoryRelationship)
    }

    foreach ($itemRelationship in $itemRelationships) {
        $relationshipSources.Add($itemRelationship)
    }

    foreach ($sourceRelationship in $relationshipSources) {
        if (-not $seenRelationships.Add($sourceRelationship)) {
            continue
        }

        $relationshipIdentity = ConvertTo-GovernanceRelationshipIdentity -Relationship $sourceRelationship

        if ([string]::IsNullOrWhiteSpace($relationshipIdentity.RelationshipKey)) {
            $relationshipWithoutIdCount++
            continue
        }

        if ($relationshipById.ContainsKey($relationshipIdentity.RelationshipKey)) {
            continue
        }

        $relationshipById.Add($relationshipIdentity.RelationshipKey, $relationshipIdentity)

        if (
            $relationshipIdentity.GoverningKey -notmatch $script:GuidPattern -or
            $relationshipIdentity.GovernedKey -notmatch $script:GuidPattern -or
            [string]::IsNullOrWhiteSpace($relationshipIdentity.PolicyKey) -or
            [string]::IsNullOrWhiteSpace($relationshipIdentity.VersionKey)
        ) {
            continue
        }

        $versionKey = (
            "$($relationshipIdentity.GoverningKey)|$($relationshipIdentity.GovernedKey)|" +
            "$($relationshipIdentity.PolicyKey)|$($relationshipIdentity.VersionKey)"
        )
        & $addToList $relationshipsByVersion $versionKey $relationshipIdentity

        if (-not [string]::IsNullOrWhiteSpace($relationshipIdentity.StatusKey)) {
            & $addToList $relationshipsByKey "$versionKey|$($relationshipIdentity.StatusKey)" $relationshipIdentity
        }
    }

    if ($duplicateRequestIds.Count -gt 0) {
        $diagnostics.Add(
            "Mehrfach gelesene Request-IDs wurden nur einmal indiziert: $($duplicateRequestIds.ToArray() -join ', ')."
        )
    }

    if ($relationshipWithoutIdCount -gt 0) {
        $diagnostics.Add("$relationshipWithoutIdCount Beziehung(en) ohne Beziehungs-ID wurden nicht indiziert.")
    }

    return [pscustomobject]@{
        RequestById                                = $requestById
        RequestsByMemberTemplateVersionStatus      = $requestsByKey
        RequestsByMemberTemplate                   = $requestsByMemberTemplate
        RequestsByContextTemplate                  = $requestsByContext
        RelationshipById                           = $relationshipById
        RelationshipsByMemberTemplateVersionStatus = $relationshipsByKey
        RelationshipsByMemberTemplateVersion       = $relationshipsByVersion
        RequestCount                               = $requestCount
        RelationshipCount                          = $relationshipById.Count
        DuplicateRequestIds                        = [string[]] $duplicateRequestIds.ToArray()
        UnassignableRequestCount                   = $unassignableRequestCount
        RelationshipWithoutIdCount                 = $relationshipWithoutIdCount
        Diagnostics                                = [string[]] $diagnostics.ToArray()
    }
}

function Get-GovernanceMaintenanceRequestPartition {
    <#
    .SYNOPSIS
    Teilt die Requests einer Member/Template-Kombination statusbewusst in ausstehende Arbeit und Historie auf.

    .DESCRIPTION
    Diese rein lokale Planungsfunktion der sichtbaren Option [5] liest Kandidaten ausschließlich aus dem einmal je Lauf
    gebildeten Index: über den Identitätsschlüssel aus Master-Tenant-ID, Member-Tenant-ID und Policy-Template-ID sowie
    über den Member-Lesekontext für Requests mit fehlender oder abweichender Tenant-Identität. PendingRequests enthält
    nur Requests mit Status pending, gültiger künftiger Ablaufzeit, passender Master- und Member-Tenant-ID, Template-ID
    und Desired-Version. Ein aktuell ausstehender Request mit abweichender Version oder fremder Tenant-ID gehört zu
    ConflictingPendingRequests. accepted, rejected und expired sowie die weiteren von Option [4] anerkannten Endstatus
    sind Historie; ein Pending Request mit abgelaufener Ablaufzeit gehört zu ExpiredRequestHistory. Fehlender oder
    unbekannter Status sowie Pending Requests ohne Request-ID, Tenant-ID oder Ablaufzeit gehören zu
    UnknownStatusRequests. RequestState entsteht ausschließlich aus Pending-, Konflikt- und Unknown-Mengen; Historie
    verändert ihn nie. Microsoft Graph wird nicht aufgerufen.

    .PARAMETER Index
    Ergebnis von Get-GovernanceMaintenanceLifecycleIndex.

    .PARAMETER GoverningTenantId
    Kanonische Tenant-ID von Master001.

    .PARAMETER GovernedTenantId
    Tenant-ID des ausgewählten Members.

    .PARAMETER TemplateId
    Policy-Template-ID des Assessment-Items.

    .PARAMETER DesiredVersion
    Aktuelle Template-Version; ohne -SkipVersionValidation ist sie für jede Wiederverwendung zwingend.

    .PARAMETER ReferenceTime
    Einheitlicher UTC-Bewertungszeitpunkt für Ablaufzeiten.

    .PARAMETER SkipVersionValidation
    Nur für rein informative Items ohne gewünschte Template-Version, etwa Orphan oder OtherGroup.

    .OUTPUTS
    PSCustomObject mit RequestState, PendingRequests, ConflictingPendingRequests, AcceptedRequestHistory,
    RejectedRequestHistory, ExpiredRequestHistory, OtherCompletedRequestHistory, UnknownStatusRequests,
    MatchingRequests und Diagnostics.

    .NOTES
    RequestState ist None, Pending, DuplicatePending, ConflictingPending oder Unknown. Vorrang: ConflictingPending,
    Unknown, DuplicatePending, Pending, None. Angenommene Requests verhindern hier niemals eine neue Request-Erstellung.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Index,

        [Parameter(Mandatory)]
        [string] $GoverningTenantId,

        [AllowEmptyString()]
        [string] $GovernedTenantId = '',

        [AllowEmptyString()]
        [string] $TemplateId = '',

        [AllowNull()]
        [object] $DesiredVersion = $null,

        [DateTime] $ReferenceTime = [DateTime]::UtcNow,

        [switch] $SkipVersionValidation
    )

    $referenceComparer = [System.Collections.Generic.ReferenceEqualityComparer]::Instance
    $governingKey = ConvertTo-GovernanceIdentityKeyPart -Value $GoverningTenantId
    $governedKey = ConvertTo-GovernanceIdentityKeyPart -Value $GovernedTenantId
    $policyKey = ConvertTo-GovernanceIdentityKeyPart -Value $TemplateId
    $referenceUtc = $ReferenceTime.ToUniversalTime()
    $candidates = [System.Collections.Generic.List[object]]::new()
    $seenCandidates = [System.Collections.Generic.HashSet[object]]::new($referenceComparer)
    $pending = [System.Collections.Generic.List[object]]::new()
    $conflicting = [System.Collections.Generic.List[object]]::new()
    $accepted = [System.Collections.Generic.List[object]]::new()
    $rejected = [System.Collections.Generic.List[object]]::new()
    $expired = [System.Collections.Generic.List[object]]::new()
    $otherCompleted = [System.Collections.Generic.List[object]]::new()
    $unknown = [System.Collections.Generic.List[object]]::new()
    $matching = [System.Collections.Generic.List[object]]::new()
    $diagnostics = [System.Collections.Generic.List[string]]::new()

    if (-not [string]::IsNullOrWhiteSpace($policyKey)) {
        $identityCandidates = $null
        $contextCandidates = $null

        if (
            -not [string]::IsNullOrWhiteSpace($governingKey) -and
            -not [string]::IsNullOrWhiteSpace($governedKey) -and
            $Index.RequestsByMemberTemplate.TryGetValue("$governingKey|$governedKey|$policyKey", [ref] $identityCandidates)
        ) {
            foreach ($identityCandidate in $identityCandidates) {
                if ($seenCandidates.Add($identityCandidate)) {
                    $candidates.Add($identityCandidate)
                }
            }
        }

        if ($Index.RequestsByContextTemplate.TryGetValue("$governedKey|$policyKey", [ref] $contextCandidates)) {
            foreach ($contextCandidate in $contextCandidates) {
                if ($seenCandidates.Add($contextCandidate)) {
                    $candidates.Add($contextCandidate)
                }
            }
        }
    }

    foreach ($candidate in $candidates) {
        $request = $candidate.Request
        $requestId = [string] $candidate.RequestId
        $requestLabel = if ([string]::IsNullOrWhiteSpace($requestId)) { 'ohne Request-ID' } else { $requestId }
        $status = [string] $candidate.StatusKey
        $governingReadable = [string] $candidate.GoverningKey -match $script:GuidPattern
        $governedReadable = [string] $candidate.GovernedKey -match $script:GuidPattern
        $governingMatches = [string]::Equals([string] $candidate.GoverningKey, $governingKey, [System.StringComparison]::Ordinal)
        $governedMatches = [string]::Equals([string] $candidate.GovernedKey, $governedKey, [System.StringComparison]::Ordinal)
        $matching.Add($request)

        if ($status -eq 'pending') {
            if ([string]::IsNullOrWhiteSpace($requestId)) {
                $diagnostics.Add('Ein Pending Request besitzt keine gültige Request-ID.')
                $unknown.Add($request)
                continue
            }

            if (-not $governingReadable) {
                $diagnostics.Add("Request '$requestId' besitzt keine lesbare Master-Tenant-ID.")
                $unknown.Add($request)
                continue
            }

            if (-not $governedReadable) {
                $diagnostics.Add("Request '$requestId' besitzt keine lesbare Member-Tenant-ID.")
                $unknown.Add($request)
                continue
            }

            if ($null -eq $candidate.ExpirationDateTime) {
                $diagnostics.Add("Pending Request '$requestId' besitzt keine lesbare Ablaufzeit.")
                $unknown.Add($request)
                continue
            }

            if (([DateTime] $candidate.ExpirationDateTime).ToUniversalTime() -le $referenceUtc) {
                $diagnostics.Add("Pending Request '$requestId' ist abgelaufen.")
                $expired.Add($request)
                continue
            }

            if (-not $governingMatches) {
                $diagnostics.Add("Request '$requestId' gehört nicht zum erwarteten Master-Tenant.")
                $conflicting.Add($request)
                continue
            }

            if (-not $governedMatches) {
                $diagnostics.Add("Request '$requestId' gehört nicht zum erwarteten Member-Tenant.")
                $conflicting.Add($request)
                continue
            }

            $candidateVersion = $candidate.PolicyTemplateVersion

            if (
                -not $SkipVersionValidation -and
                (
                    $null -eq $DesiredVersion -or
                    $null -eq $candidateVersion -or
                    -not (Test-VersionEqual -Left $candidateVersion -Right $DesiredVersion)
                )
            ) {
                $diagnostics.Add(
                    "Pending Request '$requestId' besitzt Snapshot-Version '$candidateVersion'; " +
                    "erwartet ist '$DesiredVersion'."
                )
                $conflicting.Add($request)
                continue
            }

            $pending.Add($request)
            continue
        }

        if ([string]::IsNullOrWhiteSpace($status)) {
            $diagnostics.Add("Request '$requestLabel' besitzt keinen lesbaren Status.")
            $unknown.Add($request)
            continue
        }

        if (
            $status -notin @('accepted', 'rejected', 'expired') -and
            $status -notin $script:MaintenanceOtherCompletedRequestStatuses
        ) {
            $diagnostics.Add("Unbekannter Request-Status '$status' bei Request '$requestLabel'.")
            $unknown.Add($request)
            continue
        }

        if (-not ($governingReadable -and $governedReadable -and $governingMatches -and $governedMatches)) {
            $diagnostics.Add(
                "Abgeschlossener Request '$requestLabel' (Status '$status') besitzt keine passende Tenant-Zuordnung " +
                'und zählt nicht zur Historie dieses Members.'
            )
            continue
        }

        switch ($status) {
            'accepted' { $accepted.Add($request) }
            'rejected' { $rejected.Add($request) }
            'expired' { $expired.Add($request) }
            default { $otherCompleted.Add($request) }
        }
    }

    if ($pending.Count -gt 1) {
        $diagnostics.Add(
            "Für Template '$TemplateId' liegen $($pending.Count) gültige current-version Pending Requests vor."
        )
    }

    $requestState = 'None'

    if ($conflicting.Count -gt 0) {
        $requestState = 'ConflictingPending'
    }
    elseif ($unknown.Count -gt 0) {
        $requestState = 'Unknown'
    }
    elseif ($pending.Count -gt 1) {
        $requestState = 'DuplicatePending'
    }
    elseif ($pending.Count -eq 1) {
        $requestState = 'Pending'
    }

    return [pscustomobject]@{
        RequestState                 = $requestState
        PendingRequests              = [object[]] $pending.ToArray()
        ConflictingPendingRequests   = [object[]] $conflicting.ToArray()
        AcceptedRequestHistory       = [object[]] $accepted.ToArray()
        RejectedRequestHistory       = [object[]] $rejected.ToArray()
        ExpiredRequestHistory        = [object[]] $expired.ToArray()
        OtherCompletedRequestHistory = [object[]] $otherCompleted.ToArray()
        UnknownStatusRequests        = [object[]] $unknown.ToArray()
        MatchingRequests             = [object[]] $matching.ToArray()
        Diagnostics                  = [string[]] $diagnostics.ToArray()
    }
}

function Get-GovernanceMaintenanceAcceptedRequestLifecycle {
    <#
    .SYNOPSIS
    Ordnet angenommene historische Requests nachweisbar Beziehungen zu und erkennt offene Verifikationen im Zeitfenster.

    .DESCRIPTION
    Diese rein lokale Diagnosefunktion der sichtbaren Option [5] bewertet ausschließlich AcceptedRequestHistory. Eine
    direkte ResultingRelationshipId ist maßgeblich und wird über RelationshipById gegen Tenant-, Template- und
    Versionsidentität geprüft. Ohne direkte Referenz erfolgt die Zuordnung nur über alle stabilen Dimensionen
    (GoverningTenantId, GovernedTenantId, PolicyTemplateId, PolicyTemplateVersion, Status accepted); der Zeitstempel ist
    nur eine zusätzliche Bedingung. Weil Microsoft Graph keinen Annahmezeitpunkt liefert, gilt requestDateTime als
    frühestmöglicher Annahmezeitpunkt: Eine Beziehung kommt nur in Frage, wenn sie nicht vor dem Request erstellt wurde.
    Genau eine Beziehung für genau einen Request ergibt CorrelatedByStableDimensions, mehrere mögliche Requests oder
    Beziehungen ergeben CorrelationAmbiguous. Nur ein angenommener Request der Zielversion ohne aktive oder beendete
    Kandidatenbeziehung und ohne direkte Referenz, dessen requestDateTime im Verifikationsfenster liegt, wird
    AcceptedAwaitingVerification. Alle übrigen angenommenen Requests sind Historie und verhindern keine neue
    Request-Erstellung. Microsoft Graph wird nicht aufgerufen.

    .PARAMETER Index
    Ergebnis von Get-GovernanceMaintenanceLifecycleIndex.

    .PARAMETER AcceptedRequest
    AcceptedRequestHistory aus Get-GovernanceMaintenanceRequestPartition.

    .PARAMETER DesiredVersion
    Aktuelle Template-Version des Items.

    .PARAMETER ReferenceTime
    Einheitlicher UTC-Bewertungszeitpunkt.

    .PARAMETER VerificationWindowMinutes
    Verifikationsfenster in Minuten; Standard ist $script:MaintenanceAcceptedVerificationWindowMinutes.

    .OUTPUTS
    PSCustomObject mit Records, AcceptedRequestIds, AcceptedRequestCount, AcceptedRequestVersions,
    AcceptedRequestCreatedDateTimes, AcceptedRequestCompletionDateTimes, AcceptedRequestCorrelationStates,
    AcceptedRequestLifecycleStates, CorrelatedRelationshipIds, AwaitingVerification, RequestLifecycleState,
    LifecycleCorrelation, Notes und Diagnostics.

    .NOTES
    Lebenszykluszustände: HistoricalAcceptedActive, HistoricalAcceptedTerminated, HistoricalAccepted und
    AcceptedAwaitingVerification. Zuordnungen: DirectReference, DirectReferenceMismatch, DirectReferenceUnresolved,
    CorrelatedByStableDimensions, CorrelationAmbiguous und NotCorrelated. Ohne direkte Graph-Referenz wird nie
    behauptet, dass ein bestimmter Request eine bestimmte Beziehung erzeugt hat.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Index,

        [AllowEmptyCollection()]
        [object[]] $AcceptedRequest = @(),

        [AllowNull()]
        [object] $DesiredVersion = $null,

        [DateTime] $ReferenceTime = [DateTime]::UtcNow,

        [ValidateRange(0, 10080)]
        [int] $VerificationWindowMinutes = $script:MaintenanceAcceptedVerificationWindowMinutes
    )

    $referenceUtc = $ReferenceTime.ToUniversalTime()
    $records = [System.Collections.Generic.List[object]]::new()
    $diagnostics = [System.Collections.Generic.List[string]]::new()

    foreach ($acceptedEntry in @($AcceptedRequest | Where-Object { $null -ne $_ })) {
        $identity = Get-GovernanceRequestIdentity -Request $acceptedEntry
        $requestLabel = if ([string]::IsNullOrWhiteSpace($identity.RequestId)) {
            'ohne Request-ID'
        }
        else {
            [string] $identity.RequestId
        }
        $created = $identity.CreatedDateTime
        $withinWindow = $false

        if ($null -ne $created) {
            $ageMinutes = ($referenceUtc - ([DateTime] $created).ToUniversalTime()).TotalMinutes
            $withinWindow = $ageMinutes -le $VerificationWindowMinutes
        }

        $correlation = 'NotCorrelated'
        $correlatedIds = [System.Collections.Generic.List[string]]::new()
        $candidateIds = [System.Collections.Generic.List[string]]::new()
        $candidateStatuses = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $directReference = ConvertTo-GovernanceIdentityKeyPart -Value $identity.ResultingRelationshipId
        $dimensionsComplete = (
            [bool] $identity.TenantIdentityValid -and
            -not [string]::IsNullOrWhiteSpace($identity.PolicyKey) -and
            -not [string]::IsNullOrWhiteSpace($identity.VersionKey)
        )

        if (-not [string]::IsNullOrWhiteSpace($directReference)) {
            $linkedRelationship = $null

            if ($Index.RelationshipById.TryGetValue($directReference, [ref] $linkedRelationship)) {
                $linkValid = (
                    [string]::Equals($linkedRelationship.GoverningKey, $identity.GoverningKey, [System.StringComparison]::Ordinal) -and
                    [string]::Equals($linkedRelationship.GovernedKey, $identity.GovernedKey, [System.StringComparison]::Ordinal) -and
                    [string]::Equals($linkedRelationship.PolicyKey, $identity.PolicyKey, [System.StringComparison]::Ordinal) -and
                    (Test-VersionEqual -Left $linkedRelationship.PolicyTemplateVersion -Right $identity.PolicyTemplateVersion)
                )

                if ($linkValid) {
                    $correlation = 'DirectReference'
                    $correlatedIds.Add([string] $linkedRelationship.RelationshipId)
                    $candidateIds.Add([string] $linkedRelationship.RelationshipId)
                    $null = $candidateStatuses.Add([string] $linkedRelationship.StatusKey)
                }
                else {
                    $correlation = 'DirectReferenceMismatch'
                    $diagnostics.Add(
                        "Die direkte Beziehungsreferenz '$($identity.ResultingRelationshipId)' des angenommenen " +
                        "Requests '$requestLabel' stimmt bei Tenant, Template oder Version nicht mit dem Request überein."
                    )
                }
            }
            else {
                $correlation = 'DirectReferenceUnresolved'
                $diagnostics.Add(
                    "Die direkte Beziehungsreferenz '$($identity.ResultingRelationshipId)' des angenommenen Requests " +
                    "'$requestLabel' ist im Beziehungsbestand nicht sichtbar."
                )
            }
        }
        elseif ($dimensionsComplete) {
            $dimensionKey = (
                "$($identity.GoverningKey)|$($identity.GovernedKey)|$($identity.PolicyKey)|$($identity.VersionKey)"
            )
            $dimensionRelationships = $null
            $possibleRelationships = [System.Collections.Generic.List[object]]::new()

            if ($Index.RelationshipsByMemberTemplateVersion.TryGetValue($dimensionKey, [ref] $dimensionRelationships)) {
                foreach ($dimensionRelationship in $dimensionRelationships) {
                    $relationshipCreated = $dimensionRelationship.CreatedDateTime

                    # Der Zeitstempel ist nur eine zusätzliche Bedingung: Eine vor dem Request erstellte Beziehung
                    # kann nicht aus diesem Request entstanden sein.
                    if (
                        $null -eq $created -or
                        $null -eq $relationshipCreated -or
                        ([DateTime] $relationshipCreated) -ge ([DateTime] $created)
                    ) {
                        $possibleRelationships.Add($dimensionRelationship)
                    }
                }
            }

            foreach ($possibleRelationship in $possibleRelationships) {
                $candidateIds.Add([string] $possibleRelationship.RelationshipId)
                $null = $candidateStatuses.Add([string] $possibleRelationship.StatusKey)
            }

            if ($possibleRelationships.Count -gt 0) {
                $uniqueCorrelation = $false
                $singleRelationship = $possibleRelationships[0]

                if (
                    $possibleRelationships.Count -eq 1 -and
                    $null -ne $created -and
                    $null -ne $singleRelationship.CreatedDateTime
                ) {
                    $competingRequests = $null
                    $competingCount = 0

                    if (
                        $Index.RequestsByMemberTemplateVersionStatus.TryGetValue(
                            "$dimensionKey|accepted",
                            [ref] $competingRequests
                        )
                    ) {
                        foreach ($competingRequest in $competingRequests) {
                            if (
                                $null -eq $competingRequest.CreatedDateTime -or
                                ([DateTime] $singleRelationship.CreatedDateTime) -ge
                                ([DateTime] $competingRequest.CreatedDateTime)
                            ) {
                                $competingCount++
                            }
                        }
                    }

                    $uniqueCorrelation = $competingCount -le 1
                }

                if ($uniqueCorrelation) {
                    $correlation = 'CorrelatedByStableDimensions'
                    $correlatedIds.Add([string] $singleRelationship.RelationshipId)
                }
                else {
                    $correlation = 'CorrelationAmbiguous'
                }
            }
        }
        else {
            $diagnostics.Add(
                "Der angenommene Request '$requestLabel' besitzt keine vollständige Tenant-, Template- oder " +
                'Versionsidentität und ist keiner Beziehung zuordenbar.'
            )
        }

        $lifecycleState = 'HistoricalAccepted'

        if ($correlation -in @('DirectReference', 'CorrelatedByStableDimensions', 'CorrelationAmbiguous')) {
            if ($candidateStatuses.Count -eq 1 -and $candidateStatuses.Contains('terminated')) {
                $lifecycleState = 'HistoricalAcceptedTerminated'
            }
            elseif ($candidateStatuses.Count -eq 1 -and $candidateStatuses.Contains('active')) {
                $lifecycleState = 'HistoricalAcceptedActive'
            }
        }
        elseif (
            $correlation -eq 'NotCorrelated' -and
            $withinWindow -and
            (Test-VersionEqual -Left $identity.PolicyTemplateVersion -Right $DesiredVersion)
        ) {
            $lifecycleState = 'AcceptedAwaitingVerification'
            $createdText = ([DateTime] $created).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            $diagnostics.Add(
                "AcceptedAwaitingVerification: Request '$requestLabel' (requestDateTime $createdText) liegt im " +
                "Verifikationsfenster von $VerificationWindowMinutes Minuten und ist keiner aktiven oder beendeten " +
                'Beziehung zugeordnet.'
            )
        }

        $records.Add([pscustomobject]@{
                RequestId                 = [string] $identity.RequestId
                GoverningTenantId         = [string] $identity.GoverningTenantId
                GovernedTenantId          = [string] $identity.GovernedTenantId
                PolicyTemplateId          = [string] $identity.PolicyTemplateId
                PolicyTemplateVersion     = $identity.PolicyTemplateVersion
                RequestType               = [string] $identity.RequestType
                RequestStatus             = [string] $identity.RequestStatus
                CreatedDateTime           = $identity.CreatedDateTime
                AcceptedDateTime          = $identity.AcceptedDateTime
                CompletionDateTime        = $identity.AcceptedDateTime
                ExpirationDateTime        = $identity.ExpirationDateTime
                ResultingRelationshipId   = [string] $identity.ResultingRelationshipId
                WithinVerificationWindow  = [bool] $withinWindow
                LifecycleState            = $lifecycleState
                LifecycleCorrelation      = $correlation
                CorrelatedRelationshipIds = [string[]] $correlatedIds.ToArray()
                CandidateRelationshipIds  = [string[]] $candidateIds.ToArray()
                Request                   = $acceptedEntry
            })
    }

    $recordArray = $records.ToArray()
    $acceptedIds = [System.Collections.Generic.List[string]]::new()
    $acceptedVersions = [System.Collections.Generic.List[object]]::new()
    $acceptedCreated = [System.Collections.Generic.List[object]]::new()
    $acceptedCompleted = [System.Collections.Generic.List[object]]::new()
    $acceptedCorrelations = [System.Collections.Generic.List[string]]::new()
    $acceptedLifecycleStates = [System.Collections.Generic.List[string]]::new()
    $correlatedRelationshipIds = [System.Collections.Generic.List[string]]::new()
    $awaiting = [System.Collections.Generic.List[object]]::new()

    foreach ($record in $recordArray) {
        $acceptedIds.Add([string] $record.RequestId)
        $acceptedVersions.Add($record.PolicyTemplateVersion)
        $acceptedCreated.Add($record.CreatedDateTime)
        $acceptedCompleted.Add($record.CompletionDateTime)
        $acceptedCorrelations.Add([string] $record.LifecycleCorrelation)
        $acceptedLifecycleStates.Add([string] $record.LifecycleState)

        foreach ($correlatedId in @($record.CorrelatedRelationshipIds)) {
            if (-not $correlatedRelationshipIds.Contains([string] $correlatedId)) {
                $correlatedRelationshipIds.Add([string] $correlatedId)
            }
        }

        if ([string] $record.LifecycleState -eq 'AcceptedAwaitingVerification') {
            $awaiting.Add($record)
        }
    }

    # Der jüngste Request im Fenster wird zuerst verifiziert; die Verifikation selbst prüft Template und Zielversion.
    $awaitingSorted = [object[]] @(
        $awaiting.ToArray() |
            Sort-Object -Descending -Property @{ Expression = { [DateTime] $_.CreatedDateTime } }
    )
    $itemCorrelation = 'None'

    foreach ($correlationRank in @(
            'CorrelationAmbiguous'
            'DirectReferenceMismatch'
            'DirectReferenceUnresolved'
            'NotCorrelated'
            'CorrelatedByStableDimensions'
            'DirectReference'
        )) {
        if ($acceptedCorrelations.Contains($correlationRank)) {
            $itemCorrelation = $correlationRank
            break
        }
    }

    $requestLifecycleState = 'None'

    if ($awaiting.Count -gt 0) {
        $requestLifecycleState = 'AcceptedAwaitingVerification'
    }
    elseif ($recordArray.Count -gt 0) {
        $requestLifecycleState = 'HistoricalAccepted'
    }

    $notes = [System.Collections.Generic.List[string]]::new()

    if ($recordArray.Count -gt $awaiting.Count) {
        $notes.Add(
            'Für dieses Template liegen historische angenommene Governance-Requests vor. Diese Requests gelten nicht ' +
            'als aktuell ausstehend und verhindern keine neue Request-Erstellung.'
        )
    }

    if ($acceptedCorrelations.Contains('CorrelationAmbiguous')) {
        $notes.Add(
            'Die historische Zuordnung zwischen angenommenem Request und Beziehung ist nicht eindeutig nachweisbar. ' +
            'Die Historie wird protokolliert, aber nicht als aktueller Pending-Konflikt behandelt.'
        )
    }

    if ($awaiting.Count -gt 0) {
        $notes.Add(
            "Ein innerhalb des Verifikationsfensters von $VerificationWindowMinutes Minuten angenommener Request " +
            'derselben Zielversion ist noch keiner Beziehung zugeordnet. Vor jeder neuen Request-Erstellung wird die ' +
            'Zielbeziehung im Master verifiziert.'
        )
    }

    return [pscustomobject]@{
        Records                            = [object[]] $recordArray
        AcceptedRequestIds                 = [string[]] $acceptedIds.ToArray()
        AcceptedRequestCount               = $recordArray.Count
        AcceptedRequestVersions            = [object[]] $acceptedVersions.ToArray()
        AcceptedRequestCreatedDateTimes    = [object[]] $acceptedCreated.ToArray()
        AcceptedRequestCompletionDateTimes = [object[]] $acceptedCompleted.ToArray()
        AcceptedRequestCorrelationStates   = [string[]] $acceptedCorrelations.ToArray()
        AcceptedRequestLifecycleStates     = [string[]] $acceptedLifecycleStates.ToArray()
        CorrelatedRelationshipIds          = [string[]] $correlatedRelationshipIds.ToArray()
        AwaitingVerification               = $awaitingSorted
        RequestLifecycleState              = $requestLifecycleState
        LifecycleCorrelation               = $itemCorrelation
        Notes                              = [string[]] $notes.ToArray()
        Diagnostics                        = [string[]] $diagnostics.ToArray()
    }
}

function Get-GovernanceMaintenanceRequestMatch {
    <#
    .SYNOPSIS
    Klassifiziert bereits gelesene Requests statusbewusst für die sichere Wiederverwendung durch Option [5].

    .DESCRIPTION
    Diese rein lokale Funktion bildet für die übergebenen Requests einen temporären Index im Lesekontext des Members
    und verwendet dieselbe statusbewusste Aufteilung wie der Update-Planer (Get-GovernanceMaintenanceRequestPartition).
    Ausschließlich aktuell gültige Pending Requests entscheiden über Wiederverwendung, Duplikat- und Konfliktblockierung.
    Angenommene, abgelehnte, abgelaufene und sonstige abgeschlossene Requests sind Historie und verändern State nie. Die
    Annahmephase von Option [5] nutzt die Funktion unmittelbar vor jeder Bestätigung für genau einen frisch gelesenen
    Request. Microsoft Graph wird nicht aufgerufen, kein Request verändert und niemals nur die Policy-ID als
    Wiederverwendungsbeleg verwendet.

    .PARAMETER Request
    Bereits vollständig gelesene, normalisierte Requests des Members.

    .PARAMETER TemplateId
    Erwartete Policy-Template-ID.

    .PARAMETER DesiredVersion
    Aktuelle, gewünschte Template-Version.

    .PARAMETER GoverningTenantId
    Kanonische Tenant-ID von Master001.

    .PARAMETER GovernedTenantId
    Kanonische Tenant-ID des Members.

    .PARAMETER ReferenceTime
    Einheitlicher UTC-Bewertungszeitpunkt für Ablaufzeiten.

    .OUTPUTS
    PSCustomObject mit State, RequestState, Request, RequestId, RequestIds, PendingRequestIds, PendingRequests,
    ConflictingPendingRequests, AcceptedRequests, RejectedRequestHistory, ExpiredRequestHistory,
    OtherCompletedRequestHistory, UnknownStatusRequests, MatchingRequests und Diagnostics.

    .NOTES
    State behält den bisherigen Vertrag None, Pending, Duplicate, Conflicting oder Unknown; RequestState verwendet None,
    Pending, DuplicatePending, ConflictingPending oder Unknown. Einen Zustand Accepted gibt es nicht mehr: angenommene
    Requests stehen ausschließlich in AcceptedRequests und blockieren keine Wiederverwendung.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $Request = @(),

        [Parameter(Mandatory)]
        [string] $TemplateId,

        [AllowNull()]
        [object] $DesiredVersion = $null,

        [Parameter(Mandatory)]
        [string] $GoverningTenantId,

        [Parameter(Mandatory)]
        [string] $GovernedTenantId,

        [DateTime] $ReferenceTime = [DateTime]::UtcNow
    )

    $contextAssessment = [pscustomobject]@{
        MemberTenantId = $GovernedTenantId
        Requests       = [object[]] @($Request | Where-Object { $null -ne $_ })
        Assessments    = [object[]] @()
    }
    $matchIndex = Get-GovernanceMaintenanceLifecycleIndex -Assessment @($contextAssessment)
    $partitionParameters = @{
        Index             = $matchIndex
        GoverningTenantId = $GoverningTenantId
        GovernedTenantId  = $GovernedTenantId
        TemplateId        = $TemplateId
        DesiredVersion    = $DesiredVersion
        ReferenceTime     = $ReferenceTime
    }
    $partition = Get-GovernanceMaintenanceRequestPartition @partitionParameters
    $legacyState = switch ([string] $partition.RequestState) {
        'DuplicatePending' { 'Duplicate' }
        'ConflictingPending' { 'Conflicting' }
        default { [string] $partition.RequestState }
    }
    $pendingRequests = [object[]] @($partition.PendingRequests)
    $selected = $null

    if ($legacyState -eq 'Pending') {
        $selected = $pendingRequests[0]
    }

    $selectedRequestId = ''

    if ($null -ne $selected) {
        $selectedRequestId = [string] (Get-SafeProperty -InputObject $selected -Name 'Id')
    }

    return [pscustomobject]@{
        State                        = $legacyState
        RequestState                 = [string] $partition.RequestState
        Request                      = $selected
        RequestId                    = $selectedRequestId
        RequestIds                   = [string[]] @(
            $partition.MatchingRequests | ForEach-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'Id') }
        )
        PendingRequestIds            = [string[]] @(
            $pendingRequests | ForEach-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'Id') }
        )
        PendingRequests              = $pendingRequests
        ConflictingPendingRequests   = [object[]] @($partition.ConflictingPendingRequests)
        AcceptedRequests             = [object[]] @($partition.AcceptedRequestHistory)
        RejectedRequestHistory       = [object[]] @($partition.RejectedRequestHistory)
        ExpiredRequestHistory        = [object[]] @($partition.ExpiredRequestHistory)
        OtherCompletedRequestHistory = [object[]] @($partition.OtherCompletedRequestHistory)
        UnknownStatusRequests        = [object[]] @($partition.UnknownStatusRequests)
        MatchingRequests             = [object[]] @($partition.MatchingRequests)
        Diagnostics                  = [string[]] @($partition.Diagnostics)
    }
}

function Add-GovernanceMaintenanceUpdateItemRequestHistory {
    <#
    .SYNOPSIS
    Ergänzt ein Update-Item additiv um statusbewusste Request-Mengen und die Historie angenommener Requests.

    .DESCRIPTION
    Diese lokale Ergebnisfunktion der sichtbaren Option [5] überträgt die Ergebnisse von
    Get-GovernanceMaintenanceRequestPartition und Get-GovernanceMaintenanceAcceptedRequestLifecycle in stabile
    Item-Felder: RequestState, PendingRequests, ConflictingPendingRequests, AcceptedRequestHistory,
    RejectedRequestHistory, ExpiredRequestHistory, OtherCompletedRequestHistory, UnknownStatusRequests,
    AcceptedRequestIds, AcceptedRequestCount, AcceptedRequestVersions, AcceptedRequestCreatedDateTimes,
    AcceptedRequestCompletionDateTimes, AcceptedRequestCorrelationStates, AcceptedRequestLifecycleStates,
    RequestLifecycleState, LifecycleCorrelation, CorrelatedRelationshipIds und RequestHistoryNotes. Items ohne
    Template-Bezug erhalten leere Werte. Bestehende Felder, State und Action bleiben unverändert; Microsoft Graph wird
    nicht aufgerufen.

    .PARAMETER Item
    Update-Item aus New-GovernanceMaintenanceUpdatePlan.

    .PARAMETER Partition
    Optionales Ergebnis von Get-GovernanceMaintenanceRequestPartition.

    .PARAMETER Lifecycle
    Optionales Ergebnis von Get-GovernanceMaintenanceAcceptedRequestLifecycle.

    .OUTPUTS
    Kein Rückgabewert.

    .NOTES
    Positionsgleiche Arrays (IDs, Versionen, Zeitpunkte, Zuordnungen) behalten $null-Werte, damit die Zuordnung je
    Request erhalten bleibt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [AllowNull()]
        [object] $Partition = $null,

        [AllowNull()]
        [object] $Lifecycle = $null
    )

    $requestState = ''
    $acceptedHistory = [object[]] @()
    $acceptedIds = [string[]] @()
    $acceptedCount = 0
    $acceptedVersions = [object[]] @()
    $acceptedCreated = [object[]] @()
    $acceptedCompleted = [object[]] @()
    $acceptedCorrelations = [string[]] @()
    $acceptedLifecycleStates = [string[]] @()
    $lifecycleState = 'None'
    $lifecycleCorrelation = 'None'
    $correlatedRelationshipIds = [string[]] @()
    $historyNotes = [string[]] @()

    if ($null -ne $Partition) {
        $requestState = [string] $Partition.RequestState
    }

    if ($null -ne $Lifecycle) {
        $acceptedHistory = [object[]] $Lifecycle.Records
        $acceptedIds = [string[]] $Lifecycle.AcceptedRequestIds
        $acceptedCount = [int] $Lifecycle.AcceptedRequestCount
        $acceptedVersions = [object[]] $Lifecycle.AcceptedRequestVersions
        $acceptedCreated = [object[]] $Lifecycle.AcceptedRequestCreatedDateTimes
        $acceptedCompleted = [object[]] $Lifecycle.AcceptedRequestCompletionDateTimes
        $acceptedCorrelations = [string[]] $Lifecycle.AcceptedRequestCorrelationStates
        $acceptedLifecycleStates = [string[]] $Lifecycle.AcceptedRequestLifecycleStates
        $lifecycleState = [string] $Lifecycle.RequestLifecycleState
        $lifecycleCorrelation = [string] $Lifecycle.LifecycleCorrelation
        $correlatedRelationshipIds = [string[]] $Lifecycle.CorrelatedRelationshipIds
        $historyNotes = [string[]] $Lifecycle.Notes
    }

    $historyFields = [ordered]@{
        RequestState                       = $requestState
        PendingRequests                    = [object[]] @(Get-SafeArray -InputObject $Partition -Name 'PendingRequests')
        ConflictingPendingRequests         = [object[]] @(
            Get-SafeArray -InputObject $Partition -Name 'ConflictingPendingRequests'
        )
        AcceptedRequestHistory             = $acceptedHistory
        RejectedRequestHistory             = [object[]] @(
            Get-SafeArray -InputObject $Partition -Name 'RejectedRequestHistory'
        )
        ExpiredRequestHistory              = [object[]] @(Get-SafeArray -InputObject $Partition -Name 'ExpiredRequestHistory')
        OtherCompletedRequestHistory       = [object[]] @(
            Get-SafeArray -InputObject $Partition -Name 'OtherCompletedRequestHistory'
        )
        UnknownStatusRequests              = [object[]] @(Get-SafeArray -InputObject $Partition -Name 'UnknownStatusRequests')
        AcceptedRequestIds                 = $acceptedIds
        AcceptedRequestCount               = $acceptedCount
        AcceptedRequestVersions            = $acceptedVersions
        AcceptedRequestCreatedDateTimes    = $acceptedCreated
        AcceptedRequestCompletionDateTimes = $acceptedCompleted
        AcceptedRequestCorrelationStates   = $acceptedCorrelations
        AcceptedRequestLifecycleStates     = $acceptedLifecycleStates
        RequestLifecycleState              = $lifecycleState
        LifecycleCorrelation               = $lifecycleCorrelation
        CorrelatedRelationshipIds          = $correlatedRelationshipIds
        RequestHistoryNotes                = $historyNotes
    }

    foreach ($historyField in $historyFields.GetEnumerator()) {
        if ($null -eq $Item.PSObject.Properties[$historyField.Key]) {
            $historyMemberParameters = @{
                InputObject = $Item
                MemberType  = 'NoteProperty'
                Name        = $historyField.Key
                Value       = $historyField.Value
            }
            Add-Member @historyMemberParameters
        }
        else {
            $Item.($historyField.Key) = $historyField.Value
        }
    }
}

function New-GovernanceMaintenanceUpdatePlan {
    <#
    .SYNOPSIS
    Erzeugt aus dem strukturierten Option-[4]-Assessment den rein lesenden Update-Plan von sichtbarer Option [5].

    .DESCRIPTION
    Diese lokale Planungsfunktion nutzt ausschließlich AssessmentState, MaintenanceEligible und normalisierte
    Assessments. Sie wiederholt weder Missing/Stale noch Graph-Lesezugriffe und verwendet Reconciliation.Work nicht.
    Request- und Beziehungsindizes entstehen einmal je Planung über Get-GovernanceMaintenanceLifecycleIndex. Je
    Member/Template trennt Get-GovernanceMaintenanceRequestPartition aktuell ausstehende Arbeit (Pending, Konflikt,
    Unknown) von angenommener, abgelehnter, abgelaufener und sonstiger Historie; nur aktuell gültige Pending Requests
    entscheiden über Wiederverwendung, Duplikat- und Konfliktblockierung. Angenommene Historie verhindert keine neue
    Request-Erstellung, außer ein angenommener Request der Zielversion liegt im dokumentierten Verifikationsfenster und
    ist keiner aktiven oder beendeten Beziehung zuordenbar (AcceptedAwaitingVerification, dann nur Master-Verifikation).
    OtherGroup wird als Excluded ausgeschlossen und nicht blockiert. Onboarding, Cleanup, Datenfehler, mehrdeutige
    Beziehungen/Requests und Konfigurationsfehler werden als Blocked, CleanupOnly oder OnboardingOnly markiert und
    erreichen niemals Request-Erstellung oder Annahme. Eine bestehende Missing- oder Stale-Beziehung wird unabhängig von
    der Template-Klassifikation über denselben Lebenszyklus geplant; der Template-Name und der TemplateManagementState
    entscheiden nie über die Ausführbarkeit.

    .PARAMETER Assessment
    Frische Ergebnisse von Invoke-GovernanceMaintenanceAssessment.

    .PARAMETER ConfiguredMember
    Einmalig aus Get-GovernanceMaintenanceMemberMetadata geladene und aufgelöste Member-Metadaten.

    .PARAMETER MasterTenantId
    Kanonische Tenant-ID von Master001 für strikte Request-Zuordnung.

    .PARAMETER RelationshipInventory
    Einmal je Lauf gelesener Master-Beziehungsbestand aller Status für die Lebenszykluszuordnung angenommener Requests.
    Fehlt er, stehen nur die aktiven Beziehungen der Assessments zur Verfügung.

    .PARAMETER ReferenceTime
    Einheitlicher UTC-Bewertungszeitpunkt für Ablaufzeiten und das Verifikationsfenster.

    .OUTPUTS
    PSCustomObject je ausgewähltem Member mit Member-Identität, Planstatus, Items, Diagnose und Zählern einschließlich
    ExcludedItems und IgnoredOtherGroup. Jedes Item trägt MemberName, MemberTenantFqdn und MemberTenantId sowie additiv
    PlanState, PlanCategory, Blocked, BlockReason, TransitionType, RequestState, die Request-Mengen und die Historie
    angenommener Requests.

    .NOTES
    Der Plan enthält keine Schreiblogik. Der Executor wiederholt die Maintenance-Eignung unmittelbar vor jedem POST. Die
    Member-Identität stammt aus dem Option-[4]-Assessment und fällt feldweise nur auf die geladene Konfiguration zurück.
    InitialRequestState bleibt der unveränderte Option-[4]-Requestzustand.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $Assessment = @(),

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $ConfiguredMember,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [AllowEmptyCollection()]
        [object[]] $RelationshipInventory = @(),

        [DateTime] $ReferenceTime = [DateTime]::UtcNow
    )

    $lifecycleIndexParameters = @{
        Assessment            = @($Assessment | Where-Object { $null -ne $_ })
        RelationshipInventory = @($RelationshipInventory | Where-Object { $null -ne $_ })
    }
    $lifecycleIndex = Get-GovernanceMaintenanceLifecycleIndex @lifecycleIndexParameters
    $assessmentByTenantId = @{}
    $assessmentByFqdn = @{}

    foreach ($assessmentItem in @($Assessment | Where-Object { $null -ne $_ })) {
        $tenantId = [string] (
            Get-SafeProperty -InputObject $assessmentItem -Name 'MemberTenantId'
        )
        $fqdn = [string] (
            Get-SafeProperty -InputObject $assessmentItem -Name 'MemberTenantFqdn'
        )

        if (-not [string]::IsNullOrWhiteSpace($tenantId)) {
            $assessmentByTenantId[$tenantId.ToLowerInvariant()] = $assessmentItem
        }

        if (-not [string]::IsNullOrWhiteSpace($fqdn)) {
            $assessmentByFqdn[$fqdn.ToLowerInvariant()] = $assessmentItem
        }
    }

    $plans = [System.Collections.Generic.List[object]]::new()

    foreach ($member in @($ConfiguredMember | Where-Object { $null -ne $_ })) {
        $memberFqdn = [string] (Get-SafeProperty -InputObject $member -Name 'MemberTenantFqdn')
        $memberTenantId = [string] (
            Get-SafeProperty -InputObject $member -Name 'MemberTenantId' -Default (
                Get-SafeProperty -InputObject $member -Name 'TenantId'
            )
        )
        $memberName = Get-SafeProperty -InputObject $member -Name 'MemberName'
        $items = [System.Collections.Generic.List[object]]::new()
        $memberAssessment = $null
        $configurationResolved = [bool] (
            Get-SafeProperty -InputObject $member -Name 'ConfigurationResolved' -Default $true
        )
        $configurationError = [string] (
            Get-SafeProperty -InputObject $member -Name 'ConfigurationError'
        )

        if (-not [string]::IsNullOrWhiteSpace($memberTenantId)) {
            $idKey = $memberTenantId.ToLowerInvariant()

            if ($assessmentByTenantId.ContainsKey($idKey)) {
                $memberAssessment = $assessmentByTenantId[$idKey]
            }
        }

        if ($null -eq $memberAssessment -and -not [string]::IsNullOrWhiteSpace($memberFqdn)) {
            $fqdnKey = $memberFqdn.ToLowerInvariant()

            if ($assessmentByFqdn.ContainsKey($fqdnKey)) {
                $memberAssessment = $assessmentByFqdn[$fqdnKey]
            }
        }

        # Die von Option [4] aufgelöste Identität hat Vorrang; leere Felder fallen nur auf die geladene Konfiguration
        # zurück. Es erfolgt keine neue Graph-Auflösung und kein Ableiten eines Namens aus FQDN oder Tenant-ID.
        $planMemberName = $memberName
        $planMemberFqdn = $memberFqdn
        $planMemberTenantId = $memberTenantId

        if ($null -ne $memberAssessment) {
            $assessedMemberName = Get-SafeProperty -InputObject $memberAssessment -Name 'MemberName'
            $assessedMemberFqdn = [string] (
                Get-SafeProperty -InputObject $memberAssessment -Name 'MemberTenantFqdn'
            )
            $assessedMemberTenantId = [string] (
                Get-SafeProperty -InputObject $memberAssessment -Name 'MemberTenantId'
            )

            if (-not [string]::IsNullOrWhiteSpace([string] $assessedMemberName)) {
                $planMemberName = $assessedMemberName
            }

            if (-not [string]::IsNullOrWhiteSpace($assessedMemberFqdn)) {
                $planMemberFqdn = $assessedMemberFqdn
            }

            if (-not [string]::IsNullOrWhiteSpace($assessedMemberTenantId)) {
                $planMemberTenantId = $assessedMemberTenantId
            }
        }

        if (-not $configurationResolved -or -not [string]::IsNullOrWhiteSpace($configurationError)) {
            $item = [pscustomobject]@{
                UpdateItemId                    = ''
                MemberName                      = $planMemberName
                MemberTenantFqdn                = $planMemberFqdn
                MemberTenantId                  = $planMemberTenantId
                TemplateId                      = ''
                TemplateDisplayName             = ''
                DesiredVersion                  = $null
                State                           = 'Blocked'
                Action                          = 'ReviewConfiguration'
                InitialRelationshipState        = ''
                InitialRequestState             = ''
                InitialRelationshipIds          = [string[]] @()
                InitialRelationshipVersions     = [object[]] @()
                InitialRequestIds               = [string[]] @()
                RequestId                       = ''
                RequestApiVersion               = ''
                RequestSnapshotVersion          = $null
                CreationStatus                  = 'NotAttempted'
                AcceptanceDecision              = 'None'
                AcceptanceStatus                = 'NotAttempted'
                VerificationStatus              = 'NotAttempted'
                FinalRelationshipIds            = [string[]] @()
                FinalRelationships              = [object[]] @()
                FinalRelationshipVersions       = [object[]] @()
                DuplicateActiveRelationshipCount = 0
                FinalPendingRequestIds          = [string[]] @()
                Reason                          = if ($configurationError) { $configurationError } else { 'Die Konfiguration ist für diesen Member mehrdeutig.' }
                NextStep                        = 'Konfiguration'
                Error                           = ''
                Diagnostics                     = [string[]] @($configurationError)
                Template                        = $null
                Relationships                   = [object[]] @()
                Requests                        = [object[]] @()
                Assessment                      = $memberAssessment
            }
            $items.Add($item)
        }
        elseif ($null -eq $memberAssessment) {
            $items.Add([pscustomobject]@{
                    UpdateItemId                    = ''
                    MemberName                      = $planMemberName
                    MemberTenantFqdn                = $planMemberFqdn
                    MemberTenantId                  = $planMemberTenantId
                    TemplateId                      = ''
                    TemplateDisplayName             = ''
                    DesiredVersion                  = $null
                    State                           = 'Blocked'
                    Action                          = 'ReviewAssessment'
                    InitialRelationshipState        = ''
                    InitialRequestState             = ''
                    InitialRelationshipIds          = [string[]] @()
                    InitialRelationshipVersions     = [object[]] @()
                    InitialRequestIds               = [string[]] @()
                    RequestId                       = ''
                    RequestApiVersion               = ''
                    RequestSnapshotVersion          = $null
                    CreationStatus                  = 'NotAttempted'
                    AcceptanceDecision              = 'None'
                    AcceptanceStatus                = 'NotAttempted'
                    VerificationStatus              = 'NotAttempted'
                    FinalRelationshipIds            = [string[]] @()
                    FinalRelationships              = [object[]] @()
                    FinalRelationshipVersions       = [object[]] @()
                    DuplicateActiveRelationshipCount = 0
                    FinalPendingRequestIds          = [string[]] @()
                    Reason                          = 'Für den ausgewählten Member liegt kein gültiges Option-[4]-Assessment vor.'
                    NextStep                        = 'Option [4]'
                    Error                           = ''
                    Diagnostics                     = [string[]] @('AssessmentMissing')
                    Template                        = $null
                    Relationships                   = [object[]] @()
                    Requests                        = [object[]] @()
                    Assessment                      = $null
                })
        }
        else {
            $assessmentState = [string] $memberAssessment.AssessmentState

            if ($assessmentState -in @('InitialOnboardingRequired', 'PendingOnboarding')) {
                $items.Add([pscustomobject]@{
                        UpdateItemId                    = ''
                        MemberName                      = $planMemberName
                        MemberTenantFqdn                = $planMemberFqdn
                        MemberTenantId                  = $planMemberTenantId
                        TemplateId                      = ''
                        TemplateDisplayName             = ''
                        DesiredVersion                  = $null
                        State                           = 'OnboardingOnly'
                        Action                          = 'NoUpdate'
                        InitialRelationshipState        = ''
                        InitialRequestState             = ''
                        InitialRelationshipIds          = [string[]] @()
                        InitialRelationshipVersions     = [object[]] @()
                        InitialRequestIds               = [string[]] @()
                        RequestId                       = ''
                        RequestApiVersion               = ''
                        RequestSnapshotVersion          = $null
                        CreationStatus                  = 'NotAttempted'
                        AcceptanceDecision              = 'None'
                        AcceptanceStatus                = 'NotAttempted'
                        VerificationStatus              = 'NotAttempted'
                        FinalRelationshipIds            = [string[]] @()
                        FinalRelationships              = [object[]] @()
                        FinalRelationshipVersions       = [object[]] @()
                        DuplicateActiveRelationshipCount = 0
                        FinalPendingRequestIds          = [string[]] @()
                        Reason                          = [string] $memberAssessment.AssessmentReason
                        NextStep                        = 'Option [1]'
                        Error                           = ''
                        Diagnostics                     = [string[]] @($memberAssessment.Diagnostics)
                        Template                        = $null
                        Relationships                   = [object[]] @()
                        Requests                        = [object[]] @($memberAssessment.Requests)
                        Assessment                      = $memberAssessment
                    })
            }
            elseif ($assessmentState -eq 'Failed' -or -not [bool] $memberAssessment.MaintenanceEligible) {
                $items.Add([pscustomobject]@{
                        UpdateItemId                    = ''
                        MemberName                      = $planMemberName
                        MemberTenantFqdn                = $planMemberFqdn
                        MemberTenantId                  = $planMemberTenantId
                        TemplateId                      = ''
                        TemplateDisplayName             = ''
                        DesiredVersion                  = $null
                        State                           = 'Blocked'
                        Action                          = 'ReviewAssessment'
                        InitialRelationshipState        = ''
                        InitialRequestState             = ''
                        InitialRelationshipIds          = [string[]] @()
                        InitialRelationshipVersions     = [object[]] @()
                        InitialRequestIds               = [string[]] @()
                        RequestId                       = ''
                        RequestApiVersion               = ''
                        RequestSnapshotVersion          = $null
                        CreationStatus                  = 'NotAttempted'
                        AcceptanceDecision              = 'None'
                        AcceptanceStatus                = 'NotAttempted'
                        VerificationStatus              = 'NotAttempted'
                        FinalRelationshipIds            = [string[]] @()
                        FinalRelationships              = [object[]] @()
                        FinalRelationshipVersions       = [object[]] @()
                        DuplicateActiveRelationshipCount = 0
                        FinalPendingRequestIds          = [string[]] @()
                        Reason                          = [string] $memberAssessment.AssessmentReason
                        NextStep                        = 'Option [4] / Diagnose'
                        Error                           = [string] $memberAssessment.Error
                        Diagnostics                     = [string[]] @($memberAssessment.Diagnostics)
                        Template                        = $null
                        Relationships                   = [object[]] @()
                        Requests                        = [object[]] @($memberAssessment.Requests)
                        Assessment                      = $memberAssessment
                    })
            }
            else {
                foreach ($templateAssessment in @(Get-SafeArray -InputObject $memberAssessment -Name 'Assessments')) {
                    $templateId = [string] (
                        Get-SafeProperty -InputObject $templateAssessment -Name 'TemplateId'
                    )
                    $desiredVersion = Get-SafeProperty -InputObject $templateAssessment -Name 'DesiredTemplateVersion'
                    $relationshipState = [string] (
                        Get-SafeProperty -InputObject $templateAssessment -Name 'RelationshipState'
                    )
                    $requestState = [string] (
                        Get-SafeProperty -InputObject $templateAssessment -Name 'RequestState'
                    )
                    $relationshipIds = [string[]] @(
                        Get-SafeArray -InputObject $templateAssessment -Name 'RelationshipIds'
                    )
                    $relationshipVersions = [object[]] @(
                        Get-SafeArray -InputObject $templateAssessment -Name 'Relationships' |
                            ForEach-Object {
                                (Get-RelationshipPolicy -Relationship $_).Version
                            }
                    )
                    $state = 'Blocked'
                    $action = 'NoUpdate'
                    $reason = [string] (
                        Get-SafeProperty -InputObject $templateAssessment -Name 'ClassificationReason'
                    )
                    $nextStep = ''
                    $requestId = ''
                    $requestApiVersion = ''
                    $requestSnapshotVersion = $null
                    $selectedRequest = $null
                    $itemDiagnostics = [System.Collections.Generic.List[string]]::new()

                    foreach ($assessmentDiagnostic in @(Get-SafeArray -InputObject $templateAssessment -Name 'Diagnostics')) {
                        $itemDiagnostics.Add([string] $assessmentDiagnostic)
                    }

                    # Statusbewusste Request-Mengen und Historie angenommener Requests einmal je Item aus dem Laufindex.
                    $requestPartition = $null
                    $acceptedLifecycle = $null

                    if (-not [string]::IsNullOrWhiteSpace($templateId)) {
                        $partitionParameters = @{
                            Index                 = $lifecycleIndex
                            GoverningTenantId     = $MasterTenantId
                            GovernedTenantId      = [string] $memberAssessment.MemberTenantId
                            TemplateId            = $templateId
                            DesiredVersion        = $desiredVersion
                            ReferenceTime         = $ReferenceTime
                            SkipVersionValidation = $null -eq $desiredVersion
                        }
                        $requestPartition = Get-GovernanceMaintenanceRequestPartition @partitionParameters
                        $lifecycleParameters = @{
                            Index           = $lifecycleIndex
                            AcceptedRequest = @($requestPartition.AcceptedRequestHistory)
                            DesiredVersion  = $desiredVersion
                            ReferenceTime   = $ReferenceTime
                        }
                        $acceptedLifecycle = Get-GovernanceMaintenanceAcceptedRequestLifecycle @lifecycleParameters
                    }

                    switch ($relationshipState) {
                        'Current' {
                            if ($requestState -in @('Pending', 'DuplicatePending', 'Unknown')) {
                                $state = 'Blocked'
                                $action = 'ReviewCurrentPendingRequest'
                                $reason = 'Die Beziehung ist bereits aktuell, besitzt aber einen auffälligen Request-Zustand.'
                                $nextStep = 'Option [4] / Diagnose'
                            }
                            else {
                                $state = 'Current'
                                $action = 'NoUpdate'
                                $reason = 'Die aktive Beziehung entspricht bereits der gewünschten Template-Version.'
                            }
                        }
                        'Orphan' {
                            $state = 'CleanupOnly'
                            $action = 'NoUpdate'
                            $nextStep = 'Option [6]'
                        }
                        'Empty' {
                            $state = 'CleanupOnly'
                            $action = 'NoUpdate'
                            $nextStep = 'Option [6]'
                        }
                        'OtherGroup' {
                            $state = 'Excluded'
                            $action = 'NoUpdate'
                            $reason = 'Die Beziehung gehört zu einer anderen Tenant-Gruppe und wird von Option [5] nicht verändert.'
                            $nextStep = ''
                        }
                        'DataUnavailable' {
                            $state = 'DataUnavailable'
                            $action = 'NoUpdate'
                            $reason = 'Template-, Zuweisungs- oder Beziehungsdaten reichen für eine sichere Aktualisierung nicht aus.'
                            $nextStep = 'Option [4] / Diagnose'
                        }
                        { $_ -in @('Missing', 'Stale') } {
                            if (
                                [bool] (Get-SafeProperty -InputObject $templateAssessment -Name 'DuplicateActiveRelationships' -Default $false) -and
                                $relationshipState -eq 'Stale'
                            ) {
                                $state = 'DuplicateActiveRelationships'
                                $action = 'NoUpdate'
                                $reason = 'Mehrere aktive Beziehungen verweisen auf das gewünschte Template; das Ziel ist nicht eindeutig.'
                                $nextStep = 'Option [4] / Diagnose'
                                break
                            }

                            $partitionState = 'Unknown'
                            $pendingCandidates = [object[]] @()
                            $awaitingRecords = [object[]] @()

                            if ($null -ne $requestPartition) {
                                $partitionState = [string] $requestPartition.RequestState
                                $pendingCandidates = [object[]] @($requestPartition.PendingRequests)

                                foreach ($requestDiagnostic in @($requestPartition.Diagnostics)) {
                                    $itemDiagnostics.Add([string] $requestDiagnostic)
                                }
                            }

                            if ($null -ne $acceptedLifecycle) {
                                $awaitingRecords = [object[]] @($acceptedLifecycle.AwaitingVerification)

                                foreach ($lifecycleDiagnostic in @($acceptedLifecycle.Diagnostics)) {
                                    $itemDiagnostics.Add([string] $lifecycleDiagnostic)
                                }
                            }

                            # Nur aktuell gültige Pending Requests entscheiden. Angenommene Historie blockiert nie, außer
                            # ein Request der Zielversion liegt im Verifikationsfenster und ist keiner Beziehung zuordenbar.
                            switch ($partitionState) {
                                'Pending' {
                                    if ($awaitingRecords.Count -gt 0) {
                                        $awaitingRecord = $awaitingRecords[0]
                                        $pendingRequestId = [string] (
                                            Get-SafeProperty -InputObject $pendingCandidates[0] -Name 'Id'
                                        )
                                        $state = 'Accepted_Unverified'
                                        $action = 'VerifyAcceptedRequest'
                                        $selectedRequest = $awaitingRecord.Request
                                        $requestId = [string] $awaitingRecord.RequestId
                                        $requestSnapshotVersion = $awaitingRecord.PolicyTemplateVersion
                                        $reason = (
                                            'Ein innerhalb des Verifikationsfensters angenommener Request derselben ' +
                                            'Zielversion wird zuerst im Master verifiziert; der gültige Pending Request ' +
                                            'wird in diesem Lauf nicht angenommen.'
                                        )
                                        $itemDiagnostics.Add(
                                            "Der gültige Pending Request '$pendingRequestId' bleibt bis zum Abschluss der " +
                                            'Verifikation oder bis zum Ablauf des Verifikationsfensters unverändert.'
                                        )
                                    }
                                    else {
                                        $state = "${relationshipState}_PendingRequest"
                                        $action = 'AcceptPendingRequest'
                                        $selectedRequest = $pendingCandidates[0]
                                        $requestId = [string] (Get-SafeProperty -InputObject $selectedRequest -Name 'Id')
                                        $requestSnapshotVersion = Get-SafeProperty -InputObject $selectedRequest -Name 'Version'
                                        $reason = 'Genau ein gültiger Pending Request mit aktueller Desired-Version wird wiederverwendet.'
                                    }
                                }
                                'DuplicatePending' {
                                    $state = 'DuplicatePendingRequests'
                                    $action = 'NoUpdate'
                                    $reason = 'Mehrere gültige Pending Requests entsprechen derselben Desired-Version.'
                                    $nextStep = 'Manuelle Klärung'
                                }
                                'ConflictingPending' {
                                    $state = 'ConflictingPendingRequest'
                                    $action = 'NoUpdate'
                                    $reason = (
                                        'Ein aktuell ausstehender Governance-Request stimmt bei Tenant, Template oder ' +
                                        'Zielversion nicht mit dem geplanten Update überein.'
                                    )
                                    $nextStep = 'Option [4] / Diagnose'
                                }
                                'Unknown' {
                                    $state = 'Blocked'
                                    $action = 'ReviewRequest'
                                    $reason = 'Der Requestzustand ist für eine sichere Wiederverwendung oder Neuanlage nicht vollständig lesbar.'
                                    $nextStep = 'Option [4] / Diagnose'
                                }
                                default {
                                    if ($awaitingRecords.Count -gt 0) {
                                        $awaitingRecord = $awaitingRecords[0]
                                        $state = 'Accepted_Unverified'
                                        $action = 'VerifyAcceptedRequest'
                                        $selectedRequest = $awaitingRecord.Request
                                        $requestId = [string] $awaitingRecord.RequestId
                                        $requestSnapshotVersion = $awaitingRecord.PolicyTemplateVersion
                                        $reason = (
                                            'Ein innerhalb des Verifikationsfensters angenommener Request derselben ' +
                                            'Zielversion ist noch keiner Beziehung zugeordnet; vor jeder Neuanlage wird die ' +
                                            'Zielbeziehung im Master verifiziert.'
                                        )
                                    }
                                    else {
                                        $state = "${relationshipState}_NoRequest"
                                        $action = 'CreateRequest'
                                        $reason = "Für die $relationshipState-Beziehung besteht kein gültiger Pending Request."
                                    }
                                }
                            }
                        }
                        default {
                            $state = 'DataUnavailable'
                            $action = 'NoUpdate'
                            $reason = "Unbekannter Beziehungszustand '$relationshipState'."
                            $nextStep = 'Option [4] / Diagnose'
                        }
                    }

                    $templateDataAvailable = [bool] (
                        Get-SafeProperty -InputObject $templateAssessment -Name 'TemplateDataAvailable' -Default $true
                    )
                    $assignmentDataAvailable = [bool] (
                        Get-SafeProperty -InputObject $templateAssessment -Name 'AssignmentDataAvailable' -Default $true
                    )

                    if (
                        $relationshipState -in @('Current', 'Missing', 'Stale') -and
                        (
                            -not $templateDataAvailable -or
                            -not $assignmentDataAvailable -or
                            [string]::IsNullOrWhiteSpace($templateId) -or
                            $templateId -notmatch $script:SafeIdPattern -or
                            $null -eq $desiredVersion -or
                            [string]::IsNullOrWhiteSpace([string] $memberAssessment.MemberTenantId) -or
                            ([string] $memberAssessment.MemberTenantId) -notmatch $script:GuidPattern
                        )
                    ) {
                        $state = 'DataUnavailable'
                        $action = 'NoUpdate'
                        $requestId = ''
                        $requestSnapshotVersion = $null
                        $selectedRequest = $null
                        $reason = 'Template-, Assignment- oder Member-Identitätsdaten sind für einen sicheren Update-Plan unvollständig.'
                        $nextStep = 'Option [4] / Diagnose'
                        $itemDiagnostics.Add('MaintenancePlanDataUnavailable')
                    }
                    elseif (
                        $relationshipState -in @('Missing', 'Stale') -and
                        (
                            $requestState -eq 'Unknown' -or
                            $requestState -eq 'DuplicatePending' -or
                            (
                                $requestState -eq 'Pending' -and
                                $state -in @('Missing_NoRequest', 'Stale_NoRequest')
                            )
                        )
                    ) {
                        $state = if ($requestState -eq 'DuplicatePending') {
                            'DuplicatePendingRequests'
                        }
                        else {
                            'Blocked'
                        }
                        $action = if ($requestState -eq 'Unknown') {
                            'ReviewRequest'
                        }
                        else {
                            'NoUpdate'
                        }
                        $requestId = ''
                        $requestSnapshotVersion = $null
                        $selectedRequest = $null
                        $reason = if ($requestState -eq 'Unknown') {
                            'Option [4] meldet einen unklaren Requestzustand (Unknown); eine sichere Wiederverwendung oder Neuanlage ist nicht möglich.'
                        }
                        elseif ($requestState -eq 'DuplicatePending') {
                            'Option [4] meldet mehrere gültige Pending Requests (DuplicatePending) für dieses Template.'
                        }
                        else {
                            'Option [4] meldet einen gültigen Pending Request, der keinem eindeutig wiederverwendbaren Request zugeordnet werden kann.'
                        }
                        $nextStep = 'Option [4] / Diagnose'
                        $itemDiagnostics.Add("MaintenanceRequestStateMismatch: $requestState")
                    }

                    $plannedTemplateItem = [pscustomobject]@{
                        UpdateItemId                     = "$($memberAssessment.MemberTenantId):$($templateId):$($desiredVersion)"
                        MemberName                       = $planMemberName
                        MemberTenantFqdn                 = $planMemberFqdn
                        MemberTenantId                   = $planMemberTenantId
                        TemplateId                       = $templateId
                        TemplateDisplayName              = [string] (
                            Get-SafeProperty -InputObject $templateAssessment -Name 'TemplateDisplayName'
                        )
                        DesiredVersion                   = $desiredVersion
                        State                            = $state
                        Action                           = $action
                        InitialRelationshipState         = $relationshipState
                        InitialRequestState              = $requestState
                        InitialRelationshipIds           = $relationshipIds
                        InitialRelationshipVersions      = $relationshipVersions
                        InitialRequestIds                = [string[]] @(
                            Get-SafeArray -InputObject $templateAssessment -Name 'RequestIds'
                        )
                        RequestId                        = $requestId
                        RequestApiVersion                = $requestApiVersion
                        RequestSnapshotVersion           = $requestSnapshotVersion
                        CreationStatus                   = if ($action -eq 'CreateRequest') { 'Planned' } else { 'NotAttempted' }
                        AcceptanceDecision               = 'None'
                        AcceptanceStatus                 = 'NotAttempted'
                        VerificationStatus               = 'NotAttempted'
                        FinalRelationshipIds             = [string[]] @()
                        FinalRelationships               = [object[]] @()
                        FinalRelationshipVersions        = [object[]] @()
                        DuplicateActiveRelationshipCount = [int] (
                            Get-SafeProperty -InputObject $templateAssessment -Name 'ActiveRelationshipCount' -Default 0
                        )
                        FinalPendingRequestIds           = [string[]] @(
                            Get-SafeArray -InputObject $templateAssessment -Name 'PendingRequestIds'
                        )
                        Reason                           = $reason
                        NextStep                         = $nextStep
                        Error                            = ''
                        Diagnostics                      = [string[]] $itemDiagnostics.ToArray()
                        Template                         = Get-SafeProperty -InputObject $templateAssessment -Name 'Template'
                        Relationships                    = [object[]] @(Get-SafeArray -InputObject $templateAssessment -Name 'Relationships')
                        Requests                         = [object[]] @(Get-SafeArray -InputObject $templateAssessment -Name 'Requests')
                        Assessment                       = $templateAssessment
                    }
                    $historyParameters = @{
                        Item      = $plannedTemplateItem
                        Partition = $requestPartition
                        Lifecycle = $acceptedLifecycle
                    }
                    Add-GovernanceMaintenanceUpdateItemRequestHistory @historyParameters
                    $items.Add($plannedTemplateItem)
                }
            }
        }

        foreach ($plannedItem in $items) {
            if ($null -eq $plannedItem.PSObject.Properties['RequestLifecycleState']) {
                Add-GovernanceMaintenanceUpdateItemRequestHistory -Item $plannedItem
            }

            Set-GovernanceMaintenanceUpdateItemTrace -Item $plannedItem -Plan
        }

        $plans.Add([pscustomobject]@{
                UpdateRunId        = ''
                AssessmentCapturedAt = if ($null -ne $memberAssessment) {
                    Get-SafeProperty -InputObject $memberAssessment -Name 'CompletedAt'
                }
                else {
                    $null
                }
                MemberName          = $planMemberName
                MemberTenantFqdn    = $planMemberFqdn
                MemberTenantId      = $planMemberTenantId
                AssessmentState     = if ($null -ne $memberAssessment) { [string] $memberAssessment.AssessmentState } else { '' }
                MaintenanceEligible = if ($null -ne $memberAssessment) { [bool] $memberAssessment.MaintenanceEligible } else { $false }
                Status              = 'Planned'
                TemplatesAssessed   = if ($null -ne $memberAssessment) { @(Get-SafeArray -InputObject $memberAssessment -Name 'Assessments').Count } else { 0 }
                UpdatesRequired     = @(
                    $items | Where-Object {
                        [string] $_.State -in @(
                            'Missing_NoRequest', 'Missing_PendingRequest',
                            'Stale_NoRequest', 'Stale_PendingRequest',
                            'Accepted_Unverified'
                        )
                    }
                ).Count
                PendingRequestsFound = @(
                    $items | Where-Object {
                        [string] $_.State -in @('Missing_PendingRequest', 'Stale_PendingRequest')
                    }
                ).Count
                RequestsCreated      = 0
                RequestCreationFailed = 0
                RequestsAccepted     = 0
                RequestsSkipped      = 0
                RequestAcceptanceFailed = 0
                RelationshipsVerified = 0
                RelationshipVerificationFailed = 0
                RequestsStillPending = 0
                AcceptedUnverified   = 0
                BlockedItems         = @(
                    $items | Where-Object {
                        [string] $_.State -in @(
                            'Blocked', 'DataUnavailable', 'ConflictingPendingRequest',
                            'DuplicatePendingRequests', 'DuplicateActiveRelationships'
                        )
                    }
                ).Count
                ExcludedItems        = @(
                    $items | Where-Object { [string] $_.State -in $script:MaintenanceExcludedStates }
                ).Count
                IgnoredOtherGroup    = @(
                    $items | Where-Object {
                        [string] $_.State -in $script:MaintenanceExcludedStates -and
                        [string] $_.InitialRelationshipState -eq 'OtherGroup'
                    }
                ).Count
                StartedAt            = $null
                CompletedAt          = $null
                Duration             = [TimeSpan]::Zero
                AuthenticationIdentity = $null
                PlanConsistent       = $null
                Error                = if ($null -ne $memberAssessment) { [string] $memberAssessment.Error } else { $configurationError }
                Diagnostics          = if ($null -ne $memberAssessment) {
                    [string[]] @($memberAssessment.Diagnostics)
                }
                elseif ($configurationError) {
                    [string[]] @($configurationError)
                }
                else {
                    [string[]] @()
                }
                Items                 = $items.ToArray()
                Assessment            = $memberAssessment
                Configuration         = $member
            })
    }

    return $plans.ToArray()
}

function Set-GovernanceMaintenanceUpdateItemFailure {
    <#
    .SYNOPSIS
    Markiert ein normalisiertes Update-Item sicher als fehlgeschlagen und ergänzt bereinigte Diagnose.

    .DESCRIPTION
    Diese rein lokale Ergebnisfunktion verändert ausschließlich einen vorbereiteten Update-Plan-Eintrag. Sie erhält
    alle Identitäts-, Baseline- und Rohobjektfelder unverändert, setzt Zielzustand, Phase und Fehlertext und bereinigt
    Diagnosetexte über Protect-SensitiveText. Microsoft Graph wird nicht aufgerufen.

    .PARAMETER Item
    Das Update-Item aus New-GovernanceMaintenanceUpdatePlan.

    .PARAMETER State
    Zielzustand des Fehlers, beispielsweise RequestCreationFailed oder AcceptanceFailed.

    .PARAMETER Phase
    Fachliche Phase für Reason und Diagnose.

    .PARAMETER ErrorText
    Bereits ermittelter, bereinigter Fehlertext.

    .OUTPUTS
    Das unveränderte Itemobjekt mit additiv gesetzten Fehlerfeldern.

    .NOTES
    Tokens und Autorisierungsheader werden niemals in das öffentliche Ergebnis übernommen.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [string] $State,

        [Parameter(Mandatory)]
        [string] $Phase,

        [Parameter(Mandatory)]
        [string] $ErrorText
    )

    $Item.State = $State
    $Item.Error = Protect-SensitiveText -Value $ErrorText
    $Item.Action = 'NoUpdate'
    $Item.Reason = "$Phase fehlgeschlagen."
    $diagnostics = [System.Collections.Generic.List[string]]::new()

    foreach ($existing in @($Item.Diagnostics)) {
        $diagnostics.Add([string] $existing)
    }

    $diagnostics.Add("${Phase}: $($Item.Error)")
    $Item.Diagnostics = [string[]] $diagnostics.ToArray()

    return $Item
}

function Get-GovernanceMaintenanceUpdateItemPresentation {
    <#
    .SYNOPSIS
    Ordnet ein Update-Item genau einer Operatorkategorie zu und liefert Zustand, Aktion, Blockgrund und Empfehlung.

    .DESCRIPTION
    Diese rein lokale Darstellungshilfe der sichtbaren Option [5] liest ausschließlich bereits gesetzte strukturierte
    Felder eines Plan- oder Ergebnis-Items: State, Action, Reason, Error sowie Ausgangs-, Request-, Annahme- und
    Erstellungsstatus. Sie klassifiziert nicht neu, verändert keine internen Zustände und ruft Microsoft Graph nicht auf.
    Der Blockgrund wird ausschließlich aus Reason und Error des Items gebildet; fehlen beide, nennt die Funktion den
    strukturierten Zustand und vermutet niemals eine Ursache.

    .PARAMETER Item
    Update-Item aus New-GovernanceMaintenanceUpdatePlan oder ein bereits ausgeführtes Ergebnis-Item.

    .OUTPUTS
    PSCustomObject mit Category, ActionText, StateText, Blocked, BlockReason und Recommendation.

    .NOTES
    Plankategorien: Request neu erforderlich, Request vorhanden und wiederverwendbar, Keine Änderung erforderlich,
    Ausgeschlossen, Blockiert, Nur Bereinigung, Nur Onboarding und Fehlgeschlagen. Ausgeschlossen (OtherGroup) ist kein
    Fehler und nie blockiert. Reine Ergebniszustände erhalten eigene Texte.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    $itemState = [string] (Get-SafeProperty -InputObject $Item -Name 'State')
    $itemAction = [string] (Get-SafeProperty -InputObject $Item -Name 'Action')
    $itemReason = ([string] (Get-SafeProperty -InputObject $Item -Name 'Reason')).Trim()
    $itemError = ([string] (Get-SafeProperty -InputObject $Item -Name 'Error')).Trim()
    $relationshipState = [string] (Get-SafeProperty -InputObject $Item -Name 'InitialRelationshipState')
    $requestState = [string] (Get-SafeProperty -InputObject $Item -Name 'InitialRequestState')
    $creationStatus = [string] (Get-SafeProperty -InputObject $Item -Name 'CreationStatus')
    $acceptanceDecision = [string] (Get-SafeProperty -InputObject $Item -Name 'AcceptanceDecision')
    $isBlocked = $itemState -in $script:MaintenanceBlockedStates
    $category = ''
    $actionText = ''

    if ($itemState -in $script:MaintenanceNewRequestStates) {
        $category = 'Request neu erforderlich'
        $actionText = $category
    }
    elseif ($itemState -in $script:MaintenancePendingRequestStates) {
        $category = 'Request vorhanden und wiederverwendbar'
        $actionText = $category
    }
    elseif ($itemState -eq 'Accepted_Unverified') {
        $category = 'Request vorhanden und wiederverwendbar'
        $actionText = 'Request bereits angenommen; nur Master-Verifikation'
    }
    elseif ($itemState -eq 'Current') {
        $category = 'Keine Änderung erforderlich'
        $actionText = $category
    }
    elseif ($itemState -in $script:MaintenanceExcludedStates) {
        $category = 'Ausgeschlossen'
        $actionText = 'Keine Änderung durch Option [5]'
    }
    elseif ($isBlocked) {
        $category = 'Blockiert'
        $actionText = $category
    }
    elseif ($itemState -eq 'CleanupOnly') {
        $category = 'Nur Bereinigung'
        $actionText = 'Nur Bereinigung über Option [6]'
    }
    elseif ($itemState -eq 'OnboardingOnly') {
        $category = 'Nur Onboarding'
        $actionText = 'Nur Onboarding: Option [1]'
    }
    elseif ($itemState -in $script:MaintenanceFailedStates) {
        $category = 'Fehlgeschlagen'
        $actionText = $category
    }
    elseif ($itemState -eq 'RequestCreated') {
        $category = 'Request angelegt'
        $actionText = 'Request angelegt; Annahme ausstehend'
    }
    elseif ($itemState -eq 'AcceptanceSkipped') {
        $category = 'Annahme übersprungen'
        $actionText = $category
    }
    elseif ($itemState -eq 'Accepted_Verified') {
        $category = 'Aktualisiert und verifiziert'
        $actionText = $category
    }
    else {
        $category = "Zustand $itemState"
        $actionText = $category
    }

    $stateText = $relationshipState

    if ([string]::IsNullOrWhiteSpace($stateText)) {
        $itemAssessment = Get-SafeProperty -InputObject $Item -Name 'Assessment'
        $memberAssessmentState = [string] (
            Get-SafeProperty -InputObject $itemAssessment -Name 'AssessmentState'
        )
        $stateText = if (-not [string]::IsNullOrWhiteSpace($memberAssessmentState)) {
            $memberAssessmentState
        }
        elseif ($itemAction -eq 'ReviewConfiguration') {
            'Konfiguration nicht eindeutig'
        }
        elseif ($itemAction -eq 'ReviewAssessment') {
            'Keine gültige Option-[4]-Bewertung'
        }
        else {
            $itemState
        }
    }

    $blockReason = ''

    if ($isBlocked) {
        $blockReason = $itemReason

        if (
            -not [string]::IsNullOrWhiteSpace($itemError) -and
            -not $blockReason.Contains($itemError)
        ) {
            $blockReason = (@($blockReason, "Fehler: $itemError") | Where-Object { $_ }) -join ' '
        }

        if ([string]::IsNullOrWhiteSpace($blockReason)) {
            $blockReason = "Der strukturierte Zustand '$itemState' verhindert eine sichere Aktualisierung."
        }
    }

    $requestRelated = (
        $itemState -in @('DuplicatePendingRequests', 'ConflictingPendingRequest') -or
        $itemAction -in @('ReviewRequest', 'ReviewCurrentPendingRequest') -or
        (
            $itemState -eq 'Blocked' -and
            $relationshipState -in @('Missing', 'Stale') -and
            $requestState -in @('Pending', 'DuplicatePending', 'Unknown')
        )
    )
    $recommendation = if ($itemState -eq 'CleanupOnly') {
        'Option [6] Remove-GovernanceRelationshipCandidate verwenden.'
    }
    elseif ($itemState -eq 'OnboardingOnly') {
        'Option [1] Invoke-GovernanceTenantOnboarding verwenden.'
    }
    elseif ($itemState -in $script:MaintenanceFailedStates) {
        'Diagnose prüfen und Option [5] erneut ausführen.'
    }
    elseif (-not $isBlocked) {
        ''
    }
    elseif ($acceptanceDecision -eq 'PlanAborted') {
        'Option [5] erneut ausführen, wenn die Aktualisierung durchgeführt werden soll.'
    }
    elseif ($requestRelated) {
        'Widersprüchlichen oder unklaren Requestzustand klären und Option [5] danach erneut ausführen.'
    }
    elseif ($itemState -eq 'DuplicateActiveRelationships') {
        'Beziehungen über Option [3] prüfen und über die vorgesehene freigegebene Operation bereinigen.'
    }
    elseif ($itemState -eq 'DataUnavailable') {
        'Diagnose prüfen und Option [4] erneut ausführen.'
    }
    elseif ($itemAction -eq 'ReviewConfiguration') {
        'Konfiguration in governanceRelationships.json korrigieren und Option [5] erneut ausführen.'
    }
    elseif ($creationStatus -eq 'Refused') {
        'Bestehende Beziehungen über Option [3] und Option [4] prüfen; danach Option [5] erneut ausführen.'
    }
    else {
        'Diagnose prüfen und Option [4] erneut ausführen.'
    }

    return [pscustomobject]@{
        Category       = $category
        ActionText     = $actionText
        StateText      = $stateText
        Blocked        = [bool] $isBlocked
        BlockReason    = $blockReason
        Recommendation = $recommendation
    }
}

function Test-GovernanceMaintenanceUpdateItemExecuted {
    <#
    .SYNOPSIS
    Prüft lokal, ob für ein Update-Item in diesem Lauf eine Annahme oder Master-Verifikation stattgefunden hat.

    .DESCRIPTION
    Diese rein lesende Hilfsfunktion der sichtbaren Option [5] wertet ausschließlich AcceptanceStatus und
    VerificationStatus eines Update-Items aus. Nur ausgeführte Items erhalten einen Beziehungsübergang; geplante,
    blockierte, übersprungene oder unter -WhatIf dargestellte Items bleiben ohne TransitionType. Die Funktion verändert
    nichts und ruft Microsoft Graph nicht auf.

    .PARAMETER Item
    Update-Item aus dem Aktualisierungsplan oder -ergebnis.

    .OUTPUTS
    System.Boolean.

    .NOTES
    Verified, Unverified und Failed bedeuten, dass die bestehende Verifikation gelaufen oder technisch gescheitert ist.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    $verificationStatus = [string] (Get-SafeProperty -InputObject $Item -Name 'VerificationStatus')
    $acceptanceStatus = [string] (Get-SafeProperty -InputObject $Item -Name 'AcceptanceStatus')

    return (
        $verificationStatus -in @('Verified', 'Unverified', 'Failed') -or
        $acceptanceStatus -eq 'Accepted'
    )
}

function Get-GovernanceMaintenanceTransitionType {
    <#
    .SYNOPSIS
    Leitet den rein darstellenden Beziehungsübergang eines ausgeführten Update-Items aus Baseline- und Endevidenz ab.

    .DESCRIPTION
    Diese rein lokale Funktion der sichtbaren Option [5] liest ausschließlich die bereits erfassten Felder
    InitialRelationshipIds, InitialRelationshipVersions, FinalRelationshipIds, FinalRelationshipVersions und
    DesiredVersion. Sie ändert keine Verifikationsregel, setzt keinen Item-Zustand und ruft Microsoft Graph nicht auf.
    In-place-Verhalten wird niemals angenommen: Ohne eindeutige Evidenz lautet das Ergebnis Unverified.

    .PARAMETER Item
    Ausgeführtes Update-Item mit Baseline- und Endbeziehungsevidenz.

    .OUTPUTS
    System.String: InPlaceUpdated, CreatedNewRelationship, ReplacedRelationship, Unchanged,
    DuplicateFinalRelationships oder Unverified.

    .NOTES
    InPlaceUpdated verlangt dieselbe einzige Beziehungs-ID mit Baseline-Version ungleich und Endversion gleich der
    Desired-Version. ReplacedRelationship verlangt eine abweichende einzige End-ID, die alte ID ist damit nicht mehr Teil
    der aktiven Endmenge.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $initialIds = @(
        Get-SafeArray -InputObject $Item -Name 'InitialRelationshipIds' |
            ForEach-Object { [string] $_ } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    )
    $finalIds = @(
        Get-SafeArray -InputObject $Item -Name 'FinalRelationshipIds' |
            ForEach-Object { [string] $_ } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    )
    $initialVersionValues = @(Get-SafeArray -InputObject $Item -Name 'InitialRelationshipVersions')
    $finalVersionValues = @(Get-SafeArray -InputObject $Item -Name 'FinalRelationshipVersions')
    $desiredVersion = Get-SafeProperty -InputObject $Item -Name 'DesiredVersion'

    if ($finalIds.Count -gt 1) {
        return 'DuplicateFinalRelationships'
    }

    if ($finalIds.Count -eq 0) {
        return 'Unverified'
    }

    $finalVersion = if ($finalVersionValues.Count -eq 1) { $finalVersionValues[0] } else { $null }
    $finalIsDesired = Test-VersionEqual -Left $finalVersion -Right $desiredVersion

    if ($initialIds.Count -eq 0) {
        if ($finalIsDesired) {
            return 'CreatedNewRelationship'
        }

        return 'Unverified'
    }

    if ($initialIds.Count -ne 1) {
        return 'Unverified'
    }

    $initialVersion = if ($initialVersionValues.Count -eq 1) { $initialVersionValues[0] } else { $null }

    if ([string]::Equals($initialIds[0], $finalIds[0], $comparison)) {
        if (Test-VersionEqual -Left $initialVersion -Right $finalVersion) {
            return 'Unchanged'
        }

        if (
            $finalIsDesired -and
            $null -ne $initialVersion -and
            -not (Test-VersionEqual -Left $initialVersion -Right $desiredVersion)
        ) {
            return 'InPlaceUpdated'
        }

        return 'Unverified'
    }

    if ($finalIsDesired) {
        return 'ReplacedRelationship'
    }

    return 'Unverified'
}

function Set-GovernanceMaintenanceUpdateItemTrace {
    <#
    .SYNOPSIS
    Ergänzt ein Update-Item additiv um Plan- und Ergebnisnachverfolgung, ohne Zustände oder Lebenszyklusfelder zu ändern.

    .DESCRIPTION
    Diese lokale Ergebnisfunktion der sichtbaren Option [5] stellt sicher, dass PlanState, PlanCategory, Blocked,
    BlockReason und TransitionType als Eigenschaften existieren. Mit -Plan werden PlanState und PlanCategory aus dem
    soeben geplanten Zustand eingefroren. Ohne -Plan werden Blocked und BlockReason aus dem finalen Zustand und
    TransitionType ausschließlich aus bereits erfasster Baseline- und Endevidenz ausgeführter Items abgeleitet. State,
    Action sowie Request-, Annahme-, Verifikations- und Rohdatenfelder bleiben unverändert; Microsoft Graph wird nicht
    aufgerufen.

    .PARAMETER Item
    Update-Item aus dem Aktualisierungsplan oder -ergebnis.

    .PARAMETER Plan
    Friert PlanState und PlanCategory zum Planungszeitpunkt ein.

    .OUTPUTS
    Kein Rückgabewert.

    .NOTES
    Fehlende Felder älterer oder manuell erzeugter Items werden als NoteProperty ergänzt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [switch] $Plan
    )

    foreach ($traceField in @('PlanState', 'PlanCategory', 'Blocked', 'BlockReason', 'TransitionType')) {
        if ($null -eq $Item.PSObject.Properties[$traceField]) {
            $traceMemberParameters = @{
                MemberType = 'NoteProperty'
                Name       = $traceField
                Value      = $null
            }
            $Item | Add-Member @traceMemberParameters
        }
    }

    $presentation = Get-GovernanceMaintenanceUpdateItemPresentation -Item $Item

    if ($Plan) {
        $Item.PlanState = [string] (Get-SafeProperty -InputObject $Item -Name 'State')
        $Item.PlanCategory = [string] $presentation.Category
        $Item.TransitionType = ''
    }
    else {
        if ($null -eq $Item.PlanState) {
            $Item.PlanState = ''
        }

        if ($null -eq $Item.PlanCategory) {
            $Item.PlanCategory = ''
        }

        $Item.TransitionType = if (Test-GovernanceMaintenanceUpdateItemExecuted -Item $Item) {
            Get-GovernanceMaintenanceTransitionType -Item $Item
        }
        else {
            ''
        }
    }

    $Item.Blocked = [bool] $presentation.Blocked
    $Item.BlockReason = [string] $presentation.BlockReason
}

function Get-GovernanceMaintenanceUpdatePlanItemCounts {
    <#
    .SYNOPSIS
    Zählt Plan-Items eines Members oder aller Member nach Ausgangs-, Aktions- und Blockierzustand.

    .DESCRIPTION
    Diese rein lokale Zählfunktion der sichtbaren Option [5] verwendet ausschließlich die gemeinsamen Zustandsmengen
    und die übergebenen Items. Memberzeilen und Gesamtzähler werden mit derselben Funktion gezählt, damit Darstellung
    und Plan-Konsistenzprüfung dieselben Regeln verwenden. Microsoft Graph wird nicht aufgerufen.

    .PARAMETER Item
    Plan-Items eines Members oder aller Member.

    .OUTPUTS
    PSCustomObject mit Missing, Stale, UpdatesRequired, NewRequests, ExistingPending, AcceptedUnverified,
    BlockedItems, ExcludedItems, IgnoredOtherGroup, Current, CleanupOnly und OnboardingOnly.

    .NOTES
    Missing und Stale zählen den Ausgangszustand einschließlich blockierter Items; Aktionszähler nutzen den Planzustand.
    Ausgeschlossene OtherGroup-Items zählen nie als blockiert.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $Item = @()
    )

    $itemCounts = [ordered]@{
        Missing            = 0
        Stale              = 0
        UpdatesRequired    = 0
        NewRequests        = 0
        ExistingPending    = 0
        AcceptedUnverified = 0
        BlockedItems       = 0
        ExcludedItems      = 0
        IgnoredOtherGroup  = 0
        Current            = 0
        CleanupOnly        = 0
        OnboardingOnly     = 0
    }

    foreach ($countedItem in @($Item | Where-Object { $null -ne $_ })) {
        $countedState = [string] (Get-SafeProperty -InputObject $countedItem -Name 'State')
        $countedRelationshipState = [string] (
            Get-SafeProperty -InputObject $countedItem -Name 'InitialRelationshipState'
        )

        if ($countedRelationshipState -eq 'Missing') {
            $itemCounts['Missing'] += 1
        }

        if ($countedRelationshipState -eq 'Stale') {
            $itemCounts['Stale'] += 1
        }

        if ($countedState -in $script:MaintenanceActionableStates) {
            $itemCounts['UpdatesRequired'] += 1
        }

        if ($countedState -in $script:MaintenanceNewRequestStates) {
            $itemCounts['NewRequests'] += 1
        }

        if ($countedState -in $script:MaintenancePendingRequestStates) {
            $itemCounts['ExistingPending'] += 1
        }

        if ($countedState -eq 'Accepted_Unverified') {
            $itemCounts['AcceptedUnverified'] += 1
        }

        if ($countedState -in $script:MaintenanceBlockedStates) {
            $itemCounts['BlockedItems'] += 1
        }

        if ($countedState -in $script:MaintenanceExcludedStates) {
            $itemCounts['ExcludedItems'] += 1

            if ($countedRelationshipState -eq 'OtherGroup') {
                $itemCounts['IgnoredOtherGroup'] += 1
            }
        }

        if ($countedState -eq 'Current') {
            $itemCounts['Current'] += 1
        }

        if ($countedState -eq 'CleanupOnly') {
            $itemCounts['CleanupOnly'] += 1
        }

        if ($countedState -eq 'OnboardingOnly') {
            $itemCounts['OnboardingOnly'] += 1
        }

    }

    return [pscustomobject] $itemCounts
}

function Get-GovernanceMaintenanceUpdatePlanOverview {
    <#
    .SYNOPSIS
    Bildet Gesamt- und Memberzähler des Aktualisierungsplans ausschließlich aus den Items der Memberpläne.

    .DESCRIPTION
    Diese rein lokale Funktion der sichtbaren Option [5] liest je Memberplan genau die Items-Sammlung, die auch die
    Ausführung verwendet. Sie liefert Memberzeilen mit Identität, Zählern, gespeicherten Planerzählern und denselben
    Item-Referenzen sowie unabhängig aus der flachen Item-Menge berechnete Gesamtzähler. Blockierte Member sind Member
    mit mindestens einem blockierten und keinem ausführbaren Item; ausgeschlossene OtherGroup-Items zählen separat als
    ExcludedItems und IgnoredOtherGroup und machen keinen Member blockiert. Microsoft Graph wird nicht aufgerufen.

    .PARAMETER MemberPlan
    Ergebnisse aus New-GovernanceMaintenanceUpdatePlan.

    .OUTPUTS
    PSCustomObject mit SelectedMembers, AffectedMembers, BlockedMembers, Item-Zählern, MemberRows und Items.

    .NOTES
    Die Schleifenvariable heißt bewusst nicht $memberPlan, weil PowerShell-Variablen nicht case-sensitiv sind und die
    [object[]]-Typbindung des Parameters jedes Planobjekt in ein Array umwandeln würde.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $MemberPlan = @()
    )

    $planEntries = @($MemberPlan | Where-Object { $null -ne $_ })
    $allPlanItems = [System.Collections.Generic.List[object]]::new()
    $memberRows = [System.Collections.Generic.List[object]]::new()

    foreach ($planEntry in $planEntries) {
        $entryItems = @(Get-SafeArray -InputObject $planEntry -Name 'Items')

        foreach ($entryItem in $entryItems) {
            $allPlanItems.Add($entryItem)
        }

        $entryCounts = Get-GovernanceMaintenanceUpdatePlanItemCounts -Item $entryItems
        $memberRows.Add([pscustomobject]@{
                MemberName                 = Get-SafeProperty -InputObject $planEntry -Name 'MemberName'
                MemberTenantFqdn           = [string] (Get-SafeProperty -InputObject $planEntry -Name 'MemberTenantFqdn')
                MemberTenantId             = [string] (Get-SafeProperty -InputObject $planEntry -Name 'MemberTenantId')
                Missing                    = [int] $entryCounts.Missing
                Stale                      = [int] $entryCounts.Stale
                UpdatesRequired            = [int] $entryCounts.UpdatesRequired
                NewRequests                = [int] $entryCounts.NewRequests
                ExistingPending            = [int] $entryCounts.ExistingPending
                AcceptedUnverified         = [int] $entryCounts.AcceptedUnverified
                BlockedItems               = [int] $entryCounts.BlockedItems
                ExcludedItems              = [int] $entryCounts.ExcludedItems
                IgnoredOtherGroup          = [int] $entryCounts.IgnoredOtherGroup
                Current                    = [int] $entryCounts.Current
                CleanupOnly                = [int] $entryCounts.CleanupOnly
                OnboardingOnly             = [int] $entryCounts.OnboardingOnly
                Affected                   = [int] $entryCounts.UpdatesRequired -gt 0
                BlockedMember              = [int] $entryCounts.BlockedItems -gt 0 -and [int] $entryCounts.UpdatesRequired -eq 0
                StoredUpdatesRequired      = [int] (
                    Get-SafeProperty -InputObject $planEntry -Name 'UpdatesRequired' -Default 0
                )
                StoredPendingRequestsFound = [int] (
                    Get-SafeProperty -InputObject $planEntry -Name 'PendingRequestsFound' -Default 0
                )
                StoredBlockedItems         = [int] (
                    Get-SafeProperty -InputObject $planEntry -Name 'BlockedItems' -Default 0
                )
                StoredExcludedItems        = [int] (
                    Get-SafeProperty -InputObject $planEntry -Name 'ExcludedItems' -Default 0
                )
                Items                      = [object[]] $entryItems
                Plan                       = $planEntry
            })
    }

    $aggregateCounts = Get-GovernanceMaintenanceUpdatePlanItemCounts -Item $allPlanItems.ToArray()

    return [pscustomobject]@{
        SelectedMembers    = $memberRows.Count
        AffectedMembers    = @($memberRows | Where-Object { $_.Affected }).Count
        BlockedMembers     = @($memberRows | Where-Object { $_.BlockedMember }).Count
        UpdatesRequired    = [int] $aggregateCounts.UpdatesRequired
        NewRequests        = [int] $aggregateCounts.NewRequests
        ExistingPending    = [int] $aggregateCounts.ExistingPending
        AcceptedUnverified = [int] $aggregateCounts.AcceptedUnverified
        BlockedItems       = [int] $aggregateCounts.BlockedItems
        ExcludedItems      = [int] $aggregateCounts.ExcludedItems
        IgnoredOtherGroup  = [int] $aggregateCounts.IgnoredOtherGroup
        Missing            = [int] $aggregateCounts.Missing
        Stale              = [int] $aggregateCounts.Stale
        Current            = [int] $aggregateCounts.Current
        CleanupOnly        = [int] $aggregateCounts.CleanupOnly
        OnboardingOnly     = [int] $aggregateCounts.OnboardingOnly
        MemberRows         = $memberRows.ToArray()
        Items              = $allPlanItems.ToArray()
    }
}

function Test-GovernanceMaintenanceUpdatePlanConsistency {
    <#
    .SYNOPSIS
    Prüft vor jeder Mutation, ob Memberpläne, Items und Gesamtzähler des Aktualisierungsplans exakt übereinstimmen.

    .DESCRIPTION
    Diese rein lokale Prüfung der sichtbaren Option [5] verwendet Get-GovernanceMaintenanceUpdatePlanOverview. Sie
    vergleicht die unabhängig aus allen Items berechneten Gesamtzähler mit der Summe der Memberzeilen, die im Planer
    gespeicherten Zähler UpdatesRequired, PendingRequestsFound, BlockedItems und ExcludedItems mit den Item-Zuständen, die
    Member-Identität jedes Items mit seinem Memberplan sowie Template-ID, Desired-Version, Tenant-ID und eindeutige
    UpdateItemId jedes ausführbaren Items. Für ausführbare Items mit statusbewusstem RequestState gelten zusätzlich die
    Request-Invarianten: Neue Request-Erstellung nur ohne gültige, widersprüchliche oder unklare Pending Requests und ohne
    offene Verifikation eines angenommenen Requests, Wiederverwendung nur mit genau einem gültigen Pending Request und
    Verifikation nur bei AcceptedAwaitingVerification. Diagnosen enthalten nur sichere IDs, Zähler und Eigenschaftsnamen.
    Microsoft Graph wird nicht aufgerufen.

    .PARAMETER MemberPlan
    Ergebnisse aus New-GovernanceMaintenanceUpdatePlan.

    .OUTPUTS
    PSCustomObject mit Consistent, Diagnostics und Overview.

    .NOTES
    Bei Consistent = $false bietet Invoke-GovernanceMaintenanceUpdate kein [F] an, meldet keinen Member an und sendet
    keine Graph-Schreibanforderung.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $MemberPlan = @()
    )

    $planOverview = Get-GovernanceMaintenanceUpdatePlanOverview -MemberPlan $MemberPlan
    $consistencyDiagnostics = [System.Collections.Generic.List[string]]::new()
    $overviewRows = @($planOverview.MemberRows)

    foreach ($aggregateField in @(
            'UpdatesRequired'
            'NewRequests'
            'ExistingPending'
            'AcceptedUnverified'
            'BlockedItems'
            'ExcludedItems'
        )) {
        $memberSum = 0

        foreach ($overviewRow in $overviewRows) {
            $memberSum += [int] $overviewRow.$aggregateField
        }

        if ($memberSum -ne [int] $planOverview.$aggregateField) {
            $consistencyDiagnostics.Add(
                "PlanConsistency: Gesamtzähler $aggregateField = $($planOverview.$aggregateField), " +
                "Summe der Member-Items = $memberSum."
            )
        }
    }

    $derivedBlockedMembers = @(
        $overviewRows |
            Where-Object { [int] $_.BlockedItems -gt 0 -and [int] $_.UpdatesRequired -eq 0 }
    ).Count

    if ($derivedBlockedMembers -ne [int] $planOverview.BlockedMembers) {
        $consistencyDiagnostics.Add(
            "PlanConsistency: Gesamtzähler BlockedMembers = $($planOverview.BlockedMembers), " +
            "aus Member-Items = $derivedBlockedMembers."
        )
    }

    $seenUpdateItemIds = [System.Collections.Generic.HashSet[string]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )
    $comparison = [System.StringComparison]::OrdinalIgnoreCase

    for ($rowIndex = 0; $rowIndex -lt $overviewRows.Count; $rowIndex++) {
        $overviewRow = $overviewRows[$rowIndex]
        $rowTenantId = [string] $overviewRow.MemberTenantId
        $rowFqdn = [string] $overviewRow.MemberTenantFqdn
        $memberKey = if (-not [string]::IsNullOrWhiteSpace($rowTenantId)) {
            $rowTenantId
        }
        elseif (-not [string]::IsNullOrWhiteSpace($rowFqdn)) {
            $rowFqdn
        }
        else {
            "Member-Plan $($rowIndex + 1)"
        }

        if ([string]::IsNullOrWhiteSpace($rowTenantId) -and [string]::IsNullOrWhiteSpace($rowFqdn)) {
            $consistencyDiagnostics.Add(
                "PlanConsistency: Member ${memberKey}: MemberTenantFqdn und MemberTenantId fehlen."
            )
        }

        foreach ($counterCheck in @(
                @{ Field = 'UpdatesRequired'; Stored = 'StoredUpdatesRequired'; Derived = 'UpdatesRequired' }
                @{ Field = 'PendingRequestsFound'; Stored = 'StoredPendingRequestsFound'; Derived = 'ExistingPending' }
                @{ Field = 'BlockedItems'; Stored = 'StoredBlockedItems'; Derived = 'BlockedItems' }
                @{ Field = 'ExcludedItems'; Stored = 'StoredExcludedItems'; Derived = 'ExcludedItems' }
            )) {
            $storedValue = [int] $overviewRow.($counterCheck.Stored)
            $derivedValue = [int] $overviewRow.($counterCheck.Derived)

            if ($storedValue -ne $derivedValue) {
                $consistencyDiagnostics.Add(
                    "PlanConsistency: Member ${memberKey}: $($counterCheck.Field) gespeichert = $storedValue, " +
                    "aus Items = $derivedValue."
                )
            }
        }

        $rowItems = @($overviewRow.Items)

        for ($itemIndex = 0; $itemIndex -lt $rowItems.Count; $itemIndex++) {
            $rowItem = $rowItems[$itemIndex]
            $rowItemState = [string] (Get-SafeProperty -InputObject $rowItem -Name 'State')
            $updateItemId = [string] (Get-SafeProperty -InputObject $rowItem -Name 'UpdateItemId')
            $itemKey = if (-not [string]::IsNullOrWhiteSpace($updateItemId)) {
                $updateItemId
            }
            else {
                "Item $($itemIndex + 1)"
            }
            $itemTenantId = [string] (Get-SafeProperty -InputObject $rowItem -Name 'MemberTenantId')
            $itemFqdn = [string] (Get-SafeProperty -InputObject $rowItem -Name 'MemberTenantFqdn')

            if ([string]::IsNullOrWhiteSpace($itemTenantId) -and [string]::IsNullOrWhiteSpace($itemFqdn)) {
                $consistencyDiagnostics.Add(
                    "PlanConsistency: Member ${memberKey}, ${itemKey}: MemberTenantFqdn und MemberTenantId fehlen."
                )
            }

            if (
                -not [string]::IsNullOrWhiteSpace($itemTenantId) -and
                -not [string]::IsNullOrWhiteSpace($rowTenantId) -and
                -not [string]::Equals($itemTenantId, $rowTenantId, $comparison)
            ) {
                $consistencyDiagnostics.Add(
                    "PlanConsistency: Member ${memberKey}, ${itemKey}: MemberTenantId weicht vom Memberplan ab."
                )
            }

            if (
                -not [string]::IsNullOrWhiteSpace($itemFqdn) -and
                -not [string]::IsNullOrWhiteSpace($rowFqdn) -and
                -not [string]::Equals($itemFqdn, $rowFqdn, $comparison)
            ) {
                $consistencyDiagnostics.Add(
                    "PlanConsistency: Member ${memberKey}, ${itemKey}: MemberTenantFqdn weicht vom Memberplan ab."
                )
            }

            if ($rowItemState -notin $script:MaintenanceActionableStates) {
                continue
            }

            if ([string]::IsNullOrWhiteSpace([string] (Get-SafeProperty -InputObject $rowItem -Name 'TemplateId'))) {
                $consistencyDiagnostics.Add("PlanConsistency: Member ${memberKey}, ${itemKey}: TemplateId fehlt.")
            }

            if ($null -eq (Get-SafeProperty -InputObject $rowItem -Name 'DesiredVersion')) {
                $consistencyDiagnostics.Add("PlanConsistency: Member ${memberKey}, ${itemKey}: DesiredVersion fehlt.")
            }

            if ($itemTenantId -notmatch $script:GuidPattern) {
                $consistencyDiagnostics.Add(
                    "PlanConsistency: Member ${memberKey}, ${itemKey}: MemberTenantId ist keine gültige Tenant-ID."
                )
            }

            if ([string]::IsNullOrWhiteSpace($updateItemId)) {
                $consistencyDiagnostics.Add("PlanConsistency: Member ${memberKey}, ${itemKey}: UpdateItemId fehlt.")
            }
            elseif (-not $seenUpdateItemIds.Add($updateItemId)) {
                $consistencyDiagnostics.Add(
                    "PlanConsistency: Member ${memberKey}, ${itemKey}: UpdateItemId ist nicht eindeutig."
                )
            }

            # Statusbewusste Request-Invarianten gelten für jedes vom Planer erzeugte Item mit RequestState.
            $itemRequestState = [string] (Get-SafeProperty -InputObject $rowItem -Name 'RequestState')

            if ([string]::IsNullOrWhiteSpace($itemRequestState)) {
                continue
            }

            $itemPendingCount = @(Get-SafeArray -InputObject $rowItem -Name 'PendingRequests').Count
            $itemOpenRequestCount = (
                @(Get-SafeArray -InputObject $rowItem -Name 'ConflictingPendingRequests').Count +
                @(Get-SafeArray -InputObject $rowItem -Name 'UnknownStatusRequests').Count
            )
            $itemLifecycleState = [string] (Get-SafeProperty -InputObject $rowItem -Name 'RequestLifecycleState')

            if (
                $rowItemState -in $script:MaintenanceNewRequestStates -and
                (
                    $itemPendingCount -gt 0 -or
                    $itemOpenRequestCount -gt 0 -or
                    $itemLifecycleState -eq 'AcceptedAwaitingVerification'
                )
            ) {
                $consistencyDiagnostics.Add(
                    "PlanConsistency: Member ${memberKey}, ${itemKey}: Neue Request-Erstellung trotz aktuell " +
                    'ausstehender Requests oder offener Verifikation eines angenommenen Requests.'
                )
            }

            if ($rowItemState -in $script:MaintenancePendingRequestStates -and $itemPendingCount -ne 1) {
                $consistencyDiagnostics.Add(
                    "PlanConsistency: Member ${memberKey}, ${itemKey}: Pending-Wiederverwendung ohne genau einen " +
                    "gültigen Pending Request ($itemPendingCount)."
                )
            }

            if ($rowItemState -eq 'Accepted_Unverified' -and $itemLifecycleState -ne 'AcceptedAwaitingVerification') {
                $consistencyDiagnostics.Add(
                    "PlanConsistency: Member ${memberKey}, ${itemKey}: Verifikation geplant, obwohl kein angenommener " +
                    'Request im Verifikationsfenster offen ist.'
                )
            }
        }
    }

    return [pscustomobject]@{
        Consistent  = $consistencyDiagnostics.Count -eq 0
        Diagnostics = [string[]] $consistencyDiagnostics.ToArray()
        Overview    = $planOverview
    }
}

function Invoke-GovernanceMaintenanceRequestCreation {
    <#
    .SYNOPSIS
    Legt ausschließlich planbestätigte Missing-/Stale-Requests für einen Maintenance-Member in Master001 an.

    .DESCRIPTION
    Diese zustandsändernde Fachfunktion arbeitet nur mit New-GovernanceMaintenanceUpdatePlan. Sie wiederholt unmittelbar
    vor jedem POST die Guards AssessmentState = Maintenance, MaintenanceEligible, RelationshipState Missing/Stale und
    State Missing_NoRequest/Stale_NoRequest. Eine Duplikat- oder Konfliktablehnung wird niemals als Current bewertet.
    Fehler werden je Item isoliert; sichere weitere Plan-Items werden fortgesetzt. Die Funktion ruft keine Einladung,
    Member-Anmeldung oder Termination auf und ändert keine Konfiguration.

    .PARAMETER MemberPlan
    Genau ein geplanter Member mit Items.

    .PARAMETER MasterTenantId
    Kanonische Tenant-ID von Master001.

    .OUTPUTS
    Das Memberplanobjekt mit RequestCreated, RequestCreationFailed oder Blocked je Update-Item.

    .NOTES
    Verwendet New-GovernanceRequest mit ExpectedVersion und PreserveFailureContext; Legacy-Aufrufer bleiben unverändert.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MemberPlan,

        [Parameter(Mandatory)]
        [string] $MasterTenantId
    )

    Assert-SessionKind -Kind Master -Operation 'Invoke-GovernanceMaintenanceRequestCreation'

    foreach ($item in @($MemberPlan.Items)) {
        if ([string] $item.State -notin @('Missing_NoRequest', 'Stale_NoRequest')) {
            continue
        }

        $assessmentState = [string] $MemberPlan.AssessmentState

        if (
            $assessmentState -ne 'Maintenance' -or
            -not [bool] $MemberPlan.MaintenanceEligible -or
            [string] $item.InitialRelationshipState -notin @('Missing', 'Stale')
        ) {
            $item.State = 'Blocked'
            $item.Action = 'NoUpdate'
            $item.CreationStatus = 'Blocked'
            $item.Reason = 'Die Maintenance-Eignung bestand unmittelbar vor der Request-Erstellung nicht mehr.'
            $item.NextStep = 'Option [4]'
            continue
        }

        if (
            [string] $item.InitialRelationshipState -eq 'Stale' -and
            [int] $item.DuplicateActiveRelationshipCount -ne 1
        ) {
            $item.State = 'DuplicateActiveRelationships'
            $item.Action = 'NoUpdate'
            $item.CreationStatus = 'Blocked'
            $item.Reason = 'Stale verlangt genau eine eindeutige aktive Baseline-Beziehung.'
            continue
        }

        try {
            $requestParameters = @{
                GovernedTenantId       = [string] $MemberPlan.MemberTenantId
                TemplateId             = [string] $item.TemplateId
                ExpectedVersion        = $item.DesiredVersion
                PreserveFailureContext = $true
            }
            $attempt = New-GovernanceRequest @requestParameters
        }
        catch {
            Register-GovernanceOperationError -ErrorRecord $_ -Tenant ([string] $MemberPlan.MemberTenantFqdn)
            $failureParameters = @{
                ErrorRecord      = $_
                ForbiddenMessage = $script:MasterForbiddenMessage
            }
            $failure = Get-GraphFailureMessage @failureParameters
            $failureItemParameters = @{
                Item      = $item
                State     = 'RequestCreationFailed'
                Phase     = 'Request-Erstellung'
                ErrorText = $failure
            }
            $null = Set-GovernanceMaintenanceUpdateItemFailure @failureItemParameters
            $item.CreationStatus = 'Failed'
            continue
        }

        if ([bool] $attempt.Refused) {
            $item.State = 'Blocked'
            $item.Action = 'NoUpdate'
            $item.CreationStatus = 'Refused'
            $item.Reason = 'Graph verweigert den Request wegen einer bestehenden oder anderweitig widersprüchlichen Beziehung.'
            $item.Error = ''
            $item.NextStep = 'Option [4] / Diagnose'
            $item.Diagnostics = [string[]] @(
                @($item.Diagnostics) +
                @(
                    'ActiveRelationshipConflict: ' +
                    (Protect-SensitiveText -Value ([string] $attempt.Message))
                )
            )
            continue
        }

        $request = $attempt.Request
        $requestVersion = Get-SafeProperty -InputObject $request -Name 'Version'
        $requestGoverningTenantId = [string] (
            Get-SafeProperty -InputObject $request -Name 'GoverningTenantId'
        )
        $requestGovernedTenantId = [string] (
            Get-SafeProperty -InputObject $request -Name 'GovernedTenantId'
        )
        $requestPolicyId = [string] (
            Get-SafeProperty -InputObject $request -Name 'PolicyId'
        )
        $requestStatus = [string] (
            Get-SafeProperty -InputObject $request -Name 'Status'
        )

        $item.RequestId = [string] $request.Id
        $item.RequestApiVersion = [string] $attempt.Api
        $item.RequestSnapshotVersion = $requestVersion
        $item.CreationStatus = 'Created'
        $item.FinalPendingRequestIds = [string[]] @([string] $request.Id)
        $item.Requests = [object[]] @(
            @(
                $item.Requests |
                    Where-Object {
                        -not [string]::Equals(
                            [string] $_.Id,
                            [string] $request.Id,
                            [System.StringComparison]::OrdinalIgnoreCase
                        )
                    }
            ) +
            @($request)
        )

        if (
            [string]::IsNullOrWhiteSpace($item.RequestId) -or
            -not [string]::Equals(
                $requestGoverningTenantId,
                $MasterTenantId,
                [System.StringComparison]::OrdinalIgnoreCase
            ) -or
            -not [string]::Equals(
                $requestGovernedTenantId,
                [string] $MemberPlan.MemberTenantId,
                [System.StringComparison]::OrdinalIgnoreCase
            ) -or
            -not [string]::Equals(
                $requestPolicyId,
                [string] $item.TemplateId,
                [System.StringComparison]::OrdinalIgnoreCase
            ) -or
            -not [string]::Equals(
                $requestStatus,
                'pending',
                [System.StringComparison]::OrdinalIgnoreCase
            ) -or
            $null -eq $item.DesiredVersion -or
            $null -eq $requestVersion -or
            -not (Test-VersionEqual -Left $requestVersion -Right $item.DesiredVersion)
        ) {
            $item.State = 'ConflictingPendingRequest'
            $item.Action = 'NoUpdate'
            $item.AcceptanceStatus = 'Blocked'
            $item.Reason = (
                "Der angelegte Request '$($item.RequestId)' besitzt keine konsistente Tenant-, Template-, Status- " +
                "und Desired-Version-Zuordnung."
            )
            $item.NextStep = 'Option [4] / Diagnose'
            continue
        }

        $item.State = 'RequestCreated'
        $item.Action = 'AcceptRequest'
        $item.AcceptanceStatus = 'Pending'
        $item.Reason = "Request '$($item.RequestId)' wurde über $($attempt.Api) angelegt."
        $item.Diagnostics = [string[]] @(
            @($item.Diagnostics) +
            @("RequestCreated: $($item.RequestId)", "RequestApiVersion: $($attempt.Api)")
        )
    }

    return $MemberPlan
}

function Invoke-GovernanceMaintenanceRequestAcceptance {
    <#
    .SYNOPSIS
    Nimmt ausschließlich explizit durch den Update-Plan freigegebene Requests im Member an.

    .DESCRIPTION
    Diese zustandsändernde Fachfunktion arbeitet mit einer Request-ID-Allow-list aus dem Wartungsplan. Sie liest die
    Pending Requests einmalig, wartet nur bei noch nicht sichtbaren neu angelegten IDs nach und validiert Tenant,
    Policy-ID und Snapshot-Version erneut unmittelbar vor der Bestätigung. A/K gelten nur für diesen Member-Batch; S
    stoppt den verbleibenden Acceptance-Verlauf des gesamten Update-Laufs. Unabhängige Pending Requests des Tenants
    werden weder angezeigt noch angenommen.

    .PARAMETER MemberPlan
    Der Update-Plan genau eines Member-Tenants.

    .PARAMETER MemberSession
    Aktive, rollenbereite Member-Sitzung.

    .PARAMETER MasterTenantId
    Kanonische Master-Tenant-ID.

    .PARAMETER TimeoutSeconds
    Propagationszeit für neu angelegte Request-IDs.

    .PARAMETER SuppressConfirmation
    Entspricht explizitem -Confirm:$false; nur Automatisierung setzt den Schalter.

    .OUTPUTS
    PSCustomObject mit MemberPlan und Stopped.

    .NOTES
    Jeder PATCH läuft ausschließlich über Approve-GovernanceRequest und dessen TGA/Scope-Validierung.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MemberPlan,

        [Parameter(Mandatory)]
        [object] $MemberSession,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds,

        [switch] $SuppressConfirmation
    )

    Assert-ActiveSession -Session $MemberSession
    Assert-SessionKind -Kind Member -Operation 'Invoke-GovernanceMaintenanceRequestAcceptance'

    $memberTenantId = [string] $MemberSession.TenantId
    $memberFqdn = [string] $MemberSession.TenantFqdn
    $candidates = @(
        $MemberPlan.Items |
            Where-Object {
                [string] $_.State -in @(
                    'Missing_PendingRequest',
                    'Stale_PendingRequest',
                    'RequestCreated'
                ) -and
                -not [string]::IsNullOrWhiteSpace([string] $_.RequestId)
            }
    )

    if ($candidates.Count -eq 0) {
        return [pscustomobject]@{ MemberPlan = $MemberPlan; Stopped = $false }
    }

    $openById = @{}
    $initialRead = @()

    try {
        $initialReadParameters = @{
            Kind              = 'Member'
            GoverningTenantId = $MasterTenantId
            GovernedTenantId  = $memberTenantId
            PendingOnly       = $true
        }
        $initialRead = @(Get-GovernanceRequest @initialReadParameters)
    }
    catch {
        $failureParameters = @{
            ErrorRecord      = $_
            ForbiddenMessage = $script:RequestAcceptanceForbiddenMessage
        }
        $failure = Get-GraphFailureMessage @failureParameters
        Register-GovernanceOperationError -ErrorRecord $_ -Tenant $memberFqdn

        foreach ($candidate in $candidates) {
            $failureItemParameters = @{
                Item      = $candidate
                State     = 'AcceptanceFailed'
                Phase     = 'Request-Lesung im Member'
                ErrorText = $failure
            }
            $null = Set-GovernanceMaintenanceUpdateItemFailure @failureItemParameters
            $candidate.AcceptanceStatus = 'Failed'
        }

        return [pscustomobject]@{ MemberPlan = $MemberPlan; Stopped = $false }
    }

    foreach ($request in $initialRead) {
        if ($request.Id) {
            $openById[[string] $request.Id] = $request
        }
    }

    $missingVisibleIds = @(
        $candidates |
            Where-Object {
                -not $openById.ContainsKey([string] $_.RequestId)
            } |
            ForEach-Object { [string] $_.RequestId }
    )

    if ($missingVisibleIds.Count -gt 0) {
        $waitParameters = @{
            Description    = 'Die planmäßig freigegebenen Requests sind im Member noch nicht sichtbar (Propagation)'
            TimeoutSeconds = $TimeoutSeconds
            Condition      = {
                $visibleParameters = @{
                    Kind              = 'Member'
                    GoverningTenantId = $MasterTenantId
                    GovernedTenantId  = $memberTenantId
                    PendingOnly       = $true
                }
                $visible = @(Get-GovernanceRequest @visibleParameters)

                foreach ($request in $visible) {
                    if ($request.Id) {
                        $openById[[string] $request.Id] = $request
                    }
                }

                @(
                    $missingVisibleIds |
                        Where-Object { -not $openById.ContainsKey([string] $_) }
                ).Count -eq 0
            }
        }
        $wait = Wait-GovernanceCondition @waitParameters

        if (-not $wait.Met) {
            foreach ($candidate in $candidates) {
                if ($openById.ContainsKey([string] $candidate.RequestId)) {
                    continue
                }

                $propagationError = (
                        "Der freigegebene Request '$($candidate.RequestId)' ist nach $TimeoutSeconds Sekunden " +
                        'im Member noch nicht sichtbar.'
                    )
                $failureItemParameters = @{
                    Item      = $candidate
                    State     = 'AcceptanceFailed'
                    Phase     = 'Request-Propagation'
                    ErrorText = $propagationError
                }
                $null = Set-GovernanceMaintenanceUpdateItemFailure @failureItemParameters
                $candidate.AcceptanceStatus = 'Failed'
            }
        }
    }

    Reset-GovernanceRequestAcceptanceConfirmation
    $stopped = $false
    $position = 0

    for ($index = 0; $index -lt $candidates.Count; $index++) {
        $item = $candidates[$index]
        $requestId = [string] $item.RequestId
        $position++

        if ($stopped) {
            $item.State = 'AcceptanceSkipped'
            $item.AcceptanceDecision = 'Stopped'
            $item.AcceptanceStatus = 'Skipped'
            $item.CreationStatus = [string] $item.CreationStatus
            $item.Reason = 'Die Annahme wurde durch [S] für den verbleibenden Update-Lauf angehalten.'
            continue
        }

        if (-not $openById.ContainsKey($requestId)) {
            continue
        }

        $request = $openById[$requestId]
        $requestMatchParameters = @{
            Request            = @($request)
            TemplateId         = [string] $item.TemplateId
            DesiredVersion     = $item.DesiredVersion
            GoverningTenantId  = $MasterTenantId
            GovernedTenantId   = $memberTenantId
        }
        $requestMatch = Get-GovernanceMaintenanceRequestMatch @requestMatchParameters

        if ([string] $requestMatch.State -ne 'Pending') {
            $item.State = if ([string] $requestMatch.State -eq 'Duplicate') {
                'DuplicatePendingRequests'
            }
            elseif ([string] $requestMatch.State -eq 'Conflicting') {
                'ConflictingPendingRequest'
            }
            else {
                'Blocked'
            }
            $item.AcceptanceStatus = 'Blocked'
            $item.Reason = 'Der freigegebene Request ist unmittelbar vor der Annahme nicht mehr eindeutig gültig.'
            $item.Diagnostics = [string[]] @(@($item.Diagnostics) + @($requestMatch.Diagnostics))
            continue
        }

        $item.RequestSnapshotVersion = $requestMatch.Request.Version
        $snapshotParameters = @{
            Member  = $memberFqdn
            Request = $requestMatch.Request
            Template = $item.Template
            Counter = "Request $position von $($candidates.Count)"
        }

        try {
            Write-RequestSnapshot @snapshotParameters
        }
        catch {
            Register-GovernanceOperationError -ErrorRecord $_ -Tenant $memberFqdn
            $snapshotFailure = Protect-SensitiveText -Value $_.Exception.Message
            $failureItemParameters = @{
                Item      = $item
                State     = 'AcceptanceFailed'
                Phase     = 'Request-Anzeigedaten'
                ErrorText = $snapshotFailure
            }
            $null = Set-GovernanceMaintenanceUpdateItemFailure @failureItemParameters
            $item.AcceptanceDecision = 'Failed'
            $item.AcceptanceStatus = 'Failed'
            continue
        }

        try {
            $approveParameters = @{
                RequestId = $requestId
                Target    = "${memberFqdn}: Template '$($item.TemplateDisplayName)'"
            }

            if ($SuppressConfirmation) {
                $approveParameters.Confirm = $false
            }

            $outcome = Approve-GovernanceRequest @approveParameters
        }
        catch {
            Register-GovernanceOperationError -ErrorRecord $_ -Tenant $memberFqdn
            $contextParameters = @{
                ErrorRecord         = $_
                Operation           = 'Governance-Request-Annahme aus Update-Plan'
                Tenant              = $memberFqdn
                MemberTenantId      = $memberTenantId
                GovernanceRequestId = $requestId
                TemplateId          = [string] $item.TemplateId
                TemplateVersion     = $item.DesiredVersion
                TokenMetadata       = Get-GovernanceTokenMetadata -Session $MemberSession
            }
            Add-GovernanceOperationErrorContext @contextParameters
            $failureParameters = @{
                ErrorRecord      = $_
                ForbiddenMessage = $script:RequestAcceptanceForbiddenMessage
            }
            $failure = Get-GraphFailureMessage @failureParameters
            $failureItemParameters = @{
                Item      = $item
                State     = 'AcceptanceFailed'
                Phase     = 'Request-Annahme'
                ErrorText = $failure
            }
            $null = Set-GovernanceMaintenanceUpdateItemFailure @failureItemParameters
            $item.AcceptanceDecision = 'Failed'
            $item.AcceptanceStatus = 'Failed'
            continue
        }

        if ($outcome -eq 'Accepted') {
            $item.AcceptanceDecision = 'Accepted'
            $item.AcceptanceStatus = 'Accepted'
            $item.State = 'Accepted_Unverified'
            $item.Action = 'VerifyRelationship'
            $item.VerificationStatus = 'Pending'
            $item.FinalPendingRequestIds = [string[]] @()
            $item.Reason = "Der Request '$requestId' wurde im Member angenommen und wartet auf Master-Verifikation."
            continue
        }

        $item.AcceptanceStatus = 'Skipped'
        $item.FinalPendingRequestIds = [string[]] @($requestId)

        if ($outcome -eq 'Stopped') {
            $stopped = $true
            $item.State = 'AcceptanceSkipped'
            $item.AcceptanceDecision = 'Stopped'
            $item.Reason = 'Die Annahme wurde mit [S] angehalten; Request und restliche Items bleiben offen.'
        }
        else {
            $item.State = 'AcceptanceSkipped'
            $item.AcceptanceDecision = 'Declined'
            $item.Reason = 'Die Annahme wurde nicht bestätigt; der Request bleibt offen.'
        }
    }

    $MemberPlan.AuthenticationIdentity = [pscustomobject]@{
        Account    = [string] $MemberSession.Account
        RoleName   = [string] $MemberSession.RoleName
        TenantId   = [string] $MemberSession.TenantId
        Delegated  = [bool] $MemberSession.RoleDelegated
    }

    return [pscustomobject]@{
        MemberPlan = $MemberPlan
        Stopped    = $stopped
    }
}

function Confirm-GovernanceMaintenanceUpdate {
    <#
    .SYNOPSIS
    Verifiziert alle angenommenen Update-Items eines Members gebündelt in Master001.

    .DESCRIPTION
    Diese lesende Verifikationsfunktion liest pro Backoff-Runde genau einmal die Beziehungen des Members. Missing wird
    nur bei genau einer aktiven Desired-Version-Beziehung verifiziert. Bei Stale muss entweder dieselbe Baseline-ID die
    neue Version tragen oder die alte ID nicht mehr aktiv sein und genau eine neue Zielbeziehung existieren. Mehrfach
    aktive Zielbeziehungen bleiben DuplicateActiveRelationships und werden nie als Erfolg gewertet.

    .PARAMETER MemberPlan
    Member-Updateplan mit Accepted_Unverified-Items und Baseline-Beziehungen.

    .PARAMETER MasterTenantId
    Kanonische Tenant-ID von Master001.

    .PARAMETER TimeoutSeconds
    Maximale Propagationszeit.

    .OUTPUTS
    Das Memberplanobjekt mit Accepted_Verified, Accepted_Unverified, VerificationFailed oder
    DuplicateActiveRelationships je Item.

    .NOTES
    Kein Request wird erneut gesendet; die Funktion verändert keinen Tenant-Zustand.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MemberPlan,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-SessionKind -Kind Master -Operation 'Confirm-GovernanceMaintenanceUpdate'

    $items = @(
        $MemberPlan.Items |
            Where-Object { [string] $_.State -eq 'Accepted_Unverified' }
    )

    if ($items.Count -eq 0) {
        return $MemberPlan
    }

    $relationshipRead = @()
    $waitParameters = @{
        Description    = 'Die aktualisierten Beziehungen sind im Master noch nicht eindeutig aktiv (Propagation)'
        TimeoutSeconds = $TimeoutSeconds
        Condition      = {
            $relationshipParameters = @{
                GovernedTenantId  = [string] $MemberPlan.MemberTenantId
                GoverningTenantId = $MasterTenantId
            }
            $relationshipRead = @(Get-GovernanceRelationship @relationshipParameters)
            $allTerminal = $true

            foreach ($item in $items) {
                if ([string] $item.State -ne 'Accepted_Unverified') {
                    continue
                }

                $matchingActive = @(
                    $relationshipRead |
                        Where-Object {
                            (Test-ManagedRelationship -Relationship $_) -and
                            [string]::Equals(
                                [string] ((Get-RelationshipPolicy -Relationship $_).PolicyId),
                                [string] $item.TemplateId,
                                [System.StringComparison]::OrdinalIgnoreCase
                            )
                        }
                )
                $desired = @(
                    $matchingActive |
                        Where-Object {
                            $versionParameters = @{
                                Left  = (Get-RelationshipPolicy -Relationship $_).Version
                                Right = $item.DesiredVersion
                            }
                            Test-VersionEqual @versionParameters
                        }
                )
                $item.FinalRelationshipIds = [string[]] @(
                    $matchingActive |
                        ForEach-Object { [string] $_.id }
                )
                $item.FinalRelationships = [object[]] @($matchingActive)
                $item.FinalRelationshipVersions = [object[]] @(
                    $matchingActive |
                        ForEach-Object { (Get-RelationshipPolicy -Relationship $_).Version }
                )
                $item.DuplicateActiveRelationshipCount = [Math]::Max(
                    0,
                    $matchingActive.Count - 1
                )

                if ($matchingActive.Count -gt 1) {
                    $item.State = 'DuplicateActiveRelationships'
                    $item.Action = 'NoUpdate'
                    $item.VerificationStatus = 'Failed'
                    $item.Reason = (
                        "Nach der Annahme bestehen $($matchingActive.Count) aktive Beziehungen für " +
                        "Template '$($item.TemplateId)'."
                    )
                    continue
                }

                $verified = $false

                if ($desired.Count -eq 1 -and $matchingActive.Count -eq 1) {
                    $desiredId = [string] $desired[0].id

                    if ([string] $item.InitialRelationshipState -eq 'Missing') {
                        $verified = @($item.InitialRelationshipIds).Count -eq 0
                    }
                    elseif ([string] $item.InitialRelationshipState -eq 'Stale') {
                        $baselineIds = [string[]] @($item.InitialRelationshipIds)
                        $verified = (
                            $baselineIds.Count -eq 1 -and
                            (
                                [string]::Equals(
                                    $desiredId,
                                    $baselineIds[0],
                                    [System.StringComparison]::OrdinalIgnoreCase
                                ) -or
                                -not @(
                                    $matchingActive |
                                        Where-Object {
                                            [string]::Equals(
                                                [string] $_.id,
                                                $baselineIds[0],
                                                [System.StringComparison]::OrdinalIgnoreCase
                                            )
                                        }
                                )
                            )
                        )
                    }
                }

                if ($verified) {
                    $item.State = 'Accepted_Verified'
                    $item.Action = 'Complete'
                    $item.VerificationStatus = 'Verified'
                    $item.Reason = (
                        "Die Zielbeziehung '$($desired[0].id)' ist aktiv mit Version " +
                        "'$($item.DesiredVersion)'."
                    )
                }
                else {
                    $allTerminal = $false
                }
            }

            return $allTerminal
        }
    }
    $wait = Wait-GovernanceCondition @waitParameters

    if (-not $wait.Met) {
        foreach ($item in $items) {
            if ([string] $item.State -ne 'Accepted_Unverified') {
                continue
            }

            $item.VerificationStatus = 'Unverified'
            $item.State = 'Accepted_Unverified'
            $item.Action = 'ReviewVerification'
            $item.Reason = (
                "Der angenommene Request '$($item.RequestId)' wurde nach $TimeoutSeconds Sekunden nicht eindeutig " +
                "als aktive Beziehung mit Version '$($item.DesiredVersion)' verifiziert."
            )
        }
    }

    return $MemberPlan
}

function Get-GovernanceMaintenanceUpdateOverview {
    <#
    .SYNOPSIS
    Aggregiert den finalen Update-Vertrag getrennt nach Member- und Itemzustand.

    .DESCRIPTION
    Diese rein lokale Funktion liest ausschließlich die strukturierten Member- und Item-Ergebnisse von
    Invoke-GovernanceMaintenanceUpdate. Sie zählt Status, Requests, Verifikationen, Blockierungen, Duplikate und
    akzeptierte/nicht verifizierte Arbeit ohne erneute Graph-Abfrage. Zusätzlich liefert sie je blockiertem Element
    Identität, Template, strukturierten Grund, Diagnose und Empfehlung sowie je ausgeführtem Element die Baseline- und
    Endbeziehungsevidenz mit TransitionType. Originalobjekte und bestehende Eigenschaften werden nicht verändert.

    .PARAMETER Result
    Finale Member-Updateergebnisse oder noch unverändert geplante Memberobjekte.

    .OUTPUTS
    PSCustomObject mit Gesamtzählern, Memberzeilen, Statuslisten, BlockedItemDetails und Transitions.

    .NOTES
    RequestsStillPending zählt Pending-/Skipped-Arbeit; AcceptedUnverified wird separat ausgewiesen. BlockedMembers
    zählt Member mit finalem Status Blocked, BlockedItems alle blockierten Elemente aller Member. ExcludedItems und
    IgnoredOtherGroup zählen ausgeschlossene OtherGroup-Elemente getrennt; sie sind weder blockiert noch fehlerhaft.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $memberRows = [System.Collections.Generic.List[object]]::new()
    $items = [System.Collections.Generic.List[object]]::new()
    $totals = [ordered]@{
        UpdatesRequired          = 0
        PendingRequestsFound     = 0
        RequestsCreated          = 0
        RequestCreationFailed    = 0
        RequestsAccepted         = 0
        RequestsSkipped          = 0
        RequestAcceptanceFailed  = 0
        RelationshipsVerified    = 0
        RelationshipVerificationFailed = 0
        RequestsStillPending     = 0
        AcceptedUnverified       = 0
        BlockedItems             = 0
        ExcludedItems            = 0
        IgnoredOtherGroup        = 0
    }
    $statusCounts = @{
        Updated           = 0
        Current           = 0
        PendingApproval   = 0
        PartiallyUpdated  = 0
        Skipped           = 0
        Blocked           = 0
        Failed            = 0
    }

    foreach ($member in @($Result | Where-Object { $null -ne $_ })) {
        $memberItems = @(Get-SafeArray -InputObject $member -Name 'Items')

        foreach ($item in $memberItems) {
            $items.Add($item)
        }

        foreach ($field in @($totals.Keys)) {
            $totals[$field] += [int] (
                Get-SafeProperty -InputObject $member -Name $field -Default 0
            )
        }

        $status = [string] (Get-SafeProperty -InputObject $member -Name 'Status')

        if ($statusCounts.ContainsKey($status)) {
            $statusCounts[$status]++
        }

        $memberRows.Add([pscustomobject]@{
                MemberName       = Get-SafeProperty -InputObject $member -Name 'MemberName'
                MemberTenantFqdn = [string] (Get-SafeProperty -InputObject $member -Name 'MemberTenantFqdn')
                MemberTenantId   = [string] (Get-SafeProperty -InputObject $member -Name 'MemberTenantId')
                Status           = $status
                UpdatesRequired  = [int] (Get-SafeProperty -InputObject $member -Name 'UpdatesRequired' -Default 0)
                RequestsStillPending = [int] (Get-SafeProperty -InputObject $member -Name 'RequestsStillPending' -Default 0)
                RelationshipsVerified = [int] (Get-SafeProperty -InputObject $member -Name 'RelationshipsVerified' -Default 0)
                BlockedItems     = [int] (Get-SafeProperty -InputObject $member -Name 'BlockedItems' -Default 0)
                ExcludedItems    = [int] (Get-SafeProperty -InputObject $member -Name 'ExcludedItems' -Default 0)
                Error            = [string] (Get-SafeProperty -InputObject $member -Name 'Error')
            })
    }

    $blockedItemDetails = [System.Collections.Generic.List[object]]::new()
    $transitions = [System.Collections.Generic.List[object]]::new()

    foreach ($resultItem in $items) {
        $presentation = Get-GovernanceMaintenanceUpdateItemPresentation -Item $resultItem

        if ($presentation.Blocked) {
            $blockedItemDetails.Add([pscustomobject]@{
                    MemberName          = Get-SafeProperty -InputObject $resultItem -Name 'MemberName'
                    MemberTenantFqdn    = [string] (Get-SafeProperty -InputObject $resultItem -Name 'MemberTenantFqdn')
                    MemberTenantId      = [string] (Get-SafeProperty -InputObject $resultItem -Name 'MemberTenantId')
                    UpdateItemId        = [string] (Get-SafeProperty -InputObject $resultItem -Name 'UpdateItemId')
                    TemplateId          = [string] (Get-SafeProperty -InputObject $resultItem -Name 'TemplateId')
                    TemplateDisplayName = [string] (Get-SafeProperty -InputObject $resultItem -Name 'TemplateDisplayName')
                    State               = [string] (Get-SafeProperty -InputObject $resultItem -Name 'State')
                    StateText           = [string] $presentation.StateText
                    InitialRequestState = [string] (
                        Get-SafeProperty -InputObject $resultItem -Name 'InitialRequestState'
                    )
                    RequestState        = [string] (Get-SafeProperty -InputObject $resultItem -Name 'RequestState')
                    Reason              = [string] $presentation.BlockReason
                    Diagnostics         = [string[]] @(Get-SafeArray -InputObject $resultItem -Name 'Diagnostics')
                    Recommendation      = [string] $presentation.Recommendation
                })
        }

        $transitionType = [string] (Get-SafeProperty -InputObject $resultItem -Name 'TransitionType' -Default '')

        if (
            [string]::IsNullOrWhiteSpace($transitionType) -and
            (Test-GovernanceMaintenanceUpdateItemExecuted -Item $resultItem)
        ) {
            $transitionType = Get-GovernanceMaintenanceTransitionType -Item $resultItem
        }

        if (-not [string]::IsNullOrWhiteSpace($transitionType)) {
            $initialVersionValue = Get-SafeProperty -InputObject $resultItem -Name 'InitialRelationshipVersions'
            $finalVersionValue = Get-SafeProperty -InputObject $resultItem -Name 'FinalRelationshipVersions'
            $initialVersionList = [object[]] @()
            $finalVersionList = [object[]] @()

            if ($null -ne $initialVersionValue) {
                $initialVersionList = [object[]] @($initialVersionValue)
            }

            if ($null -ne $finalVersionValue) {
                $finalVersionList = [object[]] @($finalVersionValue)
            }

            $transitions.Add([pscustomobject]@{
                    MemberName                  = Get-SafeProperty -InputObject $resultItem -Name 'MemberName'
                    MemberTenantFqdn            = [string] (Get-SafeProperty -InputObject $resultItem -Name 'MemberTenantFqdn')
                    MemberTenantId              = [string] (Get-SafeProperty -InputObject $resultItem -Name 'MemberTenantId')
                    UpdateItemId                = [string] (Get-SafeProperty -InputObject $resultItem -Name 'UpdateItemId')
                    TemplateId                  = [string] (Get-SafeProperty -InputObject $resultItem -Name 'TemplateId')
                    TemplateDisplayName         = [string] (
                        Get-SafeProperty -InputObject $resultItem -Name 'TemplateDisplayName'
                    )
                    InitialRelationshipState    = [string] (
                        Get-SafeProperty -InputObject $resultItem -Name 'InitialRelationshipState'
                    )
                    DesiredVersion              = Get-SafeProperty -InputObject $resultItem -Name 'DesiredVersion'
                    InitialRelationshipIds      = [object[]] @(
                        Get-SafeArray -InputObject $resultItem -Name 'InitialRelationshipIds'
                    )
                    InitialRelationshipVersions = $initialVersionList
                    FinalRelationshipIds        = [object[]] @(
                        Get-SafeArray -InputObject $resultItem -Name 'FinalRelationshipIds'
                    )
                    FinalRelationshipVersions   = $finalVersionList
                    TransitionType              = $transitionType
                })
        }
    }

    return [pscustomobject]@{
        ProcessedMembers                  = $memberRows.Count
        UpdatedMembers                    = [int] $statusCounts.Updated
        CurrentMembers                    = [int] $statusCounts.Current
        PartiallyUpdatedMembers           = [int] $statusCounts.PartiallyUpdated
        PendingApprovalMembers            = [int] $statusCounts.PendingApproval
        SkippedMembers                    = [int] $statusCounts.Skipped
        BlockedMembers                    = [int] $statusCounts.Blocked
        FailedMembers                     = [int] $statusCounts.Failed
        UpdatesRequired                   = [int] $totals.UpdatesRequired
        PendingRequestsFound              = [int] $totals.PendingRequestsFound
        RequestsCreated                   = [int] $totals.RequestsCreated
        RequestCreationFailed             = [int] $totals.RequestCreationFailed
        RequestsAccepted                  = [int] $totals.RequestsAccepted
        RequestsSkipped                   = [int] $totals.RequestsSkipped
        RequestAcceptanceFailed           = [int] $totals.RequestAcceptanceFailed
        RelationshipsVerified             = [int] $totals.RelationshipsVerified
        RelationshipVerificationFailed    = [int] $totals.RelationshipVerificationFailed
        RequestsStillPending              = [int] $totals.RequestsStillPending
        AcceptedUnverified                = [int] $totals.AcceptedUnverified
        BlockedItems                      = [int] $totals.BlockedItems
        ExcludedItems                     = [int] $totals.ExcludedItems
        IgnoredOtherGroup                 = [int] $totals.IgnoredOtherGroup
        MemberRows                        = $memberRows.ToArray()
        Items                             = $items.ToArray()
        BlockedItemDetails                = $blockedItemDetails.ToArray()
        Transitions                       = $transitions.ToArray()
    }
}

function Complete-GovernanceMaintenanceUpdateMember {
    <#
    .SYNOPSIS
    Finalisiert einen Member-Updateplan mit stabilen Zählern, Status und Laufzeit.

    .DESCRIPTION
    Diese lokale Abschlussfunktion leitet aus den additiven Itemzuständen ausschließlich den Memberstatus und die
    bestehenden Update-Zähler ab. Pending, skipped, unverified und technisch fehlgeschlagen bleiben getrennt.
    Ausgeschlossene OtherGroup-Items zählen als ExcludedItems und IgnoredOtherGroup, gelten wie Current und CleanupOnly
    als keine Änderung und machen den Member nie blockiert. Danach
    aktualisiert sie je Item die additiven Felder Blocked und BlockReason aus dem finalen Zustand und leitet
    TransitionType ausschließlich aus bereits erfasster Baseline- und Endevidenz ab. Sie ruft keinen Graph-Endpunkt auf
    und verändert keine Rohobjekte der Assessments.

    .PARAMETER MemberPlan
    Der Memberplan nach Creation, Acceptance und Verification.

    .PARAMETER StartedAt
    Startzeitpunkt des gesamten Memberverlaufs.

    .PARAMETER StopReason
    Optionaler Operator- oder Graph-Abbruchgrund.

    .OUTPUTS
    Das finalisierte Memberplanobjekt.

    .NOTES
    Legacy-Felder direkter Request-Skripte werden nicht verändert oder entfernt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MemberPlan,

        [DateTime] $StartedAt = [DateTime]::UtcNow,

        [string] $StopReason = ''
    )

    $items = @($MemberPlan.Items)
    $created = @($items | Where-Object { [string] $_.CreationStatus -eq 'Created' }).Count
    $creationFailed = @($items | Where-Object { [string] $_.State -eq 'RequestCreationFailed' }).Count
    $accepted = @($items | Where-Object { [string] $_.AcceptanceStatus -eq 'Accepted' }).Count
    $skipped = @($items | Where-Object { [string] $_.AcceptanceStatus -eq 'Skipped' }).Count
    $acceptanceFailed = @($items | Where-Object { [string] $_.State -eq 'AcceptanceFailed' }).Count
    $verified = @($items | Where-Object { [string] $_.State -eq 'Accepted_Verified' }).Count
    $verificationFailed = @(
        $items |
            Where-Object {
                [string] $_.State -in @(
                    'VerificationFailed',
                    'Accepted_Unverified',
                    'DuplicateActiveRelationships'
                ) -and
                [string] $_.AcceptanceStatus -eq 'Accepted'
            }
    ).Count
    $pending = @(
        $items |
            Where-Object {
                [string] $_.State -in @(
                    'Missing_PendingRequest',
                    'Stale_PendingRequest',
                    'RequestCreated',
                    'AcceptanceSkipped',
                    'AcceptanceFailed'
                )
            }
    ).Count
    $blocked = @(
        $items |
            Where-Object {
                [string] $_.State -in @(
                    'Blocked',
                    'DataUnavailable',
                    'ConflictingPendingRequest',
                    'DuplicatePendingRequests',
                    'DuplicateActiveRelationships'
                )
            }
    ).Count
    $acceptedUnverified = @($items | Where-Object { [string] $_.State -eq 'Accepted_Unverified' }).Count
    $currentOnly = @(
        $items |
            Where-Object {
                [string] $_.State -eq 'Current'
            }
    ).Count
    $cleanupOnly = @(
        $items |
            Where-Object {
                [string] $_.State -eq 'CleanupOnly'
            }
    ).Count
    $excluded = @(
        $items |
            Where-Object {
                [string] $_.State -in $script:MaintenanceExcludedStates
            }
    ).Count
    $ignoredOtherGroup = @(
        $items |
            Where-Object {
                [string] $_.State -in $script:MaintenanceExcludedStates -and
                [string] $_.InitialRelationshipState -eq 'OtherGroup'
            }
    ).Count
    $configurationResolved = [bool] (
        Get-SafeProperty -InputObject $MemberPlan.Configuration -Name 'ConfigurationResolved' -Default $true
    )
    $actionable = @(
        $items |
            Where-Object {
                [string] $_.State -in @(
                    'Missing_NoRequest',
                    'Missing_PendingRequest',
                    'Stale_NoRequest',
                    'Stale_PendingRequest',
                    'RequestCreated',
                    'Accepted_Unverified'
                )
            }
    ).Count
    $hasTechnicalFailure = $creationFailed -gt 0 -or $acceptanceFailed -gt 0 -or $verificationFailed -gt 0
    $configurationBlocked = (
        -not $configurationResolved -and
        [string]::IsNullOrWhiteSpace([string] $MemberPlan.AssessmentState)
    )
    $status = if (
        $MemberPlan.AssessmentState -eq 'Failed' -or
        (
            -not [string]::IsNullOrWhiteSpace([string] $MemberPlan.Error) -and
            -not $configurationBlocked
        )
    ) {
        'Failed'
    }
    elseif ($hasTechnicalFailure -and $verified -gt 0) {
        'PartiallyUpdated'
    }
    elseif ($hasTechnicalFailure) {
        'Failed'
    }
    elseif ($blocked -gt 0 -and $verified -eq 0 -and $pending -eq 0) {
        'Blocked'
    }
    elseif ($verified -gt 0 -and ($pending -gt 0 -or $blocked -gt 0 -or $skipped -gt 0)) {
        'PartiallyUpdated'
    }
    elseif ($pending -gt 0 -or $skipped -gt 0) {
        if ($skipped -eq $pending -and $accepted -eq 0 -and $verified -eq 0) {
            'Skipped'
        }
        else {
            'PendingApproval'
        }
    }
    elseif ($verified -gt 0 -and $verified -ge [int] $MemberPlan.UpdatesRequired) {
        'Updated'
    }
    elseif (
        ($currentOnly + $cleanupOnly + $excluded) -gt 0 -and
        $actionable -eq 0 -and
        $blocked -eq 0 -and
        $verified -eq 0
    ) {
        'Current'
    }
    elseif ($items.Count -eq 0 -and $blocked -eq 0) {
        'Current'
    }
    else {
        'Blocked'
    }
    $completedAt = [DateTime]::UtcNow
    $MemberPlan.Status = $status
    $MemberPlan.RequestsCreated = $created
    $MemberPlan.RequestCreationFailed = $creationFailed
    $MemberPlan.RequestsAccepted = $accepted
    $MemberPlan.RequestsSkipped = $skipped
    $MemberPlan.RequestAcceptanceFailed = $acceptanceFailed
    $MemberPlan.RelationshipsVerified = $verified
    $MemberPlan.RelationshipVerificationFailed = $verificationFailed
    $MemberPlan.RequestsStillPending = $pending
    $MemberPlan.AcceptedUnverified = $acceptedUnverified
    $MemberPlan.BlockedItems = $blocked

    foreach ($exclusionCounter in @(
            @{ Name = 'ExcludedItems'; Value = $excluded }
            @{ Name = 'IgnoredOtherGroup'; Value = $ignoredOtherGroup }
        )) {
        if ($null -eq $MemberPlan.PSObject.Properties[$exclusionCounter.Name]) {
            $exclusionMemberParameters = @{
                InputObject = $MemberPlan
                MemberType  = 'NoteProperty'
                Name        = $exclusionCounter.Name
                Value       = [int] $exclusionCounter.Value
            }
            Add-Member @exclusionMemberParameters
        }
        else {
            $MemberPlan.($exclusionCounter.Name) = [int] $exclusionCounter.Value
        }
    }

    $MemberPlan.StartedAt = $StartedAt
    $MemberPlan.CompletedAt = $completedAt
    $MemberPlan.Duration = $completedAt - $StartedAt

    foreach ($completedItem in $items) {
        Set-GovernanceMaintenanceUpdateItemTrace -Item $completedItem
    }

    if (-not [string]::IsNullOrWhiteSpace($StopReason)) {
        $MemberPlan.Diagnostics = [string[]] @(@($MemberPlan.Diagnostics) + @($StopReason))
    }

    return $MemberPlan
}

function Get-GovernanceDeploymentTemplateState {
    <#
    .SYNOPSIS
    Liest den aktuellen Zustand genau eines ausgewählten Templates frisch aus dem vollständigen Master-Inventar.

    .DESCRIPTION
    Diese rein lesende Funktion gehört ausschließlich zur kontrollierten Template-Bereitstellung der sichtbaren Option [2].
    Sie liest das vollständige Master-Template-Inventar genau einmal über die bestehende Inventarfunktion und prüft die
    exakte Template-ID, die aktuelle Version, die Zuweisungsverfügbarkeit, die Leerheit und die Klassifikation. Ein
    Systemtemplate, ein fehlerhaftes oder unbekanntes Template sowie eine widersprüchliche oder doppelte Identität werden
    abgelehnt. Die Funktion ruft Microsoft Graph ausschließlich lesend über die bestehende Inventarfunktion auf, verändert
    keinen Zustand und gibt keine Rohobjekte aus.

    .PARAMETER TemplateId
    Die exakte PolicyTemplateId des in Task 4 ausgewählten Templates.

    .PARAMETER ExpectedVersion
    Die zum Zeitpunkt der Auswahl gesehene Version. Weicht die aktuelle Version ab, wird die Bereitstellung blockiert.

    .PARAMETER TemplateInventory
    Optional ein bereits vollständig gelesenes Inventar aus Get-GovernanceTemplateInventory. Fehlt es, wird das Inventar
    genau einmal gelesen.

    .OUTPUTS
    PSCustomObject mit TemplateId, DisplayName, Version, TemplateManagementState, RoleCount, ApplicationCount,
    AssignmentDataAvailable, TemplateEmpty, TemplateExists, VersionChanged, Valid, BlockingReasons und Template.

    .NOTES
    Die Klassifikation und die Namenskonvention bleiben unverändert. Es wird nie eine Version stillschweigend ersetzt.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $TemplateId,

        [AllowNull()]
        [object] $ExpectedVersion = $null,

        [AllowNull()]
        [object] $TemplateInventory = $null
    )

    $blockingReasons = [System.Collections.Generic.List[string]]::new()
    $inventory = if ($null -ne $TemplateInventory) {
        $TemplateInventory
    }
    else {
        Get-GovernanceTemplateInventory
    }
    $inventoryComplete = [bool] (
        Get-SafeProperty -InputObject $inventory -Name 'TemplateInventoryComplete' -Default $false
    )
    $templateById = Get-SafeProperty -InputObject $inventory -Name 'TemplateById'
    $template = $null

    if ([string]::IsNullOrWhiteSpace($TemplateId)) {
        $blockingReasons.Add('TemplateIdMissing: Es wurde keine Template-ID ausgewählt.')
    }
    elseif ($TemplateId -notmatch $script:SafeIdPattern) {
        $blockingReasons.Add("TemplateIdInvalid: Die Template-ID '$TemplateId' entspricht nicht dem zulässigen Identitätsformat.")
    }

    if (-not $inventoryComplete) {
        $blockingReasons.Add(
            'TemplateInventoryIncomplete: Das Master-Template-Inventar ist unvollständig; eine sichere Bereitstellung ist nicht möglich.'
        )
    }

    # ContainsKey statt Contains: Dictionary<string,object> bietet Contains nur über ICollection<KeyValuePair>.
    if (
        $null -ne $templateById -and
        $templateById -is [System.Collections.IDictionary] -and
        -not [string]::IsNullOrWhiteSpace($TemplateId) -and
        $templateById.ContainsKey($TemplateId)
    ) {
        $template = $templateById[$TemplateId]
    }
    elseif (-not [string]::IsNullOrWhiteSpace($TemplateId) -and $inventoryComplete) {
        $blockingReasons.Add("TemplateMissing: Die Template-ID '$TemplateId' ist im Master nicht vorhanden.")
    }

    $displayName = ''
    $version = $null
    $state = ''
    $roleCount = 0
    $applicationCount = 0
    $assignmentAvailable = $false
    $templateEmpty = $false

    if ($null -ne $template) {
        $displayName = [string] (Get-SafeProperty -InputObject $template -Name 'DisplayName')
        $version = ConvertTo-TemplateVersionNumber -Value (Get-SafeProperty -InputObject $template -Name 'Version')
        $state = [string] (Get-SafeProperty -InputObject $template -Name 'TemplateManagementState')
        $roleCount = [int] (Get-SafeProperty -InputObject $template -Name 'RoleCount' -Default 0)
        $applicationCount = [int] (Get-SafeProperty -InputObject $template -Name 'ApplicationCount' -Default 0)
        $roleAvailable = [bool] (Get-SafeProperty -InputObject $template -Name 'RoleAssignmentsAvailable' -Default $false)
        $applicationAvailable = [bool] (
            Get-SafeProperty -InputObject $template -Name 'ApplicationAssignmentsAvailable' -Default $false
        )
        $assignmentAvailable = $roleAvailable -and $applicationAvailable
        $templateEmpty = $roleCount -eq 0 -and $applicationCount -eq 0

        if ($state -ne 'UntrackedTemplate') {
            $blockingReasons.Add(
                "TemplateNotDeployable: Der Template-Zustand '$state' ist für die kontrollierte Bereitstellung nicht zulässig."
            )
        }

        if ($null -eq $version) {
            $blockingReasons.Add('TemplateVersionUnavailable: Die aktuelle Version des Templates ist nicht lesbar.')
        }

        if (-not $assignmentAvailable) {
            $blockingReasons.Add(
                'AssignmentDataUnavailable: Rollen- oder Anwendungszuweisungen des Templates sind nicht verfügbar.'
            )
        }

        if ($templateEmpty) {
            $blockingReasons.Add('TemplateEmpty: Das Template besitzt weder Rollen- noch Anwendungszuweisungen.')
        }
    }

    $versionChanged = (
        $null -ne $ExpectedVersion -and
        $null -ne $version -and
        -not (Test-VersionEqual -Left $version -Right $ExpectedVersion)
    )

    if ($versionChanged) {
        $blockingReasons.Add(
            "TemplateVersionChanged: Die aktuelle Version '$version' weicht von der ausgewählten Version '$ExpectedVersion' ab; eine neue Auswahl ist erforderlich."
        )
    }

    return [pscustomobject]@{
        TemplateId              = $TemplateId
        DisplayName             = $displayName
        Version                 = $version
        TemplateManagementState = $state
        RoleCount               = $roleCount
        ApplicationCount        = $applicationCount
        AssignmentDataAvailable = $assignmentAvailable
        TemplateEmpty           = $templateEmpty
        TemplateExists          = $null -ne $template
        VersionChanged          = $versionChanged
        Valid                   = $blockingReasons.Count -eq 0
        BlockingReasons         = [string[]] $blockingReasons.ToArray()
        Template                = $template
    }
}

function New-GovernanceDeploymentPlan {
    <#
    .SYNOPSIS
    Erzeugt den rein lesenden Bereitstellungsplan für genau ein Template und die ausdrücklich ausgewählten Member.

    .DESCRIPTION
    Diese Planungsfunktion gehört ausschließlich zur kontrollierten Template-Bereitstellung der sichtbaren Option [2]. Sie
    bewertet je ausgewähltem Member genau das ausgewählte Template und verwendet dafür dieselben Bausteine wie Option [4]
    und [5] (Beziehungsprüfung, Request-Zustand, Versionsvergleich); dadurch entsteht kein zweiter Request-Lebenszyklus
    und keine zweite Klassifikation. Der Plan ist auf die ausdrücklich ausgewählten TargetMemberTenantIds begrenzt: neu
    konfigurierte Member werden nie ergänzt, und kein Member einer anderen Tenant-Gruppe wird aufgenommen. Je Member wird
    genau das ausgewählte Template bewertet; alle übrigen Template-Bewertungen werden verworfen. Die Funktion ruft
    Microsoft Graph ausschließlich lesend auf, legt keinen Request an, nimmt keinen Request an und verändert keine
    Beziehung.

    .PARAMETER MasterSession
    Aktive Master001-Sitzung.

    .PARAMETER GoverningTenantFqdn
    Primärer FQDN des Masters.

    .PARAMETER ConfigurationPath
    Pfad zur governanceRelationships.json.

    .PARAMETER Target
    Der Zielauswahlvertrag aus New-GovernanceTemplateDeploymentTarget.

    .PARAMETER TemplateState
    Ergebnis aus Get-GovernanceDeploymentTemplateState für das ausgewählte Template.

    .PARAMETER RelationshipInventory
    Frisch gelesener, vollständiger Master-Beziehungsbestand. Der Sitzungszwischenspeicher der Zielauswahl wird hier
    bewusst nicht verwendet.

    .PARAMETER RelationshipInventoryComplete
    Kennzeichnet, ob der Beziehungsbestand vollständig paginiert gelesen wurde. Bei $false wird die Bereitstellung
    blockiert, statt aus unvollständigen Daten eine Missing-Beziehung abzuleiten.

    .OUTPUTS
    PSCustomObject mit TemplateId, TemplateVersion, TemplateDisplayName, TemplateManagementState, Template,
    DeploymentScope, SelectedTenantGroup, TargetMemberTenantIds, MemberPlan, PerMemberResults, Zählern,
    BlockingReasons und Diagnostics. Template ist der frisch geprüfte Inventareintrag und dient ausschließlich der
    Darstellung des Template-Inhalts im Plan.

    .NOTES
    Der Plan enthält keine Schreiblogik. Die Ausführung prüft jeden Member unmittelbar vor der Mutation erneut.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [string] $ConfigurationPath,

        [Parameter(Mandatory)]
        [object] $Target,

        [Parameter(Mandatory)]
        [object] $TemplateState,

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $RelationshipInventory = @(),

        [switch] $RelationshipInventoryComplete
    )

    # Die Planung läuft bewusst innerhalb der übergebenen Master-Sitzung; der Aufrufer muss keine Sitzung aktivieren.
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $templateId = [string] (Get-SafeProperty -InputObject $Target -Name 'TemplateId')
    $templateVersion = Get-SafeProperty -InputObject $Target -Name 'TemplateVersion'
    $deploymentScope = [string] (Get-SafeProperty -InputObject $Target -Name 'DeploymentScope')
    $selectedTenantGroup = [string] (Get-SafeProperty -InputObject $Target -Name 'SelectedTenantGroup')
    $targetTenantIds = @(
        Get-SafeArray -InputObject $Target -Name 'TargetMemberTenantIds' |
            Where-Object { -not [string]::IsNullOrWhiteSpace([string] $_) } |
            ForEach-Object { ([string] $_).Trim() } |
            Select-Object -Unique
    )
    $blockingReasons = [System.Collections.Generic.List[string]]::new()
    $diagnostics = [System.Collections.Generic.List[string]]::new()

    if (-not [bool] (Get-SafeProperty -InputObject $TemplateState -Name 'Valid' -Default $false)) {
        foreach ($templateReason in @(Get-SafeArray -InputObject $TemplateState -Name 'BlockingReasons')) {
            $blockingReasons.Add([string] $templateReason)
        }
    }

    if (-not $RelationshipInventoryComplete) {
        $blockingReasons.Add(
            'RelationshipInventoryIncomplete: Der Master-Beziehungsbestand ist unvollständig; es wird kein Request angelegt.'
        )
    }

    if ($targetTenantIds.Count -eq 0) {
        $blockingReasons.Add('TargetScopeEmpty: Es wurde kein bereitstellungsfähiger Member ausgewählt.')
    }

    # Die geladenen Member-Metadaten sind die einzige Identitätsquelle; es wird kein Member ergänzt.
    $configuredParameters = @{
        ConfigurationPath   = $ConfigurationPath
        GoverningTenantFqdn = $GoverningTenantFqdn
    }
    $configuredMembers = @(Get-GovernanceMaintenanceMemberMetadata @configuredParameters)

    # Der strikte Loader liefert die Tenant-ID nur, wenn sie in governanceRelationships.json steht. Genau wie in
    # Invoke-GovernanceMaintenanceUpdate wird eine fehlende ID deshalb über den vorhandenen Resolver und dessen
    # Sitzungs-Cache ergänzt; es entsteht kein zweiter Resolver und keine zweite Konfigurationsquelle. Ohne diesen
    # Schritt wäre ein Member, dessen Tenant-ID nur aufgelöst und nicht konfiguriert ist, für den Planer unsichtbar.
    $resolvedConfiguredMembers = [System.Collections.Generic.List[object]]::new()

    foreach ($configuredMember in $configuredMembers) {
        $memberCopy = $configuredMember.PSObject.Copy()
        $memberTenantId = [string] (Get-SafeProperty -InputObject $memberCopy -Name 'MemberTenantId')

        if ([string]::IsNullOrWhiteSpace($memberTenantId)) {
            $memberTenantId = [string] (Get-SafeProperty -InputObject $memberCopy -Name 'TenantId')
        }

        $memberTenantId = $memberTenantId.Trim()

        if (
            [string]::IsNullOrWhiteSpace($memberTenantId) -and
            [bool] (Get-SafeProperty -InputObject $memberCopy -Name 'ConfigurationResolved' -Default $false)
        ) {
            $memberFqdn = [string] (Get-SafeProperty -InputObject $memberCopy -Name 'MemberTenantFqdn')

            if (-not [string]::IsNullOrWhiteSpace($memberFqdn)) {
                $resolvedTenantId = [string] (Resolve-GovernanceTenantId -Tenant $memberFqdn)

                if (-not [string]::IsNullOrWhiteSpace($resolvedTenantId)) {
                    $memberTenantId = $resolvedTenantId
                }
            }
        }

        foreach ($identityField in @(
                @{ Name = 'MemberTenantId'; Value = $memberTenantId }
                @{ Name = 'TenantId'; Value = $memberTenantId }
            )) {
            if ($null -ne $memberCopy.PSObject.Properties[$identityField.Name]) {
                $memberCopy.PSObject.Properties[$identityField.Name].Value = $identityField.Value
            }
            else {
                $memberCopy | Add-Member -MemberType NoteProperty -Name $identityField.Name -Value $identityField.Value
            }
        }

        $resolvedConfiguredMembers.Add($memberCopy)
    }

    $configuredMembers = $resolvedConfiguredMembers.ToArray()
    $selectedMembers = [System.Collections.Generic.List[object]]::new()
    $excludedResults = [System.Collections.Generic.List[object]]::new()

    # Präsentationsmetadaten der bereits bewerteten Zielauswahl: sie erlauben eine Identitätsanzeige auch dann, wenn der
    # Member nicht mehr konfiguriert ist. Sie ersetzen nie die Konfigurationsprüfung.
    $targetIdentityByTenantId = [System.Collections.Generic.Dictionary[string, object]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )

    foreach ($eligibleMember in @(Get-SafeArray -InputObject $Target -Name 'EligibleMembers')) {
        $eligibleTenantId = [string] (Get-SafeProperty -InputObject $eligibleMember -Name 'MemberTenantId')

        if (
            -not [string]::IsNullOrWhiteSpace($eligibleTenantId) -and
            -not $targetIdentityByTenantId.ContainsKey($eligibleTenantId)
        ) {
            $targetIdentityByTenantId[$eligibleTenantId] = $eligibleMember
        }
    }

    foreach ($tenantId in $targetTenantIds) {
        # $matches ist eine automatische Variable; der Name wird deshalb bewusst nicht verwendet.
        $memberMatches = @(
            $configuredMembers |
                Where-Object {
                    $candidateTenantId = [string] (Get-SafeProperty -InputObject $_ -Name 'MemberTenantId')

                    if ([string]::IsNullOrWhiteSpace($candidateTenantId)) {
                        $candidateTenantId = [string] (Get-SafeProperty -InputObject $_ -Name 'TenantId')
                    }

                    [string]::Equals($candidateTenantId, $tenantId, $comparison)
                }
        )

        if ($memberMatches.Count -ne 1) {
            # Die bereits bewertete Zielauswahl kennt die Identität dieses Members; sie bleibt sichtbar, auch wenn der
            # Member nicht mehr konfiguriert ist. Es wird nichts erfunden: fehlt die Metadatenquelle, bleibt das Feld leer.
            $knownIdentity = if ($targetIdentityByTenantId.ContainsKey($tenantId)) {
                $targetIdentityByTenantId[$tenantId]
            }
            else {
                $null
            }
            $excludedResults.Add([pscustomobject]@{
                    MemberName       = [string] (Get-SafeProperty -InputObject $knownIdentity -Name 'MemberName')
                    MemberTenantFqdn = [string] (Get-SafeProperty -InputObject $knownIdentity -Name 'MemberTenantFqdn')
                    MemberTenantId   = $tenantId
                    TenantGroup      = [string] (Get-SafeProperty -InputObject $knownIdentity -Name 'TenantGroup')
                    Action           = 'Excluded'
                    State            = 'Excluded'
                    Reason           = if ($memberMatches.Count -eq 0) {
                        'Der ausgewählte Member ist nicht mehr konfiguriert.'
                    }
                    else {
                        'Die Tenant-ID ist unter mehreren konfigurierten Membern nicht eindeutig.'
                    }
                })
            continue
        }

        $member = $memberMatches[0]
        $memberGroup = [string] (Get-SafeProperty -InputObject $member -Name 'Group')

        # Bei Gruppenumfang muss der Member weiterhin zur ausgewählten Gruppe gehören; kein Übergriff auf andere Gruppen.
        if (
            $deploymentScope -eq 'TenantGroup' -and
            -not [string]::Equals($memberGroup, $selectedTenantGroup, $comparison)
        ) {
            $excludedResults.Add([pscustomobject]@{
                    MemberName       = [string] (Get-SafeProperty -InputObject $member -Name 'MemberName')
                    MemberTenantFqdn = [string] (Get-SafeProperty -InputObject $member -Name 'MemberTenantFqdn')
                    MemberTenantId   = $tenantId
                    TenantGroup      = $memberGroup
                    Action           = 'Excluded'
                    State            = 'Excluded'
                    Reason           = 'Der Member gehört nicht mehr zur ausgewählten Tenant-Gruppe.'
                })
            continue
        }

        $selectedMembers.Add($member)
    }

    # Der ausdrücklich ausgewählte Member und das ausdrücklich ausgewählte Template bilden den Bereitstellungsumfang.
    # Es wird bewusst kein Option-[4]-Assessment über alle verwalteten Templates des Präfixes verwendet: dieses Assessment
    # erzeugt für ein nicht nachverfolgtes Template ohne Beziehung absichtlich kein Missing und würde hier entweder
    # scheitern oder eine falsche Aktion ableiten. Stattdessen wird je ausgewähltem Member genau eine Bewertung für genau
    # dieses Template gebildet; die Klassifikation verwendet dieselben Bausteine wie Option [4]/[5].
    $memberPlans = [System.Collections.Generic.List[object]]::new()

    foreach ($member in $selectedMembers) {
        $memberTenantId = [string] (Get-SafeProperty -InputObject $member -Name 'MemberTenantId')

        if ([string]::IsNullOrWhiteSpace($memberTenantId)) {
            $memberTenantId = [string] (Get-SafeProperty -InputObject $member -Name 'TenantId')
        }

        $memberFqdn = [string] (Get-SafeProperty -InputObject $member -Name 'MemberTenantFqdn')
        $memberName = [string] (Get-SafeProperty -InputObject $member -Name 'MemberName')
        $memberGroup = [string] (Get-SafeProperty -InputObject $member -Name 'Group')
        $memberRelationships = @(
            $RelationshipInventory |
                Where-Object {
                    $null -ne $_ -and
                    [string]::Equals(
                        [string] (Get-SafeProperty -InputObject $_ -Name 'governedTenantId'),
                        $memberTenantId,
                        $comparison
                    )
                }
        )
        $memberRequests = @()

        if (-not [string]::IsNullOrWhiteSpace($memberTenantId)) {
            $requestParameters = @{
                Kind              = 'Master'
                GoverningTenantId = [string] $MasterSession.TenantId
                GovernedTenantId  = $memberTenantId
            }
            $memberRequests = @(Get-GovernanceRequest @requestParameters)
        }

        # Nur aktive Beziehungen zum ausdrücklich ausgewählten Template zählen; andere Templates bleiben unberührt.
        $activeMatching = @(
            $memberRelationships |
                Where-Object {
                    (Test-ManagedRelationship -Relationship $_) -and
                    [string]::Equals(
                        [string] ((Get-RelationshipPolicy -Relationship $_).PolicyId),
                        $templateId,
                        $comparison
                    )
                }
        )
        $requestState = Get-GovernanceComparisonRequestState -Request $memberRequests -TemplateId $templateId
        $itemDiagnostics = [System.Collections.Generic.List[string]]::new()

        foreach ($requestDiagnostic in @($requestState.Diagnostics)) {
            $itemDiagnostics.Add([string] $requestDiagnostic)
        }

        $matchingVersions = @(
            $activeMatching |
                ForEach-Object {
                    $policy = Get-RelationshipPolicy -Relationship $_
                    [pscustomobject]@{
                        Relationship = $_
                        Version      = $policy.Version
                        Current      = Test-VersionEqual -Left $policy.Version -Right $templateVersion
                    }
                }
        )
        $currentMatches = @($matchingVersions | Where-Object { $_.Current })
        $relationshipState = 'Missing'
        $selectedRelationship = $null
        $state = 'Missing_NoRequest'
        $action = 'CreateRequest'
        $reason = (
            'Für das ausdrücklich ausgewählte Template besteht keine aktive Beziehung; die Bereitstellung legt genau ' +
            'einen Request an.'
        )
        $nextStep = 'Plan bestätigen'
        $selectedRequest = $null
        $requestId = ''
        $requestSnapshotVersion = $null

        if ($activeMatching.Count -gt 1) {
            # Mehrere aktive Beziehungen zum selben Template machen das Ziel uneindeutig.
            $relationshipState = 'Stale'
            $selectedRelationship = $activeMatching[0]
            $state = 'DuplicateActiveRelationships'
            $action = 'NoUpdate'
            $reason = (
                "Für das ausgewählte Template bestehen $($activeMatching.Count) aktive Beziehungen; das Ziel ist " +
                'nicht eindeutig.'
            )
            $nextStep = 'Option [4] / Diagnose'
        }
        elseif ($currentMatches.Count -eq 1) {
            $relationshipState = 'Current'
            $selectedRelationship = $currentMatches[0].Relationship
            $state = 'Current'
            $action = 'NoUpdate'
            $reason = "Die aktive Beziehung verwendet bereits die aktuelle Version '$templateVersion'."
            $nextStep = ''
        }
        elseif ($activeMatching.Count -eq 1) {
            $relationshipState = 'Stale'
            $selectedRelationship = $activeMatching[0]
            $actualVersion = [string] (Get-RelationshipPolicy -Relationship $selectedRelationship).Version
            $state = 'Stale_NoRequest'
            $action = 'CreateRequest'
            $reason = (
                "Die aktive Beziehung verwendet Version '$actualVersion', das ausgewählte Template Version " +
                "'$templateVersion'."
            )
            $nextStep = 'Plan bestätigen'
        }

        # Der Requestzustand entscheidet ausschließlich über Wiederverwendung, Duplikat und Konflikt; er ersetzt nie die
        # Beziehungsbewertung. Nur ein gültiger Pending Request derselben Zielversion wird wiederverwendet.
        if ($state -in @('Missing_NoRequest', 'Stale_NoRequest')) {
            switch ([string] $requestState.State) {
                'Pending' {
                    $state = if ($relationshipState -eq 'Stale') { 'Stale_PendingRequest' } else { 'Missing_PendingRequest' }
                    $action = 'AcceptPendingRequest'
                    $selectedRequest = $requestState.PendingRequests[0]
                    $requestId = [string] (Get-SafeProperty -InputObject $selectedRequest -Name 'Id')
                    $requestSnapshotVersion = Get-SafeProperty -InputObject $selectedRequest -Name 'Version'
                    $reason = 'Genau ein gültiger Pending Request mit aktueller Zielversion wird wiederverwendet.'
                    $nextStep = 'Plan bestätigen'
                }
                'DuplicatePending' {
                    $state = 'DuplicatePendingRequests'
                    $action = 'NoUpdate'
                    $reason = 'Mehrere gültige Pending Requests entsprechen derselben Zielversion.'
                    $nextStep = 'Manuelle Klärung'
                }
                'Unknown' {
                    $state = 'Blocked'
                    $action = 'ReviewRequest'
                    $reason = (
                        'Der Requestzustand ist für eine sichere Wiederverwendung oder Neuanlage nicht vollständig ' +
                        'lesbar.'
                    )
                    $nextStep = 'Option [4] / Diagnose'
                }
            }
        }

        $plannedItem = [pscustomobject]@{
            UpdateItemId                     = "$($memberTenantId):$($templateId):$($templateVersion)"
            MemberName                       = $memberName
            MemberTenantFqdn                 = $memberFqdn
            MemberTenantId                   = $memberTenantId
            TemplateId                       = $templateId
            TemplateDisplayName              = [string] (Get-SafeProperty -InputObject $TemplateState -Name 'DisplayName')
            DesiredVersion                   = $templateVersion
            State                            = $state
            Action                           = $action
            InitialRelationshipState         = $relationshipState
            InitialRequestState              = [string] $requestState.State
            InitialRelationshipIds           = [string[]] @(
                $activeMatching | ForEach-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'id') }
            )
            InitialRelationshipVersions      = [object[]] @(
                $matchingVersions | ForEach-Object { $_.Version }
            )
            InitialRequestIds                = [string[]] @($requestState.RequestIds)
            RequestId                        = $requestId
            RequestApiVersion                = ''
            RequestSnapshotVersion           = $requestSnapshotVersion
            CreationStatus                   = if ($action -eq 'CreateRequest') { 'Planned' } else { 'NotAttempted' }
            AcceptanceDecision               = 'None'
            AcceptanceStatus                 = 'NotAttempted'
            VerificationStatus               = 'NotAttempted'
            FinalRelationshipIds             = [string[]] @()
            FinalRelationships               = [object[]] @()
            FinalRelationshipVersions        = [object[]] @()
            DuplicateActiveRelationshipCount = [Math]::Max(0, $activeMatching.Count - 1)
            FinalPendingRequestIds           = [string[]] @($requestState.PendingRequestIds)
            Reason                           = $reason
            NextStep                         = $nextStep
            Error                            = ''
            Diagnostics                      = [string[]] $itemDiagnostics.ToArray()
            Template                         = Get-SafeProperty -InputObject $TemplateState -Name 'Template'
            Relationships                    = [object[]] $activeMatching
            Requests                         = [object[]] $requestState.MatchingRequests
            Assessment                       = $null
        }

        $memberPlans.Add([pscustomobject]@{
                UpdateRunId          = ''
                AssessmentCapturedAt = $null
                MemberName           = $memberName
                MemberTenantFqdn     = $memberFqdn
                MemberTenantId       = $memberTenantId
                Group                = $memberGroup
                AssessmentState      = 'Maintenance'
                MaintenanceEligible  = $true
                Status               = 'Planned'
                TemplatesAssessed    = 1
                UpdatesRequired      = if ($state -in @(
                        'Missing_NoRequest', 'Missing_PendingRequest',
                        'Stale_NoRequest', 'Stale_PendingRequest', 'Accepted_Unverified'
                    )) { 1 } else { 0 }
                PendingRequestsFound = if ($state -in @('Missing_PendingRequest', 'Stale_PendingRequest')) { 1 } else { 0 }
                RequestsCreated      = 0
                RequestCreationFailed = 0
                RequestsAccepted     = 0
                RequestsSkipped      = 0
                RequestAcceptanceFailed = 0
                RelationshipsVerified = 0
                RelationshipVerificationFailed = 0
                RequestsStillPending = 0
                AcceptedUnverified   = 0
                BlockedItems         = if ($state -in @(
                        'Blocked', 'DataUnavailable', 'ConflictingPendingRequest',
                        'DuplicatePendingRequests', 'DuplicateActiveRelationships'
                    )) { 1 } else { 0 }
                ExcludedItems        = 0
                IgnoredOtherGroup    = 0
                StartedAt            = $null
                CompletedAt          = $null
                Duration             = [TimeSpan]::Zero
                AuthenticationIdentity = $null
                PlanConsistent       = $null
                Error                = ''
                Diagnostics          = [string[]] $itemDiagnostics.ToArray()
                Items                = [object[]] @($plannedItem)
                Assessment           = $null
                Configuration        = $member
            })
    }

    $perMemberResults = [System.Collections.Generic.List[object]]::new()

    foreach ($excludedResult in $excludedResults) {
        $perMemberResults.Add($excludedResult)
    }

    foreach ($planEntry in $memberPlans) {
        $items = @(Get-SafeArray -InputObject $planEntry -Name 'Items')
        $item = if ($items.Count -gt 0) { $items[0] } else { $null }
        $perMemberResults.Add([pscustomobject]@{
                MemberName       = [string] (Get-SafeProperty -InputObject $planEntry -Name 'MemberName')
                MemberTenantFqdn = [string] (Get-SafeProperty -InputObject $planEntry -Name 'MemberTenantFqdn')
                MemberTenantId   = [string] (Get-SafeProperty -InputObject $planEntry -Name 'MemberTenantId')
                TenantGroup      = [string] (Get-SafeProperty -InputObject $planEntry -Name 'Group')
                Action           = if ($null -ne $item) { [string] $item.Action } else { 'NoUpdate' }
                State            = if ($null -ne $item) { [string] $item.State } else { 'Blocked' }
                Reason           = if ($null -ne $item) {
                    [string] $item.Reason
                }
                else {
                    'Für den Member liegt keine Bewertung des ausgewählten Templates vor.'
                }
            })
    }

    $currentCount = @($perMemberResults | Where-Object { $_.State -eq 'Current' }).Count
    $createRequiredCount = @(
        $perMemberResults | Where-Object { $_.State -in @('Missing_NoRequest', 'Stale_NoRequest') }
    ).Count
    $staleCount = @($perMemberResults | Where-Object { $_.State -eq 'Stale_NoRequest' }).Count
    $pendingCount = @(
        $perMemberResults |
            Where-Object {
                $_.State -in @('Missing_PendingRequest', 'Stale_PendingRequest', 'Accepted_Unverified')
            }
    ).Count
    $blockedCount = @(
        $perMemberResults |
            Where-Object {
                $_.State -in @(
                    'Blocked', 'DataUnavailable', 'ConflictingPendingRequest',
                    'DuplicatePendingRequests', 'DuplicateActiveRelationships'
                )
            }
    ).Count
    $excludedCount = @($perMemberResults | Where-Object { $_.State -eq 'Excluded' }).Count

    Write-GovernanceTrace -Category PHASE -Message (
        "Bereitstellungsplan: $($perMemberResults.Count) Member, $createRequiredCount neu, " +
        "$staleCount veraltet, $currentCount aktuell, $blockedCount blockiert, $excludedCount ausgeschlossen"
    )

    return [pscustomobject]@{
        TemplateId              = $templateId
        TemplateVersion         = $templateVersion
        TemplateDisplayName     = [string] (Get-SafeProperty -InputObject $TemplateState -Name 'DisplayName')
        TemplateManagementState = [string] (Get-SafeProperty -InputObject $TemplateState -Name 'TemplateManagementState')
        Template                = Get-SafeProperty -InputObject $TemplateState -Name 'Template'
        DeploymentScope         = $deploymentScope
        SelectedTenantGroup     = $selectedTenantGroup
        TargetMemberTenantIds   = [string[]] $targetTenantIds
        MemberPlan              = [object[]] $memberPlans
        PerMemberResults        = [object[]] $perMemberResults.ToArray()
        CurrentCount            = $currentCount
        CreateRequiredCount     = $createRequiredCount
        StaleCount              = $staleCount
        PendingCount            = $pendingCount
        BlockedCount            = $blockedCount
        ExcludedCount           = $excludedCount
        ExecutableCount         = $createRequiredCount + $pendingCount
        BlockingReasons         = [string[]] $blockingReasons.ToArray()
        Diagnostics             = [string[]] $diagnostics.ToArray()
    }
}

function Invoke-GovernanceTemplateDeployment {
    <#
    .SYNOPSIS
    Führt einen bestätigten Bereitstellungsplan aus und liefert das strukturierte Bereitstellungsergebnis.

    .DESCRIPTION
    Diese Orchestrierungsfunktion gehört ausschließlich zur kontrollierten Template-Bereitstellung der sichtbaren Option [2].
    Sie liest unmittelbar vor der Mutation den vollständigen Master-Beziehungsbestand erneut, prüft die Template-Version
    erneut und revalidiert jeden Member gegen die geladene Konfiguration. Weicht der Zustand vom bestätigten Plan ab, wird
    genau dieser Member blockiert; der bestätigte Umfang wird nie erweitert und kein Member wird stillschweigend zu einer
    ausführbaren Aktion. Anschließend übergibt sie den Plan an die gemeinsame Ausführungsfunktion
    Invoke-GovernanceMaintenanceUpdateExecution, die den bestehenden Request-Lebenszyklus von Option [5] verwendet:
    Request-Erstellung, Member-Anmeldung, ausdrückliche Annahme und Master-Verifikation. Unter -WhatIf wird der Plan
    gezeigt, aber weder ein Member angemeldet noch ein Governance-Objekt verändert.

    .PARAMETER MasterSession
    Aktive Master001-Sitzung.

    .PARAMETER Engine
    Gemeinsame AzureApiEngine-Instanz.

    .PARAMETER GoverningTenantFqdn
    Primärer FQDN des Masters.

    .PARAMETER ConfigurationPath
    Pfad zur governanceRelationships.json.

    .PARAMETER Plan
    Bestätigter Bereitstellungsplan aus New-GovernanceDeploymentPlan.

    .PARAMETER TimeoutSeconds
    Propagations- und Verifikationszeitlimit.

    .PARAMETER HostUi
    Optionale Host-UI für Offline-Pester-Tests.

    .PARAMETER SkipPlanConfirmation
    Nur durch explizites Confirm:$false gesetzte Automatisierungsfreigabe.

    .PARAMETER RoleActivationJustification
    PIM-Begründung für die Member-Annahme.

    .PARAMETER RoleActivationTicketNumber
    Optionale Ticketnummer.

    .PARAMETER RoleActivationTicketSystem
    Optionales Ticketsystem.

    .PARAMETER RenewExpiringRole
    Erlaubt bestehende Rollenverlängerung.

    .OUTPUTS
    PSCustomObject mit TemplateId, TemplateVersion, DeploymentScope, SelectedTenantGroup, TargetMemberTenantIds,
    PerMemberResults, Zählern, Request- und Beziehungsevidenz sowie Diagnostics. RelationshipsCreatedVerified und
    RelationshipsUpdatedVerified zählen ausschließlich verifizierte Beziehungen getrennt nach Neuanlage und
    Aktualisierung; angenommene, aber nicht verifizierte Änderungen zählen nie als Erfolg.

    .NOTES
    Es entsteht kein zweiter Request-Lebenszyklus. Tokens und Autorisierungsheader werden nie ausgegeben.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object] $Engine,

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [string] $ConfigurationPath,

        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds,

        [AllowNull()]
        [object] $HostUi = $null,

        [switch] $SkipPlanConfirmation,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [switch] $RenewExpiringRole
    )

    # Die Ausführung läuft bewusst innerhalb der übergebenen Master-Sitzung; der Aufrufer muss keine Sitzung aktivieren.
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $templateId = [string] (Get-SafeProperty -InputObject $Plan -Name 'TemplateId')
    $templateVersion = Get-SafeProperty -InputObject $Plan -Name 'TemplateVersion'
    $deploymentScope = [string] (Get-SafeProperty -InputObject $Plan -Name 'DeploymentScope')
    $selectedTenantGroup = [string] (Get-SafeProperty -InputObject $Plan -Name 'SelectedTenantGroup')
    $targetTenantIds = [string[]] @(Get-SafeArray -InputObject $Plan -Name 'TargetMemberTenantIds')
    $memberPlans = @(Get-SafeArray -InputObject $Plan -Name 'MemberPlan')
    $diagnostics = [System.Collections.Generic.List[string]]::new()

    foreach ($planReason in @(Get-SafeArray -InputObject $Plan -Name 'BlockingReasons')) {
        $diagnostics.Add([string] $planReason)
    }

    # Unmittelbar vor der Mutation: frisches Template-Inventar und frischer Beziehungsbestand, ausdrücklich in der
    # bestehenden Master001-Sitzung.
    $readParameters = @{
        Session     = $MasterSession
        ScriptBlock = {
            $relationshipRead = Get-GovernanceCompleteGraphCollection -Uri $script:RelationshipsEndpoint
            $stateParameters = @{
                TemplateId      = $templateId
                ExpectedVersion = $templateVersion
            }
            $templateState = Get-GovernanceDeploymentTemplateState @stateParameters

            return [pscustomobject]@{
                RelationshipRead = $relationshipRead
                TemplateState    = $templateState
            }
        }
    }
    $readResult = Use-GovernanceSession @readParameters
    $relationshipRead = $readResult.RelationshipRead
    $templateState = $readResult.TemplateState
    $relationshipInventory = @($relationshipRead.Items | Where-Object { $null -ne $_ })
    $relationshipInventoryComplete = [bool] $relationshipRead.Complete

    if (-not $relationshipInventoryComplete) {
        $diagnostics.Add(
            'RelationshipInventoryIncomplete: Der Master-Beziehungsbestand ist unmittelbar vor der Ausführung unvollständig.'
        )
    }

    if (-not [bool] $templateState.Valid) {
        foreach ($templateReason in @($templateState.BlockingReasons)) {
            $diagnostics.Add([string] $templateReason)
        }
    }

    # Die geladenen Member-Metadaten sind die einzige Identitätsquelle; der bestätigte Umfang bleibt unverändert.
    $configuredParameters = @{
        ConfigurationPath   = $GoverningTenantFqdn
        GoverningTenantFqdn = $GoverningTenantFqdn
    }
    $configuredParameters.ConfigurationPath = $ConfigurationPath
    $configuredMembers = @(Get-GovernanceMaintenanceMemberMetadata @configuredParameters)

    # Der strikte Loader liefert die Tenant-ID nur, wenn sie in governanceRelationships.json steht. Genau wie in
    # New-GovernanceDeploymentPlan und Invoke-GovernanceMaintenanceUpdate wird eine fehlende ID deshalb über den
    # vorhandenen Resolver und dessen Sitzungs-Cache ergänzt; es entsteht kein zweiter Resolver und keine zweite
    # Konfigurationsquelle. Ohne diesen Schritt wäre ein Member, dessen Tenant-ID nur aufgelöst und nicht konfiguriert
    # ist, für die Ausführungs-Revalidierung unsichtbar und würde fälschlich blockiert.
    $resolvedConfiguredMembers = [System.Collections.Generic.List[object]]::new()

    foreach ($configuredMember in $configuredMembers) {
        $memberCopy = $configuredMember.PSObject.Copy()
        $memberTenantId = [string] (Get-SafeProperty -InputObject $memberCopy -Name 'MemberTenantId')

        if ([string]::IsNullOrWhiteSpace($memberTenantId)) {
            $memberTenantId = [string] (Get-SafeProperty -InputObject $memberCopy -Name 'TenantId')
        }

        $memberTenantId = $memberTenantId.Trim()

        # Nur eindeutig konfigurierte Member mit fehlender ID werden aufgelöst; eine vorhandene ID bleibt maßgeblich.
        if (
            [string]::IsNullOrWhiteSpace($memberTenantId) -and
            [bool] (Get-SafeProperty -InputObject $memberCopy -Name 'ConfigurationResolved' -Default $false)
        ) {
            $memberFqdn = [string] (Get-SafeProperty -InputObject $memberCopy -Name 'MemberTenantFqdn')

            if (-not [string]::IsNullOrWhiteSpace($memberFqdn)) {
                $resolvedTenantId = [string] (Resolve-GovernanceTenantId -Tenant $memberFqdn)

                if (-not [string]::IsNullOrWhiteSpace($resolvedTenantId)) {
                    $memberTenantId = $resolvedTenantId
                }
            }
        }

        foreach ($identityField in @(
                @{ Name = 'MemberTenantId'; Value = $memberTenantId }
                @{ Name = 'TenantId'; Value = $memberTenantId }
            )) {
            if ($null -ne $memberCopy.PSObject.Properties[$identityField.Name]) {
                $memberCopy.PSObject.Properties[$identityField.Name].Value = $identityField.Value
            }
            else {
                $memberCopy | Add-Member -MemberType NoteProperty -Name $identityField.Name -Value $identityField.Value
            }
        }

        $resolvedConfiguredMembers.Add($memberCopy)
    }

    $configuredMembers = $resolvedConfiguredMembers.ToArray()
    $revalidatedPlans = [System.Collections.Generic.List[object]]::new()
    $blockedResults = [System.Collections.Generic.List[object]]::new()

    foreach ($planEntry in $memberPlans) {
        $memberTenantId = [string] (Get-SafeProperty -InputObject $planEntry -Name 'MemberTenantId')
        $memberFqdn = [string] (Get-SafeProperty -InputObject $planEntry -Name 'MemberTenantFqdn')
        $memberMatches = @(
            $configuredMembers |
                Where-Object {
                    $candidateTenantId = [string] (Get-SafeProperty -InputObject $_ -Name 'MemberTenantId')

                    if ([string]::IsNullOrWhiteSpace($candidateTenantId)) {
                        $candidateTenantId = [string] (Get-SafeProperty -InputObject $_ -Name 'TenantId')
                    }

                    [string]::Equals($candidateTenantId, $memberTenantId, $comparison)
                }
        )
        $blockReason = ''

        if (-not $targetTenantIds.Contains($memberTenantId)) {
            $blockReason = 'Der Member gehört nicht zum bestätigten Bereitstellungsumfang.'
        }
        elseif ($memberMatches.Count -ne 1) {
            $blockReason = 'Die Member-Identität ist unmittelbar vor der Ausführung nicht mehr eindeutig konfiguriert.'
        }
        elseif (
            $deploymentScope -eq 'TenantGroup' -and
            -not [string]::Equals(
                [string] (Get-SafeProperty -InputObject $memberMatches[0] -Name 'Group'),
                $selectedTenantGroup,
                $comparison
            )
        ) {
            $blockReason = 'Der Member gehört nicht mehr zur ausgewählten Tenant-Gruppe.'
        }
        elseif (-not [bool] $templateState.Valid) {
            $blockReason = 'Der Template-Zustand hat sich seit der Planung geändert.'
        }
        elseif (-not $relationshipInventoryComplete) {
            $blockReason = 'Der Beziehungsbestand ist unmittelbar vor der Ausführung unvollständig.'
        }

        if ($blockReason) {
            foreach ($item in @(Get-SafeArray -InputObject $planEntry -Name 'Items')) {
                $item.State = 'Blocked'
                $item.Action = 'NoUpdate'
                $item.Reason = $blockReason

                # NextStep ist ein optionales Planfeld; es wird nur gesetzt, wenn es bereits existiert.
                if ($null -ne $item.PSObject.Properties['NextStep']) {
                    $item.NextStep = 'Neue Zielauswahl'
                }
            }

            # Status und Error sind Planfelder; sie werden nur gesetzt, wenn sie bereits existieren.
            foreach ($planField in @(
                    @{ Name = 'Status'; Value = 'Blocked' }
                    @{ Name = 'Error'; Value = $blockReason }
                )) {
                if ($null -ne $planEntry.PSObject.Properties[$planField.Name]) {
                    $planEntry.PSObject.Properties[$planField.Name].Value = $planField.Value
                }
            }
            $blockedResults.Add([pscustomobject]@{
                    MemberName       = [string] (Get-SafeProperty -InputObject $planEntry -Name 'MemberName')
                    MemberTenantFqdn = $memberFqdn
                    MemberTenantId   = $memberTenantId
                    TenantGroup      = ''
                    Action           = 'NoUpdate'
                    State            = 'Blocked'
                    Reason           = $blockReason
                })
            $diagnostics.Add("MemberBlockedBeforeExecution: $memberFqdn - $blockReason")
            continue
        }

        $revalidatedPlans.Add($planEntry)
    }

    # Ohne verbleibenden Member wird keine Ausführung gestartet: kein Request, keine Anmeldung, keine Mutation.
    $executedPlans = @()

    if ($revalidatedPlans.Count -gt 0) {
        $executionParameters = @{
            MemberPlan                  = $revalidatedPlans.ToArray()
            MasterSession               = $MasterSession
            Engine                      = $Engine
            TimeoutSeconds              = $TimeoutSeconds
            HostUi                      = $HostUi
            SkipPlanConfirmation        = [bool] $SkipPlanConfirmation
            RoleActivationJustification = $RoleActivationJustification
            RoleActivationTicketNumber  = $RoleActivationTicketNumber
            RoleActivationTicketSystem  = $RoleActivationTicketSystem
            RenewExpiringRole           = [bool] $RenewExpiringRole
        }

        if ($WhatIfPreference) {
            $executionParameters.WhatIf = $true
        }

        $executedPlans = @(Invoke-GovernanceMaintenanceUpdateExecution @executionParameters)
    }
    $perMemberResults = [System.Collections.Generic.List[object]]::new()

    foreach ($blockedResult in $blockedResults) {
        $perMemberResults.Add($blockedResult)
    }

    foreach ($planEntry in $executedPlans) {
        $items = @(Get-SafeArray -InputObject $planEntry -Name 'Items')
        $item = if ($items.Count -gt 0) { $items[0] } else { $null }
        $perMemberResults.Add([pscustomobject]@{
                MemberName       = [string] (Get-SafeProperty -InputObject $planEntry -Name 'MemberName')
                MemberTenantFqdn = [string] (Get-SafeProperty -InputObject $planEntry -Name 'MemberTenantFqdn')
                MemberTenantId   = [string] (Get-SafeProperty -InputObject $planEntry -Name 'MemberTenantId')
                TenantGroup      = ''
                Action           = if ($null -ne $item) { [string] $item.Action } else { 'NoUpdate' }
                State            = if ($null -ne $item) { [string] $item.State } else { 'Blocked' }
                Reason           = if ($null -ne $item) { [string] $item.Reason } else { '' }
                RequestId        = if ($null -ne $item) { [string] $item.RequestId } else { '' }
                RelationshipIds  = if ($null -ne $item) {
                    [string[]] @(Get-SafeArray -InputObject $item -Name 'FinalRelationshipIds')
                }
                else {
                    [string[]] @()
                }
                TransitionType   = if ($null -ne $item) {
                    [string] (Get-SafeProperty -InputObject $item -Name 'TransitionType')
                }
                else {
                    ''
                }
                VerificationStatus = if ($null -ne $item) {
                    [string] (Get-SafeProperty -InputObject $item -Name 'VerificationStatus')
                }
                else {
                    ''
                }
            })
    }

    $allItems = @(
        $executedPlans | ForEach-Object { @(Get-SafeArray -InputObject $_ -Name 'Items') }
    )
    $requestsCreated = @($allItems | Where-Object { [string] $_.CreationStatus -eq 'Created' }).Count
    $requestsReused = @(
        $allItems |
            Where-Object {
                [string] $_.State -in @('Missing_PendingRequest', 'Stale_PendingRequest') -and
                -not [string]::IsNullOrWhiteSpace([string] $_.RequestId)
            }
    ).Count
    $requestsAccepted = @(
        $allItems |
            Where-Object {
                [string] $_.State -in @('Accepted_Verified', 'Accepted_Unverified', 'VerificationFailed')
            }
    ).Count
    $relationshipsVerified = @($allItems | Where-Object { [string] $_.State -eq 'Accepted_Verified' }).Count

    # Nur verifizierte Beziehungen zählen als erstellt oder aktualisiert. Der Übergangstyp stammt ausschließlich aus der
    # vorhandenen Evidenz; ohne eindeutigen Übergang wird nichts als Erfolg gezählt.
    $verifiedItems = @($allItems | Where-Object { [string] $_.State -eq 'Accepted_Verified' })
    $relationshipsCreatedVerified = @(
        $verifiedItems | Where-Object {
            [string] (Get-SafeProperty -InputObject $_ -Name 'TransitionType') -eq 'CreatedNewRelationship'
        }
    ).Count
    $relationshipsUpdatedVerified = @(
        $verifiedItems | Where-Object {
            [string] (Get-SafeProperty -InputObject $_ -Name 'TransitionType') -in @(
                'InPlaceUpdated', 'ReplacedRelationship'
            )
        }
    ).Count
    $failedCount = @(
        $allItems |
            Where-Object {
                [string] $_.State -in @(
                    'RequestCreationFailed', 'AcceptanceFailed', 'VerificationFailed', 'ConflictingPendingRequest'
                )
            }
    ).Count
    $unverifiedCount = @($allItems | Where-Object { [string] $_.State -eq 'Accepted_Unverified' }).Count
    $currentCount = @($perMemberResults | Where-Object { $_.State -eq 'Current' }).Count
    $createRequiredCount = @(
        $perMemberResults | Where-Object { $_.State -in @('Missing_NoRequest', 'Stale_NoRequest') }
    ).Count
    $staleCount = @($perMemberResults | Where-Object { $_.State -eq 'Stale_NoRequest' }).Count
    $pendingCount = @(
        $perMemberResults |
            Where-Object {
                $_.State -in @('Missing_PendingRequest', 'Stale_PendingRequest', 'Accepted_Unverified')
            }
    ).Count
    $blockedCount = @(
        $perMemberResults |
            Where-Object {
                $_.State -in @(
                    'Blocked', 'DataUnavailable', 'ConflictingPendingRequest',
                    'DuplicatePendingRequests', 'DuplicateActiveRelationships'
                )
            }
    ).Count
    $excludedCount = @($perMemberResults | Where-Object { $_.State -eq 'Excluded' }).Count

    Write-GovernanceTrace -Category PHASE -Message (
        "Bereitstellung abgeschlossen: $requestsCreated Request(s) erstellt, $requestsAccepted angenommen, " +
        "$relationshipsVerified verifiziert, $failedCount fehlgeschlagen, $unverifiedCount unverifiziert"
    )

    return [pscustomobject]@{
        TemplateId              = $templateId
        TemplateVersion         = $templateVersion
        TemplateDisplayName     = [string] (Get-SafeProperty -InputObject $Plan -Name 'TemplateDisplayName')
        TemplateManagementState = [string] (Get-SafeProperty -InputObject $Plan -Name 'TemplateManagementState')
        DeploymentScope         = $deploymentScope
        SelectedTenantGroup     = $selectedTenantGroup
        TargetMemberTenantIds   = [string[]] $targetTenantIds
        PerMemberResults        = [object[]] $perMemberResults.ToArray()
        MemberPlan              = [object[]] $executedPlans
        CurrentCount            = $currentCount
        CreateRequiredCount     = $createRequiredCount
        StaleCount              = $staleCount
        PendingCount            = $pendingCount
        BlockedCount            = $blockedCount
        ExcludedCount           = $excludedCount
        RequestsCreated         = $requestsCreated
        RequestsReused          = $requestsReused
        RequestsAccepted        = $requestsAccepted
        RelationshipsVerified   = $relationshipsVerified
        RelationshipsCreatedVerified = $relationshipsCreatedVerified
        RelationshipsUpdatedVerified = $relationshipsUpdatedVerified
        FailedCount             = $failedCount
        UnverifiedCount         = $unverifiedCount
        Diagnostics             = [string[]] $diagnostics.ToArray()
    }
}

function Invoke-GovernanceMaintenanceUpdateExecution {
    <#
    .SYNOPSIS
    Führt einen bereits vollständig geplanten Maintenance-Update-Plan aus: Bestätigung, Request-Erstellung, Annahme und Verifikation.

    .DESCRIPTION
    Diese gemeinsame Ausführungsfunktion enthält die einzige Implementierung des Request-Lebenszyklus für geplante
    Maintenance-Items. Sie wird von sichtbarer Option [5] und von der kontrollierten Template-Bereitstellung der sichtbaren
    Option [2] verwendet; dadurch entsteht kein zweiter Lebenszyklus. Die Funktion prüft die interne Plan-Konsistenz vor
    jeder Mutation, zeigt den Plan, fordert die ausdrückliche Planbestätigung an, erstellt ausschließlich freigegebene
    Requests, authentifiziert ausschließlich betroffene Member, nimmt ausschließlich Request-IDs des Plans an und
    verifiziert die finalen Beziehungen gebündelt im Master. Ein inkonsistenter Plan endet vor der Bestätigung. Unter
    -WhatIf wird der Plan gezeigt, aber weder ein Member angemeldet noch ein Governance-Objekt verändert.

    .PARAMETER MemberPlan
    Bereits vollständig berechnete Memberpläne aus New-GovernanceMaintenanceUpdatePlan.

    .PARAMETER MasterSession
    Aktive Master001-Sitzung.

    .PARAMETER Engine
    Gemeinsame AzureApiEngine-Instanz.

    .PARAMETER TimeoutSeconds
    Propagations- und Verifikationszeitlimit.

    .PARAMETER HostUi
    Optionale Host-UI für Offline-Pester-Tests.

    .PARAMETER SkipPlanConfirmation
    Nur durch explizites Confirm:$false gesetzte Automatisierungsfreigabe.

    .PARAMETER RoleActivationJustification
    PIM-Begründung für die Member-Annahme.

    .PARAMETER RoleActivationTicketNumber
    Optionale Ticketnummer.

    .PARAMETER RoleActivationTicketSystem
    Optionales Ticketsystem.

    .PARAMETER RenewExpiringRole
    Erlaubt bestehende Rollenverlängerung.

    .OUTPUTS
    PSCustomObject[]. Dieselben Memberplanobjekte mit den tatsächlichen Ergebnissen je Item.

    .NOTES
    Die Funktion ruft weder Einladung, Onboarding, Cleanup, Termination noch Konfigurationsschreibzugriffe auf. Sie
    verändert keine Graph-Endpunkte oder Nutzlasten und gibt keine Tokens oder Autorisierungsheader aus.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $MemberPlan,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object] $Engine,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds,

        [AllowNull()]
        [object] $HostUi = $null,

        [switch] $SkipPlanConfirmation,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [switch] $RenewExpiringRole
    )

    $planEntries = @($MemberPlan | Where-Object { $null -ne $_ })
    $runId = [guid]::NewGuid().ToString()

    foreach ($planEntry in $planEntries) {
        $planEntry.UpdateRunId = $runId
        $planEntry.StartedAt = [DateTime]::UtcNow
    }

    # Die Konsistenzprüfung läuft vor -WhatIf, No-Work, [F], Request-Erstellung und Member-Anmeldung.
    $planConsistency = Test-GovernanceMaintenanceUpdatePlanConsistency -MemberPlan $planEntries

    foreach ($planEntry in $planEntries) {
        if ($null -eq $planEntry.PSObject.Properties['PlanConsistent']) {
            $consistencyMemberParameters = @{
                MemberType = 'NoteProperty'
                Name       = 'PlanConsistent'
                Value      = $null
            }
            $planEntry | Add-Member @consistencyMemberParameters
        }

        $planEntry.PlanConsistent = [bool] $planConsistency.Consistent
    }

    Write-GovernanceMaintenanceUpdatePlan -MemberPlan $planEntries -Consistency $planConsistency

    if (-not [bool] $planConsistency.Consistent) {
        foreach ($planEntry in $planEntries) {
            $planEntry.Diagnostics = [string[]] @(
                @($planEntry.Diagnostics) +
                @('PlanConsistencyFailed') +
                @($planConsistency.Diagnostics)
            )
            $completeParameters = @{
                MemberPlan = $planEntry
                StartedAt  = $planEntry.StartedAt
            }
            $null = Complete-GovernanceMaintenanceUpdateMember @completeParameters
            $planEntry.Status = 'Failed'
            $planEntry.Error = (
                'Die interne Konsistenzprüfung des Aktualisierungsplans ist fehlgeschlagen. Es wurden keine Requests ' +
                'angelegt oder angenommen und kein Member angemeldet.'
            )
        }

        return $planEntries
    }

    $actionable = @(
        $planEntries.Items |
            Where-Object {
                [string] $_.State -in @(
                    'Missing_NoRequest',
                    'Missing_PendingRequest',
                    'Stale_NoRequest',
                    'Stale_PendingRequest',
                    'Accepted_Unverified'
                )
            }
    )

    if ($WhatIfPreference) {
        foreach ($planEntry in $planEntries) {
            $planEntry.StartedAt = [DateTime]::UtcNow

            foreach ($item in @($planEntry.Items)) {
                if ([string] $item.Action -in @('CreateRequest', 'AcceptRequest', 'VerifyAcceptedRequest')) {
                    $item.Reason = "WhatIf: $($item.Reason)"
                }
            }

            $completeParameters = @{
                MemberPlan = $planEntry
                StartedAt  = $planEntry.StartedAt
                StopReason = 'WhatIf: Es wurden keine Member angemeldet und keine Governance-Objekte verändert.'
            }
            $null = Complete-GovernanceMaintenanceUpdateMember @completeParameters

            if ($planEntry.UpdatesRequired -gt 0) {
                $planEntry.Status = 'PendingApproval'
            }
        }

        return $planEntries
    }

    if ($actionable.Count -eq 0) {
        foreach ($planEntry in $planEntries) {
            $completeParameters = @{
                MemberPlan = $planEntry
                StartedAt  = $planEntry.StartedAt
            }
            $null = Complete-GovernanceMaintenanceUpdateMember @completeParameters
        }

        return $planEntries
    }

    if (-not $SkipPlanConfirmation) {
        $decision = Read-GovernanceUpdatePlanDecision -MemberPlan $planEntries -HostUi $HostUi

        if ($decision -ne 'Continue') {
            foreach ($planEntry in $planEntries) {
                foreach ($item in @($planEntry.Items)) {
                    if ([string] $item.State -in @('Missing_NoRequest', 'Stale_NoRequest')) {
                        $item.State = 'Blocked'
                        $item.Action = 'NoUpdate'
                        $item.CreationStatus = 'Cancelled'
                        $item.AcceptanceDecision = 'PlanAborted'
                        $item.Reason = 'Der Operator hat den Aktualisierungsplan vor der Request-Erstellung abgebrochen.'
                        $item.NextStep = 'Hauptmenü'
                        continue
                    }

                    if ([string] $item.State -in @('Missing_PendingRequest', 'Stale_PendingRequest')) {
                        $item.State = 'AcceptanceSkipped'
                        $item.Action = 'NoUpdate'
                        $item.AcceptanceDecision = 'PlanAborted'
                        $item.AcceptanceStatus = 'Skipped'
                        $item.Reason = 'Der Operator hat den Plan abgebrochen; der Pending Request bleibt offen.'
                        $item.NextStep = 'Option [5] erneut'
                        continue
                    }

                    if ([string] $item.State -eq 'Accepted_Unverified') {
                        $item.Action = 'ReviewVerification'
                        $item.AcceptanceDecision = 'PlanAborted'
                        $item.Reason = 'Der Operator hat den Plan vor der Master-Verifikation abgebrochen.'
                        $item.NextStep = 'Option [5] erneut'
                    }

                    if ([string] $item.Action -in @('CreateRequest', 'AcceptRequest', 'VerifyAcceptedRequest')) {
                        $item.State = 'Blocked'
                        $item.Action = 'NoUpdate'
                        $item.Reason = 'Der Operator hat den Aktualisierungsplan abgebrochen.'
                        $item.NextStep = 'Hauptmenü'
                    }
                }

                $completeParameters = @{
                    MemberPlan = $planEntry
                    StartedAt  = $planEntry.StartedAt
                    StopReason = 'Plan abgebrochen: keine Requests wurden angelegt oder angenommen.'
                }
                $null = Complete-GovernanceMaintenanceUpdateMember @completeParameters
                $planEntry.Status = 'Skipped'
            }

            return $planEntries
        }
    }

    foreach ($planEntry in $planEntries) {
        if (
            @(
                $planEntry.Items |
                    Where-Object {
                        [string] $_.State -in @('Missing_NoRequest', 'Stale_NoRequest')
                    }
            ).Count -gt 0
        ) {
            $creationParameters = @{
                MemberPlan     = $planEntry
                MasterTenantId = $MasterSession.TenantId
            }

            # Die Request-Erstellung ist eine Master-Graph-Operation und prüft über Assert-SessionKind ausdrücklich die
            # aktive Master-Sitzung. Sie läuft deshalb innerhalb der bereits bestehenden Master001-Sitzung; es entsteht
            # keine neue Sitzung, keine erneute Anmeldung und keine erneute PIM-Aktivierung.
            $creationSessionParameters = @{
                Session     = $MasterSession
                ScriptBlock = {
                    Invoke-GovernanceMaintenanceRequestCreation @creationParameters
                }
            }
            $null = Use-GovernanceSession @creationSessionParameters
        }
    }

    $stopAcceptance = $false

    foreach ($planEntry in $planEntries) {
        if ($stopAcceptance) {
            foreach ($item in @($planEntry.Items)) {
                if (
                    [string] $item.State -in @(
                        'Missing_PendingRequest',
                        'Stale_PendingRequest',
                        'RequestCreated'
                    )
                ) {
                    $item.State = 'AcceptanceSkipped'
                    $item.AcceptanceDecision = 'Stopped'
                    $item.AcceptanceStatus = 'Skipped'
                    $item.Reason = 'Die Annahme wurde durch [S] für den verbleibenden Update-Lauf angehalten.'
                }
            }
            continue
        }

        $needsAcceptance = @(
            $planEntry.Items |
                Where-Object {
                    [string] $_.State -in @(
                        'Missing_PendingRequest',
                        'Stale_PendingRequest',
                        'RequestCreated'
                    )
                }
        )

        if ($needsAcceptance.Count -eq 0) {
            continue
        }

        $memberOperationParameters = @{
            MasterSession               = $MasterSession
            Engine                      = $Engine
            GovernedTenantFqdn          = [string] $planEntry.MemberTenantFqdn
            AccessCapability            = 'MaintenanceRequestAcceptance'
            RoleActivationJustification = $RoleActivationJustification
            RoleActivationTicketNumber  = $RoleActivationTicketNumber
            RoleActivationTicketSystem  = $RoleActivationTicketSystem
            RenewExpiringRole           = [bool] $RenewExpiringRole
            TimeoutSeconds              = $TimeoutSeconds
            Operation                   = {
                param($memberSession)

                $acceptanceParameters = @{
                    MemberPlan          = $planEntry
                    MemberSession       = $memberSession
                    MasterTenantId      = $MasterSession.TenantId
                    TimeoutSeconds      = $TimeoutSeconds
                    SuppressConfirmation = [bool] $SkipPlanConfirmation
                }
                Invoke-GovernanceMaintenanceRequestAcceptance @acceptanceParameters
            }
        }

        try {
            $acceptance = Invoke-MemberGovernanceOperation @memberOperationParameters

            if ($null -ne $acceptance) {
                $stopAcceptance = [bool] $acceptance.Stopped
            }
        }
        catch {
            $registerParameters = @{
                ErrorRecord = $_
                Tenant      = [string] $planEntry.MemberTenantFqdn
            }
            Register-GovernanceOperationError @registerParameters
            $failureParameters = @{
                ErrorRecord      = $_
                ForbiddenMessage = $script:RequestAcceptanceForbiddenMessage
            }
            $failure = Get-GraphFailureMessage @failureParameters
            $unfinishedAcceptance = @(
                $needsAcceptance |
                    Where-Object {
                        [string] $_.State -in @(
                            'Missing_PendingRequest',
                            'Stale_PendingRequest',
                            'RequestCreated'
                        )
                    }
            )

            if ($unfinishedAcceptance.Count -eq $needsAcceptance.Count) {
                $planEntry.Error = Protect-SensitiveText -Value $failure
            }
            else {
                $planEntry.Diagnostics = [string[]] @(
                    @($planEntry.Diagnostics) +
                    @("MemberAcceptancePartialFailure: $(Protect-SensitiveText -Value $failure)")
                )
            }

            foreach ($item in $unfinishedAcceptance) {
                $failureItemParameters = @{
                    Item      = $item
                    State     = 'AcceptanceFailed'
                    Phase     = 'Member-Authentifizierung oder Annahme'
                    ErrorText = $failure
                }
                $null = Set-GovernanceMaintenanceUpdateItemFailure @failureItemParameters
                $item.AcceptanceStatus = 'Failed'
            }
        }
    }

    foreach ($planEntry in $planEntries) {
        $acceptedItems = @(
            $planEntry.Items |
                Where-Object { [string] $_.State -eq 'Accepted_Unverified' }
        )

        if ($acceptedItems.Count -eq 0) {
            $completeParameters = @{
                MemberPlan = $planEntry
                StartedAt  = $planEntry.StartedAt
            }
            $null = Complete-GovernanceMaintenanceUpdateMember @completeParameters
            continue
        }

        try {
            $verification = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                $verificationParameters = @{
                    MemberPlan     = $planEntry
                    MasterTenantId = $MasterSession.TenantId
                    TimeoutSeconds = $TimeoutSeconds
                }
                Confirm-GovernanceMaintenanceUpdate @verificationParameters
            }
            $planEntry = $verification
        }
        catch {
            $registerParameters = @{
                ErrorRecord = $_
                Tenant      = [string] $planEntry.MemberTenantFqdn
            }
            Register-GovernanceOperationError @registerParameters
            $failureParameters = @{
                ErrorRecord      = $_
                ForbiddenMessage = $script:MasterForbiddenMessage
            }
            $failure = Get-GraphFailureMessage @failureParameters

            foreach ($item in $acceptedItems) {
                $item.State = 'VerificationFailed'
                $item.Action = 'ReviewVerification'
                $item.VerificationStatus = 'Failed'
                $item.Error = Protect-SensitiveText -Value $failure
                $item.Reason = 'Die Master-Verifikation ist technisch fehlgeschlagen; der Request wurde bereits angenommen.'
                $item.Diagnostics = [string[]] @(
                    @($item.Diagnostics) +
                    @("VerificationFailed: $($item.Error)")
                )
            }
        }

        $completeParameters = @{
            MemberPlan = $planEntry
            StartedAt  = $planEntry.StartedAt
        }
        $null = Complete-GovernanceMaintenanceUpdateMember @completeParameters
    }

    return $planEntries
}

function Invoke-GovernanceMaintenanceUpdate {
    <#
    .SYNOPSIS
    Orchestriert sichtbare Option [5] vollständig aus Assessment, Planung, Request-Erstellung, Annahme und Verifikation.

    .DESCRIPTION
    Diese Master-only-Orchestrierungsfunktion nutzt den strukturierten Option-[4]-Kernel als einzige Assessmentquelle.
    Sie lädt die Konfiguration einmal für die neue, strenge Gruppenvalidierung, liest den Master-Beziehungsbestand
    höchstens einmal, erzeugt den schreibfreien, statusbewussten Plan, prüft
    dessen interne Konsistenz zwischen Items und Zählern, zeigt jedes Member- und Template-Item an, fordert vor dem
    ersten POST die Toolkit-Planbestätigung an, erstellt nur freigegebene Maintenance-Requests, authentifiziert
    ausschließlich betroffene Members mit MaintenanceRequestAcceptance, akzeptiert nur Request-IDs des Plans und prüft
    alle akzeptierten Beziehungen gebündelt im Master. Einladungen, Onboarding, Cleanup, Termination und Konfigurations-
    Schreibzugriffe werden nicht aufgerufen.

    .PARAMETER MasterSession
    Aktive Master001-Sitzung.

    .PARAMETER Engine
    Gemeinsame AzureApiEngine-Instanz.

    .PARAMETER GoverningTenantFqdn
    Primärer FQDN des Masters.

    .PARAMETER ConfigurationPath
    Pfad zur governanceRelationships.json.

    .PARAMETER GovernedTenantFqdn
    Optional genau ein ausgewählter Member-FQDN; leer bedeutet alle konfigurierten Member.

    .PARAMETER PrefetchedRelationship
    Optionaler, im Menühandler einmal gelesener Master-Beziehungsbestand aller Status. Fehlt er, liest die Funktion den
    Bestand genau einmal selbst; Assessment und Lebenszyklusindex verwenden dieselben Objekte.

    .PARAMETER RelationshipInventoryComplete
    Kennzeichnet, ob ein vorab übergebener Beziehungsbestand nachweislich vollständig paginiert gelesen wurde. Ohne
    diesen Beleg wird die UntrackedTenant-Einstufung unterdrückt, statt Vollständigkeit anzunehmen.

    .PARAMETER RelationshipInventoryIssue
    Vorhandener Diagnosetext des vorab übergebenen Beziehungsinventars; wird unverändert weitergereicht.

    .PARAMETER TimeoutSeconds
    Propagations- und Verifikationszeitlimit.

    .PARAMETER HostUi
    Optionale Host-UI für Offline-Pester-Tests.

    .PARAMETER SkipPlanConfirmation
    Nur durch explizites Confirm:$false gesetzte Automatisierungsfreigabe.

    .PARAMETER RoleActivationDurationMinutes
    Veralteter Kompatibilitätsparameter. Bei expliziter Übergabe wird ausschließlich 120 Minuten akzeptiert;
    die PIM-Aktivierung verwendet immer den zentralen Atruvia-Standard von genau zwei Stunden.
    .PARAMETER RoleActivationJustification
    PIM-Begründung.

    .PARAMETER RoleActivationTicketNumber
    Optionale Ticketnummer.

    .PARAMETER RoleActivationTicketSystem
    Optionales Ticketsystem.

    .PARAMETER RenewExpiringRole
    Erlaubt bestehende Rollenverlängerung.

    .OUTPUTS
    PSCustomObject je ausgewähltem Member im neuen additiven Update-Vertrag.

    .NOTES
    -WhatIf zeigt den Plan, nimmt keine Member-Anmeldung vor und sendet keine Graph-Schreibanforderung. Ein inkonsistenter
    Plan endet vor [F] mit Status Failed, PlanConsistent = $false und sicherer PlanConsistency-Diagnose.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object] $Engine,

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [string] $ConfigurationPath,

        [string[]] $GovernedTenantFqdn = @(),

        [AllowEmptyCollection()]
        [object[]] $PrefetchedRelationship = @(),

        [bool] $RelationshipInventoryComplete = $false,

        [string] $RelationshipInventoryIssue = '',

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds,

        [AllowNull()]
        [object] $HostUi = $null,

        [switch] $SkipPlanConfirmation,

        [ValidateRange(120, 120)]
        [int] $RoleActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [switch] $RenewExpiringRole
    )

    Assert-SessionKind -Kind Master -Operation 'Invoke-GovernanceMaintenanceUpdate'

    $configuredParameters = @{
        ConfigurationPath   = $ConfigurationPath
        GoverningTenantFqdn = $GoverningTenantFqdn
    }
    $configured = @(Get-GovernanceMaintenanceMemberMetadata @configuredParameters)
    $requested = @(
        $GovernedTenantFqdn |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            ForEach-Object { $_.Trim() } |
            Select-Object -Unique
    )

    if ($requested.Count -gt 1) {
        throw 'Die Governance-Aktualisierung unterstützt höchstens einen ausgewählten Member-FQDN.'
    }

    $selected = [System.Collections.Generic.List[object]]::new()

    if ($requested.Count -eq 0) {
        foreach ($configuredMember in $configured) {
            $selected.Add($configuredMember)
        }
    }
    else {
        foreach ($requestedFqdn in $requested) {
            $configuredMemberMatches = @(
                $configured |
                    Where-Object {
                        [string]::Equals(
                            [string] $_.MemberTenantFqdn,
                            $requestedFqdn,
                            [System.StringComparison]::OrdinalIgnoreCase
                        )
                    }
            )

            if ($configuredMemberMatches.Count -ne 1) {
                throw "Der Member '$requestedFqdn' steht nicht eindeutig in der geladenen Konfiguration."
            }

            $selected.Add($configuredMemberMatches[0])
        }
    }

    if ($selected.Count -eq 0) {
        throw 'Es ist kein konfigurierter Member für die Governance-Aktualisierung ausgewählt.'
    }

    $assessmentMembers = [System.Collections.Generic.List[object]]::new()
    $resolvedSelected = [System.Collections.Generic.List[object]]::new()

    foreach ($selectedMember in $selected) {
        $memberCopy = $selectedMember.PSObject.Copy()
        $tenantId = [string] $memberCopy.MemberTenantId

        if ([bool] $memberCopy.ConfigurationResolved -and [string]::IsNullOrWhiteSpace($tenantId)) {
            try {
                $tenantId = [string] (Resolve-GovernanceTenantId -Tenant ([string] $memberCopy.MemberTenantFqdn))
            }
            catch {
                $registerParameters = @{
                    ErrorRecord = $_
                    Tenant      = [string] $memberCopy.MemberTenantFqdn
                }
                Register-GovernanceOperationError @registerParameters
                $memberCopy.ConfigurationResolved = $false
                $memberCopy.ConfigurationError = (
                    "Die Tenant-ID konnte nicht aufgelöst werden: " +
                    (Protect-SensitiveText -Value $_.Exception.Message)
                )
                $tenantId = ''
            }
        }

        $memberCopy.MemberTenantId = $tenantId
        $memberCopy.TenantId = $tenantId
        $resolvedSelected.Add($memberCopy)

        if ([bool] $memberCopy.ConfigurationResolved) {
            $assessmentMembers.Add($memberCopy)
        }
    }

    $assessmentResults = @()
    $relationshipInventory = @()
    $relationshipInventoryComplete = $true
    $relationshipInventoryIssue = ''

    if ($assessmentMembers.Count -gt 0) {
        # Genau ein Master-Beziehungsbestand aller Status je Lauf: Assessment und Lebenszyklusindex nutzen dieselben
        # Objekte, damit beendete Beziehungen für die Zuordnung angenommener Requests verfügbar sind. Die Vollständigkeit
        # wird aus dem Paginierungsnachweis abgeleitet und nie angenommen.
        if ($PSBoundParameters.ContainsKey('PrefetchedRelationship')) {
            $relationshipInventory = @($PrefetchedRelationship | Where-Object { $null -ne $_ })
            $relationshipInventoryComplete = [bool] $RelationshipInventoryComplete
            $relationshipInventoryIssue = [string] $RelationshipInventoryIssue
        }
        else {
            $relationshipRead = Get-GovernanceCompleteGraphCollection -Uri $script:RelationshipsEndpoint
            $relationshipInventoryComplete = [bool] $relationshipRead.Complete
            $relationshipInventoryIssue = [string] $relationshipRead.Error
            $relationshipInventory = @(
                $relationshipRead.Items |
                    Where-Object {
                        $null -ne $_ -and
                        [string]::Equals(
                            [string] (Get-SafeProperty -InputObject $_ -Name 'governingTenantId'),
                            [string] $MasterSession.TenantId,
                            [System.StringComparison]::OrdinalIgnoreCase
                        )
                    }
            )
        }

        $assessmentParameters = @{
            MasterSession                 = $MasterSession
            GoverningTenantFqdn           = $GoverningTenantFqdn
            ConfigurationPath             = $ConfigurationPath
            GovernedTenantFqdn            = @(
                $assessmentMembers | ForEach-Object { [string] $_.MemberTenantFqdn }
            )
            PrefetchedMember              = $assessmentMembers.ToArray()
            PrefetchedRelationship        = $relationshipInventory
            RelationshipInventoryComplete = $relationshipInventoryComplete
            RelationshipInventoryIssue    = $relationshipInventoryIssue
        }
        $assessmentResults = @(
            Invoke-GovernanceMaintenanceAssessment @assessmentParameters
        )
    }

    $planParameters = @{
        Assessment            = $assessmentResults
        ConfiguredMember      = $resolvedSelected.ToArray()
        MasterTenantId        = $MasterSession.TenantId
        RelationshipInventory = $relationshipInventory
    }
    $memberPlans = @(New-GovernanceMaintenanceUpdatePlan @planParameters)

    $executionParameters = @{
        MemberPlan                  = $memberPlans
        MasterSession               = $MasterSession
        Engine                      = $Engine
        TimeoutSeconds              = $TimeoutSeconds
        HostUi                      = $HostUi
        SkipPlanConfirmation        = [bool] $SkipPlanConfirmation
        RoleActivationJustification = $RoleActivationJustification
        RoleActivationTicketNumber  = $RoleActivationTicketNumber
        RoleActivationTicketSystem  = $RoleActivationTicketSystem
        RenewExpiringRole           = [bool] $RenewExpiringRole
    }

    if ($WhatIfPreference) {
        $executionParameters.WhatIf = $true
    }

    return @(Invoke-GovernanceMaintenanceUpdateExecution @executionParameters)
}

function Invoke-GovernanceRelationshipComparison {
    <#
    .SYNOPSIS
    Vergleicht in Master001 rein lesend die verwalteten Templates mit aktiven Beziehungen und offenen Requests je Member.

    .DESCRIPTION
    Diese lesende Fachfunktion führt für Compare-GovernanceRelationship.ps1 (sichtbarer Menüpunkt [4]) innerhalb der aktiven
    Master001-Sitzung den vollständigen Soll-Ist-Vergleich ohne Member-Anmeldung und ohne Schreibzugriffe aus. Sie liest
    Konfiguration, Gruppen, Beziehungen, offene Requests und Master001-Templates, ruft Get-ReconciliationPlan sowie
    Write-ReconciliationReport auf und gibt je Member ein strukturiertes Vergleichsobjekt zurück.

    .PARAMETER MasterSession
    Die aktive Master001-Sitzung.

    .PARAMETER GoverningTenantFqdn
    Der FQDN des Master001-Tenants.

    .PARAMETER ConfigurationPath
    Pfad zur Konfigurationsdatei governanceRelationships.json.

    .PARAMETER GovernedTenantFqdn
    Optionale Eingrenzung auf einen oder mehrere Member-FQDNs aus der Konfiguration.

    .PARAMETER SkipMemberLimit
    Erlaubt dem rein lesenden Vergleich und der Master-only-Request-Erstellung große Membermengen. Die Begrenzung bleibt
    für Aufrufe aktiv, die mehrere Mitgliedsanmeldungen bzw. Tokens in einer langen Sitzung halten.

    .PARAMETER AssessmentContract
    Aktiviert den finalen orthogonalen Wartungsvertrag mit Eligibility, separatem Requestzustand, Datenverfügbarkeit und
    Batch-Lesen. Ohne Schalter bleibt der bestehende legacy Vergleichsvertrag unverändert.

    .PARAMETER PrefetchedRelationship
    Optionaler, bereits einmal gelesener Master-Beziehungsbestand des sichtbaren Menühandlers.

    .PARAMETER PrefetchedMember
    Optionale, bereits einmal aus Konfiguration und Tenant-Auflösung aufgebaute Member-Metadaten.

    .PARAMETER RelationshipInventoryComplete
    Kennzeichnet, ob ein vorab übergebener Beziehungsbestand nachweislich vollständig paginiert gelesen wurde. Ohne
    diesen Beleg wird die UntrackedTenant-Einstufung unterdrückt, statt Vollständigkeit anzunehmen.

    .PARAMETER RelationshipInventoryIssue
    Vorhandener Diagnosetext des vorab übergebenen Beziehungsinventars; wird unverändert weitergereicht.

    .OUTPUTS
    PSCustomObject je Member mit Member, MemberTenantId, Mode, Group, Prefix, TemplatesLoaded, Templates, Reconciliation und Error.

    .NOTES
    Ausschließlich lesende GET-Aufrufe gegen Master001; es werden weder Requests angelegt noch Beziehungen verändert.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [string] $ConfigurationPath,

        [string[]] $GovernedTenantFqdn = @(),

        [switch] $SkipMemberLimit,

        [switch] $AssessmentContract,

        [AllowEmptyCollection()]
        [object[]] $PrefetchedRelationship = @(),

        [AllowEmptyCollection()]
        [object[]] $PrefetchedMember = @(),

        [bool] $RelationshipInventoryComplete = $false,

        [string] $RelationshipInventoryIssue = ''
    )

    Assert-SessionKind -Kind Master -Operation 'Invoke-GovernanceRelationshipComparison'

    if ($AssessmentContract) {
        $assessmentParameters = @{
            MasterSession         = $MasterSession
            GoverningTenantFqdn   = $GoverningTenantFqdn
            ConfigurationPath     = $ConfigurationPath
            GovernedTenantFqdn    = $GovernedTenantFqdn
        }

        if ($PSBoundParameters.ContainsKey('PrefetchedRelationship')) {
            $assessmentParameters.PrefetchedRelationship = $PrefetchedRelationship
            $assessmentParameters.RelationshipInventoryComplete = [bool] $RelationshipInventoryComplete
            $assessmentParameters.RelationshipInventoryIssue = [string] $RelationshipInventoryIssue
        }

        if ($PSBoundParameters.ContainsKey('PrefetchedMember')) {
            $assessmentParameters.PrefetchedMember = $PrefetchedMember
        }

        return @(Invoke-GovernanceMaintenanceAssessment @assessmentParameters)
    }

    # Konfiguration und Ziel-Member vor den Graph-Abfragen auswerten.
    $configuration = Read-GovernanceConfiguration -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
    $tenantGroups = @(Get-TenantGroupList -Configuration $configuration)
    $memberFqdns = @(Get-GovernedTenantList -GovernedTenantFqdn $GovernedTenantFqdn -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn)

    if (-not $SkipMemberLimit) {
        Assert-MemberLimit -Member $memberFqdns
    }

    $plans = [System.Collections.Generic.List[object]]::new()
    $assignments = @{}

    foreach ($fqdn in $memberFqdns) {
        $memberId = [string] (Resolve-GovernanceTenantId -Tenant $fqdn)
        $assignments[$fqdn] = Resolve-MemberTenantGroup -MemberFqdn $fqdn -MemberTenantId $memberId -TenantGroup $tenantGroups -ConfigurationPath $ConfigurationPath
        $plan = Get-MemberPlan -MemberFqdn $fqdn -MemberTenantId $memberId -MasterTenantId $MasterSession.TenantId
        $plans.Add($plan)
    }

    Write-Phase -Title "PHASE 2 $($script:ConsoleDot) TEMPLATES"
    Invoke-TemplateDiscovery -Plan $plans.ToArray() -Assignment $assignments

    # Je Member Beziehungen und offene Requests lesen, Get-ReconciliationPlan berechnen und Bericht ausgeben.
    foreach ($plan in $plans) {
        if ($plan.Error -and -not $plan.TemplatesLoaded) {
            [pscustomobject]@{
                Member          = [string] $plan.MemberFqdn
                MemberTenantId  = [string] $plan.MemberTenantId
                Mode            = [string] $plan.Mode
                Group           = [string] $plan.Group
                Prefix          = [string] $plan.Prefix
                TemplatesLoaded = [bool] $plan.TemplatesLoaded
                Templates       = @($plan.Templates)
                Reconciliation  = $null
                Error           = [string] $plan.Error
            }
            continue
        }

        $relationships = @(Get-GovernanceRelationship -GovernedTenantId $plan.MemberTenantId -GoverningTenantId $MasterSession.TenantId)
        $requests = @(Get-GovernanceRequest -Kind Master -GoverningTenantId $MasterSession.TenantId -GovernedTenantId $plan.MemberTenantId -PendingOnly)
        $reconciliation = Get-ReconciliationPlan -Template @($plan.Templates) -KnownTemplate @($plan.KnownTemplates) -Relationship $relationships -Request $requests

        Write-Phase -Title 'ABGLEICH' -Kind Step
        Write-ReconciliationReport -Member $plan.MemberFqdn -Reconciliation $reconciliation -TemplatesLoaded ([bool] $plan.TemplatesLoaded)

        [pscustomobject]@{
            Member          = [string] $plan.MemberFqdn
            MemberTenantId  = [string] $plan.MemberTenantId
            Mode            = [string] $plan.Mode
            Group           = [string] $plan.Group
            Prefix          = [string] $plan.Prefix
            TemplatesLoaded = [bool] $plan.TemplatesLoaded
            Templates       = @($plan.Templates)
            Reconciliation  = $reconciliation
            Error           = [string] $plan.Error
        }
    }
}

function Invoke-StandaloneRequestCreation {
    <#
    .SYNOPSIS
    Ermittelt in Master001 fehlende oder veraltete Templates (Missing, Stale) und legt die Governance Requests an.

    .DESCRIPTION
    Diese zustandsändernde Fachfunktion bedient New-GovernanceRelationshipRequest.ps1 (historische Direktaktion 6) innerhalb der
    aktiven Master001-Sitzung. Sie führt den Abgleich über Invoke-GovernanceRelationshipComparison aus, prüft bei
    Membern ohne aktive Beziehung das Vorliegen einer gültigen Einladung, beachtet -WhatIf sowie ShouldProcess und ruft
    für die eigentliche Request-Erstellung ausschließlich Invoke-RequestCreation (und damit New-GovernanceRequest) auf.

    .PARAMETER MasterSession
    Die aktive Master001-Sitzung.

    .PARAMETER GoverningTenantFqdn
    Der FQDN des Master001-Tenants.

    .PARAMETER ConfigurationPath
    Pfad zur Konfigurationsdatei governanceRelationships.json.

    .PARAMETER GovernedTenantFqdn
    Optionale Eingrenzung auf einen oder mehrere Member-FQDNs.

    .OUTPUTS
    PSCustomObject je Member mit unveränderten Legacyfeldern (Member, Status, Sent, Current, Pending, Orphans, Empty,
    Message) sowie expliziten Zählern Missing, Stale, ExistingPending, RequestsRequired, RequestsCreated,
    RequestsFailed, RequestsStillPending und ProcessingFailed.

    .NOTES
    Erfordert keine Member-Anmeldung, da das Anlegen von Governance Requests ausschließlich in Master001 stattfindet.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [string] $ConfigurationPath,

        [string[]] $GovernedTenantFqdn = @()
    )

    Assert-SessionKind -Kind Master -Operation 'Invoke-StandaloneRequestCreation'

    $comparisons = @(
        Invoke-GovernanceRelationshipComparison -MasterSession $MasterSession -GoverningTenantFqdn $GoverningTenantFqdn -ConfigurationPath $ConfigurationPath -GovernedTenantFqdn $GovernedTenantFqdn -SkipMemberLimit
    )

    # Je verglichenem Member prüfen, ob Requests anzulegen sind, und unter Beachtung von -WhatIf ausführen.
    foreach ($item in $comparisons) {
        if ($item.Error -or $null -eq $item.Reconciliation) {
            [pscustomobject]@{
                Member               = $item.Member
                Status               = 'Failed'
                Sent                 = @()
                Current              = 0
                Pending              = 0
                Orphans              = 0
                Empty                = 0
                Missing              = 0
                Stale                = 0
                ExistingPending      = 0
                RequestsRequired     = 0
                RequestsCreated      = 0
                RequestsFailed       = 0
                RequestsStillPending = 0
                ProcessingFailed     = $true
                Message              = [string] $item.Error
            }
            continue
        }

        $reconciliation = $item.Reconciliation
        $work = @($reconciliation.Work)
        $missingCount = @($reconciliation.Missing).Count
        $staleCount = @($reconciliation.Stale).Count
        $currentCount = @($reconciliation.Current).Count
        $pendingCount = @($reconciliation.PendingRequest).Count
        $orphanCount = @($reconciliation.Orphan).Count
        $emptyCount = @($reconciliation.Empty).Count

        if ($work.Count -eq 0) {
            $status = if ($pendingCount -gt 0) { 'Pending' } else { 'Ready' }
            $msg = if ($pendingCount -gt 0) {
                "Für $pendingCount Template(s) liegt bereits ein offener Request vor; es wurde kein weiterer angelegt."
            }
            else {
                'Keine fehlenden oder veralteten Templates (Missing oder Stale); es ist kein Request anzulegen.'
            }
            Write-Log -Symbol Info -Message "$($item.Member): $msg"
            [pscustomobject]@{
                Member               = $item.Member
                Status               = $status
                Sent                 = @()
                Current              = $currentCount
                Pending              = $pendingCount
                Orphans              = $orphanCount
                Empty                = $emptyCount
                Missing              = $missingCount
                Stale                = $staleCount
                ExistingPending      = $pendingCount
                RequestsRequired     = 0
                RequestsCreated      = 0
                RequestsFailed       = 0
                RequestsStillPending = $pendingCount
                ProcessingFailed     = $false
                Message              = $msg
            }
            continue
        }

        # Bei einem Member im Modus onboarding muss in Master001 eine gültige Einladung vorliegen.
        if ($item.Mode -eq 'onboarding') {
            $validInvitations = @(
                Get-GovernanceInvitation -GoverningTenantId $MasterSession.TenantId -GovernedTenantId $item.MemberTenantId -ValidOnly
            )

            if ($validInvitations.Count -eq 0) {
                $missingInviteMsg = (
                    "Für '$($item.Member)' besteht weder eine aktive Beziehung noch eine gültige Governance-Einladung im " +
                    'Master. Bitte zuerst das Onboarding (Drei-Wege-Handshake) ausführen.'
                )
                Write-Log -Level WARN -Message $missingInviteMsg
                [pscustomobject]@{
                    Member               = $item.Member
                    Status               = 'Failed'
                    Sent                 = @()
                    Current              = $currentCount
                    Pending              = $pendingCount
                    Orphans              = $orphanCount
                    Empty                = $emptyCount
                    Missing              = $missingCount
                    Stale                = $staleCount
                    ExistingPending      = $pendingCount
                    RequestsRequired     = $work.Count
                    RequestsCreated      = 0
                    RequestsFailed       = $work.Count
                    RequestsStillPending = $pendingCount
                    ProcessingFailed     = $true
                    Message              = $missingInviteMsg
                }
                continue
            }
        }

        if ($WhatIfPreference -or -not $PSCmdlet.ShouldProcess($item.Member, "$($work.Count) Governance Request(s) in Master $GoverningTenantFqdn anlegen")) {
            Write-Log -Message "WhatIf: $($item.Member): $($work.Count) Request(s) würden im Master angelegt; es wird nichts gesendet."
            [pscustomobject]@{
                Member               = $item.Member
                Status               = 'Planned'
                Sent                 = @()
                Current              = $currentCount
                Pending              = $pendingCount
                Orphans              = $orphanCount
                Empty                = $emptyCount
                Missing              = $missingCount
                Stale                = $staleCount
                ExistingPending      = $pendingCount
                RequestsRequired     = $work.Count
                RequestsCreated      = 0
                RequestsFailed       = 0
                RequestsStillPending = $pendingCount
                ProcessingFailed     = $false
                Message              = "WhatIf: $($work.Count) Request(s) geplant."
            }
            continue
        }

        $null = Assert-SessionLifetime -Session $MasterSession -MinimumMinutes $script:Phase2MinimumMinutes
        Write-Phase -Title 'REQUESTS' -Kind Step
        $creation = Invoke-RequestCreation -Work $work -MasterTenantId $MasterSession.TenantId -MemberTenantId $item.MemberTenantId -MemberFqdn $item.Member
        $problems = @($creation.Problems)
        $createdCount = @($creation.Sent).Count
        $pendingCreatedCount = @(
            $creation.Sent | Where-Object {
                [string]::Equals(
                    [string] (Get-SafeProperty -InputObject (Get-SafeProperty -InputObject $_ -Name 'Request') -Name 'Status'),
                    'pending',
                    [System.StringComparison]::OrdinalIgnoreCase
                )
            }
        ).Count
        $requestsFailed = [int] (Get-SafeProperty -InputObject $creation -Name 'FailedCount' -Default 0)
        $stillPendingCount = $pendingCount + $pendingCreatedCount
        $finalStatus = if ($problems.Count -gt 0 -or $requestsFailed -gt 0) {
            'Failed'
        }
        elseif ($stillPendingCount -gt 0) {
            'Pending'
        }
        else {
            'Ready'
        }
        $finalMessage = if ($problems.Count -gt 0) {
            $problems -join ' '
        }
        else {
            "$createdCount Request(s) für '$($item.Member)' im Master angelegt."
        }

        [pscustomobject]@{
            Member               = $item.Member
            Status               = $finalStatus
            Sent                 = @($creation.Sent)
            Current              = $currentCount + [int] $creation.Current
            Pending              = $pendingCount + $createdCount
            Orphans              = $orphanCount
            Empty                = $emptyCount
            Missing              = $missingCount
            Stale                = $staleCount
            ExistingPending      = $pendingCount
            RequestsRequired     = $work.Count
            RequestsCreated      = $createdCount
            RequestsFailed       = $requestsFailed
            RequestsStillPending = $stillPendingCount
            ProcessingFailed     = $problems.Count -gt 0 -or $requestsFailed -gt 0
            Message              = $finalMessage
        }
    }
}

function Invoke-StandaloneRequestAcceptance {
    <#
    .SYNOPSIS
    Nimmt offene Governance Requests im Member-Tenant an und prüft in Master001, dass die Beziehungen aktiv sind.

    .DESCRIPTION
    Diese zustandsändernde Fachfunktion bedient Approve-GovernanceRelationshipRequest.ps1 (historische Direktaktion 7) innerhalb der
    aktiven Member-Sitzung. Sie ermittelt die zugehörigen Template-Namen aus Master001, liest offene Requests im Member
    (Get-GovernanceRequest -Kind Member -PendingOnly), zeigt je Request den Snapshot und fragt einzeln über
    Invoke-RequestAcceptance -> Approve-GovernanceRequest (ConfirmImpact High) nach. Für jeden angenommenen Request
    prüft sie anschließend in der Master001-Sitzung über Confirm-AcceptedRelationship mit Backoff den Status active.

    .PARAMETER MemberSession
    Die aktive, rollenbereite Member-Sitzung.

    .PARAMETER MasterSession
    Die angemeldete Master001-Sitzung für Template-Auflösung und anschließende Beziehungsprüfung.

    .PARAMETER ConfigurationPath
    Optionaler Pfad zu governanceRelationships.json zur Eingrenzung auf die verwalteten Templates der Gruppe.

    .PARAMETER TimeoutSeconds
    Maximale Wartezeit in Sekunden für Propagationsprüfungen.

    .OUTPUTS
    PSCustomObject mit Member, Status, Accepted, Verified, Unverified, Pending, Message sowie expliziten Zählern
    RequestsFound, RequestsAccepted, RequestsSkipped, RequestAcceptanceFailed, RelationshipsVerified,
    RelationshipVerificationFailed, RequestsStillPending und ProcessingFailed.

    .NOTES
    Bewahrt das exakt identische Bestätigungs- und Verifikationsverhalten (ConfirmImpact High + Master-Prüfung) wie Invoke-MemberPhase2.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [object] $MemberSession,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [string] $ConfigurationPath = '',

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-ActiveSession -Session $MemberSession
    Assert-SessionKind -Kind Member -Operation 'Invoke-StandaloneRequestAcceptance'

    $memberFqdn = [string] $MemberSession.TenantFqdn
    $memberId = [string] $MemberSession.TenantId
    $masterId = [string] $MasterSession.TenantId

    # Bekannte Templates aus Master001 laden, damit Request-Snapshots mit korrektem Template-Anzeigenamen dargestellt werden.
    $templateById = @{}
    $templates = @(
        Use-GovernanceSession -Session $MasterSession -ScriptBlock {
            if ($ConfigurationPath) {
                Get-MasterGovernanceTemplate -GovernedTenantFqdn $memberFqdn -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $MasterSession.TenantFqdn
            }
            else {
                Get-MasterGovernanceTemplate -GoverningTenantFqdn $MasterSession.TenantFqdn
            }
        }
    )

    foreach ($tpl in $templates) {
        if ($null -ne $tpl -and $tpl.Id) {
            $templateById[[string] $tpl.Id] = $tpl
        }
    }

    # Offene Requests im Member-Tenant lesen.
    try {
        $openRequests = @(
            Get-GovernanceRequest -Kind Member -GoverningTenantId $masterId -GovernedTenantId $memberId -PendingOnly
        )
    }
    catch {
        Add-GovernanceOperationErrorContext -ErrorRecord $_ -Operation 'Governance-Requests im Member lesen' -Tenant $memberFqdn -MemberTenantId $memberId -TokenMetadata (Get-GovernanceTokenMetadata -Session $MemberSession)
        $_.Exception.Data['GovernanceFriendlyMessage'] = (
            'Die offenen Governance Requests konnten im Member nicht gelesen werden: ' +
            (Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:RequestAcceptanceForbiddenMessage)
        )
        Register-GovernanceOperationError -ErrorRecord $_ -Tenant $memberFqdn
        throw
    }

    if ($openRequests.Count -eq 0) {
        Write-Log -Symbol Done -Message "${memberFqdn}: Es liegen keine offenen Governance Requests zur Annahme vor."
        return [pscustomobject]@{
            Member                         = $memberFqdn
            Status                         = 'Ready'
            Accepted                       = @()
            Verified                       = @()
            Unverified                     = @()
            Pending                        = 0
            RequestsFound                  = 0
            RequestsAccepted               = 0
            RequestsSkipped                = 0
            RequestAcceptanceFailed        = 0
            RelationshipsVerified          = 0
            RelationshipVerificationFailed = 0
            RequestsStillPending           = 0
            ProcessingFailed               = $false
            Message                        = 'Keine offenen Governance Requests vorhanden.'
        }
    }

    # Gefundene offene Requests in das Eingabeformat von Invoke-RequestAcceptance überführen.
    $sentEntries = @(
        foreach ($openReq in $openRequests) {
            $policyId = [string] $openReq.PolicyId

            if ($ConfigurationPath -and -not $templateById.ContainsKey($policyId)) {
                continue
            }

            $matchedTemplate = if ($templateById.ContainsKey($policyId)) {
                $templateById[$policyId]
            }
            else {
                [pscustomobject]@{
                    Id          = $policyId
                    DisplayName = $policyId
                    Version     = $openReq.Version
                }
            }

            [pscustomobject]@{
                Template  = $matchedTemplate
                Kind      = 'PendingRequest'
                RequestId = [string] $openReq.Id
                Request   = $openReq
            }
        }
    )

    if ($sentEntries.Count -eq 0) {
        Write-Log -Symbol Info -Message "${memberFqdn}: Keine offenen Requests für verwaltete Templates dieser Tenant-Gruppe."
        return [pscustomobject]@{
            Member                         = $memberFqdn
            Status                         = 'Ready'
            Accepted                       = @()
            Verified                       = @()
            Unverified                     = @()
            Pending                        = 0
            RequestsFound                  = $openRequests.Count
            RequestsAccepted               = 0
            RequestsSkipped                = 0
            RequestAcceptanceFailed        = 0
            RelationshipsVerified          = 0
            RelationshipVerificationFailed = 0
            RequestsStillPending           = $openRequests.Count
            ProcessingFailed               = $false
            Message                        = 'Keine passenden offenen Governance Requests für diese Gruppe.'
        }
    }

    if ($WhatIfPreference) {
        Write-Log -Message "WhatIf: ${memberFqdn}: $($sentEntries.Count) offene(r) Request(s) würden angezeigt, angenommen und im Master geprüft."
        return [pscustomobject]@{
            Member                         = $memberFqdn
            Status                         = 'Planned'
            Accepted                       = @()
            Verified                       = @()
            Unverified                     = @()
            Pending                        = $sentEntries.Count
            RequestsFound                  = $openRequests.Count
            RequestsAccepted               = 0
            RequestsSkipped                = 0
            RequestAcceptanceFailed        = 0
            RelationshipsVerified          = 0
            RelationshipVerificationFailed = 0
            RequestsStillPending           = $openRequests.Count
            ProcessingFailed               = $false
            Message                        = "WhatIf: $($sentEntries.Count) offene(r) Request(s) zur Annahme geplant."
        }
    }

    # Restlaufzeit beider Sitzungen sicherstellen, Requests im Member annehmen und anschließend in Master001 verifizieren.
    $null = Assert-SessionLifetime -Session $MemberSession -MinimumMinutes $script:Phase2MinimumMinutes
    $null = Assert-SessionLifetime -Session $MasterSession -MinimumMinutes $script:Phase2MinimumMinutes

    Write-Phase -Title 'ANNAHME' -Kind Step
    $acceptance = Invoke-RequestAcceptance -Sent $sentEntries -MasterTenantId $masterId -MemberTenantId $memberId -MemberFqdn $memberFqdn -TimeoutSeconds $TimeoutSeconds
    $acceptedList = @($acceptance.Accepted)
    $skippedList = @($acceptance.Skipped)
    $failedList = @($acceptance.Failed)
    $problems = [System.Collections.Generic.List[string]]::new()

    foreach ($prob in @($acceptance.Problems)) {
        $problems.Add([string] $prob)
    }

    $verifiedList = @()
    $unverifiedList = @()

    if ($acceptedList.Count -gt 0) {
        Write-Phase -Title 'PRÜFUNG' -Kind Step
        $confirmation = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
            Confirm-AcceptedRelationship -Accepted $acceptedList -MasterTenantId $masterId -MemberTenantId $memberId -TimeoutSeconds $TimeoutSeconds
        }
        $verifiedList = @($confirmation.Verified)
        $unverifiedList = @($confirmation.Unverified)

        foreach ($entry in $verifiedList) {
            Write-Log -Symbol Done -Indent 2 -Message (
                "${memberFqdn}: Beziehung zum Template '$($entry.Template.DisplayName)' ist aktiv (Version " +
                "$(Get-VersionText -Value $entry.ExpectedVersion))."
            )
        }

        foreach ($entry in $unverifiedList) {
            $problems.Add(
                "Die Beziehung zum Template '$($entry.Template.DisplayName)' ist nach $TimeoutSeconds Sekunden nicht " +
                "aktiv mit der Version $(Get-VersionText -Value $entry.ExpectedVersion) sichtbar (Propagation-Timeout)."
            )
        }
    }

    $stillPending = [Math]::Max(0, $openRequests.Count - $acceptedList.Count)
    $processingFailed = $failedList.Count -gt 0 -or $unverifiedList.Count -gt 0
    $status = if ($processingFailed) {
        'Failed'
    }
    elseif ($stillPending -gt 0) {
        'Pending'
    }
    else {
        'Ready'
    }
    $message = if ($processingFailed) {
        $problems -join ' '
    }
    elseif ($stillPending -gt 0) {
        "$($verifiedList.Count) Beziehung(en) bestätigt; $stillPending Governance Request(s) bleiben zur späteren Annahme offen."
    }
    else {
        "$($verifiedList.Count) Beziehung(en) angenommen und im Master als aktiv bestätigt."
    }

    return [pscustomobject]@{
        Member                         = $memberFqdn
        Status                         = $status
        Accepted                       = $acceptedList
        Verified                       = $verifiedList
        Unverified                     = $unverifiedList
        Pending                        = [int] $acceptance.Pending
        RequestsFound                  = $openRequests.Count
        RequestsAccepted               = $acceptedList.Count
        RequestsSkipped                = $skippedList.Count
        RequestAcceptanceFailed        = $failedList.Count
        RelationshipsVerified          = $verifiedList.Count
        RelationshipVerificationFailed = $unverifiedList.Count
        RequestsStillPending           = $stillPending
        ProcessingFailed               = $processingFailed
        Message                        = $message
    }
}

# ---------------------------------------------------------------------------
# Ergebnisobjekte und End-to-End-Orchestrierung (Phase 1, Phase 2 und Batch)
# ---------------------------------------------------------------------------

function New-Phase2Result {
    <#
    .SYNOPSIS
    Erstellt das normierte Ergebnisobjekt von Phase 2 für einen Member-Tenant mit allen Zählwerten.

    .DESCRIPTION
    Diese Fabrikmethode fasst am Ende von Invoke-MemberPhase2 Status, Meldung sowie sämtliche Beziehungs- und
    Beendigungszähler zusammen. Sie arbeitet rein im Arbeitsspeicher ohne Microsoft-Graph-Aufruf und verändert keinen
    Tenant-Zustand.

    .PARAMETER Status
    Der Abschlussstatus von Phase 2: Ready, Pending, Failed oder Planned.

    .PARAMETER Message
    Die zusammenfassende Status- oder Fehlermeldung.

    .PARAMETER Count
    Wörterbuch mit den Zählwerten Created, Renewed, Current, Pending, Orphans, Empty und den Terminated-Feldern.

    .OUTPUTS
    PSCustomObject mit Status, Message und allen zehn numerischen Zählfeldern.

    .NOTES
    Wird von Invoke-MemberPhase1 und Invoke-MemberWorkflow in New-MemberResult übernommen.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Ready', 'Pending', 'Failed', 'Planned')]
        [string] $Status,

        [Parameter(Mandatory)]
        [string] $Message,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Count
    )

    return [pscustomobject]@{
        Status              = $Status
        Message             = $Message
        Created             = [int] $Count.Created
        Renewed             = [int] $Count.Renewed
        Current             = [int] $Count.Current
        Pending             = [int] $Count.Pending
        Orphans             = [int] $Count.Orphans
        Empty               = [int] $Count.Empty
        Terminated          = [int] (Get-SafeProperty -InputObject $Count -Name 'Terminated' -Default 0)
        TerminationFailed   = [int] (Get-SafeProperty -InputObject $Count -Name 'TerminationFailed' -Default 0)
        TerminationSkipped  = [int] (Get-SafeProperty -InputObject $Count -Name 'TerminationSkipped' -Default 0)
        TerminationDeclined = [int] (Get-SafeProperty -InputObject $Count -Name 'TerminationDeclined' -Default 0)
    }
}

function Invoke-MemberPhase2 {
    <#
    .SYNOPSIS
    Führt Phase 2 (Abgleich, Request-Erstellung, Annahme, Prüfung und zuletzt Beenden) in der offenen Member-Sitzung aus.

    .DESCRIPTION
    Diese Orchestrierungsfunktion wird ausschließlich aus Invoke-MemberPhase1 innerhalb der aktiven Member-Sitzung
    aufgerufen, wenn verwaltete Templates oder geladene Master001-Templates vorliegen. Sie liest Beziehungen und offene
    Requests in Master001, erstellt den Abgleich, legt für Missing und Stale Requests in Master001 an, nimmt sie im
    Member an, prüft ihre Aktivierung in Master001 und ruft erst ganz am Ende bei vorhandenen Orphan- oder
    Empty-Kandidaten Invoke-TerminationPhase auf.

    .PARAMETER MemberSession
    Die aktuell aktive Member-Sitzung.

    .PARAMETER MasterSession
    Die angemeldete Master001-Sitzung für verschachtelte Lese-, Request- und Prüfschritte.

    .PARAMETER Plan
    Der vorbereitete Member-Plan aus Get-MemberPlan und Invoke-TemplateDiscovery.

    .PARAMETER TimeoutSeconds
    Zeitlimit in Sekunden für Propagations- und Aktivierungswartezeiten.

    .PARAMETER RoleActivationDurationMinutes
    Veralteter Kompatibilitätsparameter. Bei expliziter Übergabe wird ausschließlich 120 Minuten akzeptiert;
    die PIM-Aktivierung verwendet immer den zentralen Atruvia-Standard von genau zwei Stunden.
    .PARAMETER RoleActivationJustification
    Begründungstext für eine PIM-Aktivierung in der Beendigungsphase.

    .PARAMETER RoleActivationTicketNumber
    Optionale Ticketnummer für die Beendigungsphase.

    .PARAMETER RoleActivationTicketSystem
    Optionales Ticketsystem für die Beendigungsphase.

    .PARAMETER RenewExpiringRole
    Erlaubt das Erneuern einer bald ablaufenden Beendigungsrolle in Invoke-TerminationPhase.

    .OUTPUTS
    PSCustomObject aus New-Phase2Result oder $null, wenn mangels Konfiguration keine Template-Daten vorliegen.

    .NOTES
    Bestehende PendingRequest-Einträge werden nicht neu angelegt. Der End-to-End-Ablauf führt sie in derselben
    bestätigten Annahme- und Verifikationsschleife wie neu erstellte Requests; lediglich die verbleibenden Pending-
    Zähler führen zu Status Pending, nicht zu Failed.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MemberSession,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds,

        [ValidateRange(120, 120)]
        [int] $RoleActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [switch] $RenewExpiringRole
    )

    Assert-ActiveSession -Session $MemberSession

    $managed = @(Get-SafeArray -InputObject $Plan -Name 'Templates')
    $knownTemplates = @(Get-SafeArray -InputObject $Plan -Name 'KnownTemplates')
    $templatesLoaded = [bool] (
        Get-SafeProperty -InputObject $Plan -Name 'TemplatesLoaded' -Default ($managed.Count -gt 0 -or $knownTemplates.Count -gt 0)
    )

    if ($managed.Count -eq 0 -and -not $templatesLoaded) {
        return $null
    }

    $memberFqdn = [string] $MemberSession.TenantFqdn
    $memberId = [string] $MemberSession.TenantId
    $masterId = [string] $MasterSession.TenantId
    $problems = [System.Collections.Generic.List[string]]::new()
    $totals = [ordered]@{
        Created = 0; Renewed = 0; Current = 0; Pending = 0; Orphans = 0; Empty = 0
        Terminated = 0; TerminationFailed = 0; TerminationSkipped = 0; TerminationDeclined = 0
    }

    Write-Log -OperationalDetail -Message "${memberFqdn}: Phase 2 (Abgleich, Request und Annahme) mit $($managed.Count) verwalteten Templates."

    # Beziehungen und offene Requests des Members in Master001 lesen und Soll-Ist-Abgleich erstellen.
    try {
        $read = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
            [pscustomobject]@{
                Relationship = @(Get-GovernanceRelationship -GovernedTenantId $memberId -GoverningTenantId $masterId)
                Request      = @(Get-GovernanceRequest -Kind Master -GoverningTenantId $masterId -GovernedTenantId $memberId -PendingOnly)
            }
        }
    }
    catch {
        Register-GovernanceOperationError -ErrorRecord $_ -Tenant $memberFqdn
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage

        throw "Die Beziehungen und offenen Requests des Members konnten im Master nicht gelesen werden: $failure"
    }

    $reconciliationParameters = @{
        Template      = $managed
        KnownTemplate = $knownTemplates
        Relationship  = @($read.Relationship)
        Request       = @($read.Request)
    }
    $reconciliation = Get-ReconciliationPlan @reconciliationParameters
    Write-Phase -Title 'ABGLEICH' -Kind Step
    Write-ReconciliationReport -Member $memberFqdn -Reconciliation $reconciliation -TemplatesLoaded $templatesLoaded

    $work = @($reconciliation.Work)
    $initialCandidates = @(Get-TerminationCandidate -Reconciliation $reconciliation -TemplatesLoaded $templatesLoaded)
    $totals.Current = @($reconciliation.Current).Count
    $totals.Pending = @($reconciliation.PendingRequest).Count
    $totals.Orphans = @($reconciliation.Orphan).Count
    $totals.Empty = @($reconciliation.Empty).Count
    $existingPendingSent = @(
        foreach ($pendingEntry in @($reconciliation.PendingRequest)) {
            [pscustomobject]@{
                Template  = $pendingEntry.Template
                Kind      = [string] (Get-SafeProperty -InputObject $pendingEntry -Name 'Kind' -Default 'PendingRequest')
                RequestId = [string] $pendingEntry.Request.Id
                Request   = $pendingEntry.Request
            }
        }
    )

    if ($existingPendingSent.Count -gt 0) {
        Write-Log -Symbol Info -Message (
            "${memberFqdn}: $($existingPendingSent.Count) bestehende offene Governance Request(s) werden nicht erneut " +
            'angelegt, sondern im bestehenden Annahmeablauf separat bestätigt.'
        )
    }

    # Vorschau unter -WhatIf ausgeben, ohne Schreibaufrufe oder interaktive Rückfragen auszuführen.
    if ($WhatIfPreference) {
        if ($work.Count -eq 0 -and $existingPendingSent.Count -eq 0) {
            Write-Log -Message "WhatIf: ${memberFqdn}: Es ist kein Request zu senden."
        }
        elseif ($work.Count -gt 0) {
            Write-Log -Message "WhatIf: ${memberFqdn}: $($work.Count) Request(s) würden im Master angelegt; es wird nichts gesendet:"

            foreach ($item in $work) {
                Write-Log -Message (
                    "WhatIf:   POST $($script:BetaRequestsEndpoint) mit governedTenantId $memberId und " +
                    "governancePolicyTemplate@odata.bind $($script:BetaPolicyTemplatesEndpoint)/$($item.Template.Id) " +
                    "(Template '$($item.Template.DisplayName)', Version $(Get-VersionText -Value $item.Template.Version), " +
                    "$($item.Kind))."
                )
            }

            Write-Log -Message (
                'WhatIf:   Danach würde jeder Request im Member angenommen (PATCH status = accepted; mit Rückfrage je ' +
                'Request, außer mit -Confirm:$false) und die Beziehung im Master bis zum Status active geprüft.'
            )
        }
        else {
            Write-Log -Message (
                "WhatIf: ${memberFqdn}: $($existingPendingSent.Count) bestehende offene Request(s) würden im Member " +
                'angezeigt und einzeln bestätigt, ohne neue Requests anzulegen.'
            )
        }

        if ($initialCandidates.Count -gt 0) {
            $whatIfTerminationParameters = @{
                MemberSession               = $MemberSession
                MasterSession               = $MasterSession
                Plan                        = $Plan
                InitialCandidates           = $initialCandidates
                PlannedNewCount             = @($reconciliation.Missing).Count
                RoleActivationJustification = $RoleActivationJustification
                RoleActivationTicketNumber  = $RoleActivationTicketNumber
                RoleActivationTicketSystem  = $RoleActivationTicketSystem
                RenewExpiringRole           = $RenewExpiringRole
                TimeoutSeconds              = $TimeoutSeconds
            }

            $null = Invoke-TerminationPhase @whatIfTerminationParameters
        }

        $summary = Format-Phase2Count -Count $totals

        if ($problems.Count -gt 0) {
            $message = 'Phase 2 unvollständig: ' + ($problems -join ' ') + " ($summary)"
            $status = 'Failed'
        }
        elseif ($work.Count -gt 0 -or $existingPendingSent.Count -gt 0) {
            $message = if ($existingPendingSent.Count -eq 0) {
                "WhatIf (Phase 2): $($work.Count) Request(s) würden angelegt und angenommen; es wurde nichts gesendet ($summary)."
            }
            else {
                (
                    "WhatIf (Phase 2): $($work.Count) neue und $($existingPendingSent.Count) bestehende Request(s) würden " +
                    "angezeigt und angenommen; es wurde nichts gesendet ($summary)."
                )
            }
            $status = 'Planned'
        }
        else {
            $message = "Phase 2 (WhatIf): Es ist nichts zu senden ($summary)."
            $status = 'Ready'
        }

        return New-Phase2Result -Status $status -Message $message -Count $totals
    }

    # Für Missing und Stale Sitzungslaufzeiten prüfen, Requests anlegen, im Member annehmen und in Master001 verifizieren.
    $renewedRelationshipIds = [System.Collections.Generic.List[string]]::new()
    $renewedPolicyIds = [System.Collections.Generic.List[string]]::new()
    $acceptanceStopped = $false
    $canWrite = $work.Count -gt 0
    $canProcessAcceptance = $canWrite -or $existingPendingSent.Count -gt 0
    $sent = @($existingPendingSent)

    if ($canProcessAcceptance) {
        try {
            $null = Assert-SessionLifetime -Session $MemberSession -MinimumMinutes $script:Phase2MinimumMinutes
            $null = Assert-SessionLifetime -Session $MasterSession -MinimumMinutes $script:Phase2MinimumMinutes
        }
        catch {
            $notProcessed = if ($existingPendingSent.Count -gt 0) {
                'Es wurde kein Request angelegt oder angenommen.'
            }
            else {
                'Es wurde kein Request angelegt.'
            }
            $problems.Add("$($_.Exception.Message) $notProcessed")
            $canWrite = $false
            $canProcessAcceptance = $false
            $sent = @()
        }
    }

    if ($canProcessAcceptance) {
        if ($canWrite) {
        $creationParameters = @{
            Work           = $work
            MasterTenantId = $masterId
            MemberTenantId = $memberId
            MemberFqdn     = $memberFqdn
        }
        Write-Phase -Title 'REQUESTS' -Kind Step
        $creation = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
            Invoke-RequestCreation @creationParameters
        }
        $totals.Current = $totals.Current + $creation.Current

        foreach ($problem in @($creation.Problems)) {
            $problems.Add([string] $problem)
        }

        $sent = @($sent) + @($creation.Sent)
        }

        if ($sent.Count -gt 0) {
            $acceptanceParameters = @{
                Sent           = $sent
                MasterTenantId = $masterId
                MemberTenantId = $memberId
                MemberFqdn     = $memberFqdn
                TimeoutSeconds = $TimeoutSeconds
            }
            Write-Phase -Title 'ANNAHME' -Kind Step
            $acceptance = Invoke-RequestAcceptance @acceptanceParameters
            $totals.Pending = [int] $acceptance.Pending
            $acceptanceStopped = [bool] (Get-SafeProperty -InputObject $acceptance -Name 'Stopped' -Default $false)

            foreach ($problem in @($acceptance.Problems)) {
                $problems.Add([string] $problem)
            }

            $accepted = @($acceptance.Accepted)
            $verified = @()
            $unverified = @()

            foreach ($acceptedEntry in $accepted) {
                $acceptedPolicyId = [string] $acceptedEntry.Template.Id

                if ($acceptedPolicyId) {
                    $renewedPolicyIds.Add($acceptedPolicyId)
                }

                $workMatch = $work |
                    Where-Object { [string] $_.Template.Id -eq $acceptedPolicyId -and $null -ne $_.Relationship } |
                    Select-Object -First 1

                if ($null -ne $workMatch) {
                    $existingRelId = [string] (Get-SafeProperty -InputObject $workMatch.Relationship -Name 'id')

                    if ($existingRelId) {
                        $renewedRelationshipIds.Add($existingRelId)
                    }
                }
            }

            if ($accepted.Count -gt 0) {
                $confirmParameters = @{
                    Accepted       = $accepted
                    MasterTenantId = $masterId
                    MemberTenantId = $memberId
                    TimeoutSeconds = $TimeoutSeconds
                }

                Write-Phase -Title 'PRÜFUNG' -Kind Step

                try {
                    $confirmation = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                        Confirm-AcceptedRelationship @confirmParameters
                    }
                    $verified = @($confirmation.Verified)
                    $unverified = @($confirmation.Unverified)
                }
                catch {
                    $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
                    $problems.Add(
                        "Die Beziehungen konnten im Master nicht geprüft werden: $failure $($accepted.Count) angenommene(r) " +
                        'Request(s) sind unbestätigt.'
                    )
                }
            }

            $verifiedPosition = 0

            foreach ($entry in $verified) {
                $verifiedPosition++

                if ($entry.Kind -eq 'Stale') {
                    $totals.Renewed = $totals.Renewed + 1
                    $kindText = ''
                }
                else {
                    $totals.Created = $totals.Created + 1
                    $kindText = ", $($entry.Kind)"
                }

                $verifiedParameters = @{
                    Symbol  = 'Done'
                    Indent  = 2
                    Counter = "Template $verifiedPosition von $($verified.Count)"
                    Message = (
                        "${memberFqdn}: Beziehung zum Template '$($entry.Template.DisplayName)' ist aktiv (Version " +
                        "$(Get-VersionText -Value $entry.ExpectedVersion)$kindText)."
                    )
                }
                Write-Log @verifiedParameters
            }

            foreach ($entry in $unverified) {
                $problems.Add(
                    "Die Beziehung zum Template '$($entry.Template.DisplayName)' ist nach $TimeoutSeconds Sekunden nicht " +
                    "aktiv mit der Version $(Get-VersionText -Value $entry.ExpectedVersion) sichtbar " +
                    '(Propagation-Timeout); der Request wurde angenommen.'
                )
            }
        }
    }

    # Zuletzt Phase BEENDEN für verwaiste und leere Beziehungen ausführen.
    if ($initialCandidates.Count -gt 0 -and -not $acceptanceStopped) {
        $terminationPhaseParameters = @{
            MemberSession               = $MemberSession
            MasterSession               = $MasterSession
            Plan                        = $Plan
            InitialCandidates           = $initialCandidates
            ExcludeRelationshipId       = $renewedRelationshipIds.ToArray()
            ExcludePolicyId             = $renewedPolicyIds.ToArray()
            HasPriorProblem             = ($problems.Count -gt 0)
            RoleActivationJustification = $RoleActivationJustification
            RoleActivationTicketNumber  = $RoleActivationTicketNumber
            RoleActivationTicketSystem  = $RoleActivationTicketSystem
            RenewExpiringRole           = $RenewExpiringRole
            TimeoutSeconds              = $TimeoutSeconds
        }

        $terminationOutcome = Invoke-TerminationPhase @terminationPhaseParameters
        $totals.Terminated = [int] $terminationOutcome.Terminated
        $totals.TerminationSkipped = [int] $terminationOutcome.Skipped
        $totals.TerminationDeclined = [int] (Get-SafeProperty -InputObject $terminationOutcome -Name 'Declined' -Default 0)
        $terminationFailures = @($terminationOutcome.Failed)
        $totals.TerminationFailed = $terminationFailures.Count
        $roleFailureText = [string] (Get-SafeProperty -InputObject $terminationOutcome -Name 'RoleFailure' -Default '')

        if ($roleFailureText) {
            $problems.Add("$roleFailureText Es wurde keine Beziehung beendet.")
        }

        if ($terminationFailures.Count -gt 0) {
            $failureText = (
                @($terminationFailures | ForEach-Object { "$($_.Candidate.Id) ($($_.Reason))" }) -join '; '
            )
            $problems.Add(
                "Das Beenden ist für $($terminationFailures.Count) Beziehung(en) fehlgeschlagen: $failureText Angelegte " +
                'und angenommene Requests bleiben bestehen.'
            )
        }
    }

    # Abschlussstatus unter Berücksichtigung leerer Tenant-Gruppen bestimmen.
    if ($problems.Count -eq 0 -and $managed.Count -eq 0) {
        $noTemplatesPlanMessage = [string] (Get-SafeProperty -InputObject $Plan -Name 'NoTemplatesMessage' -Default '')

        if ($totals.Terminated -eq 0 -and $totals.TerminationSkipped -eq 0 -and $noTemplatesPlanMessage) {
            $problems.Add($noTemplatesPlanMessage)
        }
    }

    $summary = Format-Phase2Count -Count $totals

    if ($problems.Count -eq 0 -and $managed.Count -eq 0) {
        $group = [string] (Get-SafeProperty -InputObject $Plan -Name 'Group' -Default '')
        $prefix = [string] (Get-SafeProperty -InputObject $Plan -Name 'Prefix' -Default '')
        $noTemplates = "Die Tenant-Gruppe $group (Präfix $prefix) hat keine Templates; es wurde nichts angelegt."
        Write-Log -Level WARN -Message "${memberFqdn}: $noTemplates"
        $message = "Phase 2 abgeschlossen: $noTemplates $($totals.Terminated) Beziehung(en) beendet ($summary)."
        $status = 'Ready'
    }
    elseif ($problems.Count -eq 0 -and $totals.Pending -gt 0) {
        $message = (
            "Phase 2 abgeschlossen; $($totals.Pending) Governance Request(s) bleiben gültig und offen zur Annahme " +
            "($summary)."
        )
        $status = 'Pending'
    }
    elseif ($problems.Count -eq 0) {
        $message = "Phase 2 abgeschlossen: $summary."
        $status = 'Ready'
    }
    else {
        $message = 'Phase 2 unvollständig: ' + ($problems -join ' ') + " ($summary)"
        $status = 'Failed'
    }

    return New-Phase2Result -Status $status -Message $message -Count $totals
}

function New-MemberResult {
    <#
    .SYNOPSIS
    Erzeugt das unveränderte Standard-Ergebnisobjekt eines Member-Tenants für Gesamtläufe und Zusammenfassungen.

    .DESCRIPTION
    Diese Fabrikmethode baut für jeden verarbeiteten Member in Invoke-HandshakeBatch und Invoke-MemberWorkflow das
    Ergebnisobjekt mit identischem Eigenschaftsschema (inkl. Duration, DurationSeconds, Templates, TemplateCount und
    allen zehn Phase-2-Zählern) sowie dem DefaultDisplayPropertySet auf. Sie arbeitet rein lokal im Speicher ohne
    Microsoft-Graph-Aufruf.

    .PARAMETER Member
    Der FQDN des Member-Tenants.

    .PARAMETER Mode
    Ermittelter Betriebsmodus (onboarding, reconciliation oder leer bei Vorprüfungsfehler).

    .PARAMETER Status
    Ergebnisstatus: Invited, Ready, Pending, Failed oder Planned.

    .PARAMETER InvitationId
    ID der verwendeten oder bestätigten Onboarding-Einladung.

    .PARAMETER InvitationReused
    Gibt an, ob eine bestehende gültige Einladung wiederverwendet wurde.

    .PARAMETER RoleUsed
    Bezeichnung der im Member genutzten Verzeichnisrolle(n).

    .PARAMETER RoleActivated
    Gibt an, ob das Skript im Member aktiv eine PIM-Rolle aktiviert hat.

    .PARAMETER Duration
    Gemessene Laufzeit für diesen Member als TimeSpan.

    .PARAMETER Message
    Zusammenfassende Ergebnis- oder Fehlermeldung.

    .PARAMETER Templates
    Die für die Gruppe des Members ermittelten verwalteten Templates.

    .PARAMETER Created
    Anzahl neu hergestellter aktiver Beziehungen.

    .PARAMETER Renewed
    Anzahl aktualisierter veralteter Beziehungen.

    .PARAMETER Current
    Anzahl bereits aktueller Beziehungen.

    .PARAMETER Pending
    Anzahl offener Requests.

    .PARAMETER Orphans
    Anzahl gefundener verwaister Beziehungen.

    .PARAMETER Empty
    Anzahl gefundener leerer Beziehungen.

    .PARAMETER Terminated
    Anzahl erfolgreich beendeter Beziehungen.

    .PARAMETER TerminationFailed
    Anzahl fehlgeschlagener Beendigungsversuche.

    .PARAMETER TerminationSkipped
    Anzahl wegen fehlender Voraussetzung oder Selbstaussperrung übersprungener Kandidaten.

    .PARAMETER TerminationDeclined
    Anzahl vom Operator abgelehnter Beendigungen.

    .OUTPUTS
    PSCustomObject im kanonischen Member-Ergebnisschema des Toolkits.

    .NOTES
    Definiert Member, Status, InvitationId und Duration als Standardanzeige-Eigenschaften.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Member,

        [string] $Mode = '',

        [Parameter(Mandatory)]
        [ValidateSet('Invited', 'Ready', 'Pending', 'Failed', 'Planned')]
        [string] $Status,

        [string] $InvitationId = '',

        [bool] $InvitationReused = $false,

        [string] $RoleUsed = '',

        [bool] $RoleActivated = $false,

        [timespan] $Duration = [timespan]::Zero,

        [string] $Message = '',

        [object[]] $Templates = @(),

        [int] $Created = 0,

        [int] $Renewed = 0,

        [int] $Current = 0,

        [int] $Pending = 0,

        [int] $Orphans = 0,

        [int] $Empty = 0,

        [int] $Terminated = 0,

        [int] $TerminationFailed = 0,

        [int] $TerminationSkipped = 0,

        [int] $TerminationDeclined = 0
    )

    $discovered = @($Templates | Where-Object { $null -ne $_ })

    $result = [pscustomobject]@{
        Member              = $Member
        Status              = $Status
        Mode                = $Mode
        InvitationId        = $InvitationId
        InvitationReused    = $InvitationReused
        RoleUsed            = $RoleUsed
        RoleActivated       = $RoleActivated
        Duration            = $Duration.ToString('hh\:mm\:ss')
        DurationSeconds     = [int] [Math]::Round($Duration.TotalSeconds)
        Message             = $Message
        Templates           = $discovered
        TemplateCount       = $discovered.Count
        Created             = $Created
        Renewed             = $Renewed
        Current             = $Current
        Pending             = $Pending
        Orphans             = $Orphans
        Empty               = $Empty
        Terminated          = $Terminated
        TerminationFailed   = $TerminationFailed
        TerminationSkipped  = $TerminationSkipped
        TerminationDeclined = $TerminationDeclined
    }

    $displayProperties = [string[]] @('Member', 'Status', 'InvitationId', 'Duration')
    $displaySet = [System.Management.Automation.PSPropertySet]::new('DefaultDisplayPropertySet', $displayProperties)
    $standardMembers = [System.Management.Automation.PSMemberSet]::new(
        'PSStandardMembers',
        [System.Management.Automation.PSMemberInfo[]] @($displaySet)
    )
    $result.PSObject.Members.Add($standardMembers)

    return $result
}

function Get-MemberPreflightError {
    <#
    .SYNOPSIS
    Prüft ohne Netzwerkaufruf, dass die Tenant-ID des Members aufgelöst wurde und nicht mit Master001 identisch ist.

    .DESCRIPTION
    Diese Vorprüfung verhindert vor Member-Anmeldungen und Graph-Abfragen, dass ein nicht auflösbarer Member oder
    Master001 selbst als Governed Tenant verarbeitet wird. Sie arbeitet rein im Arbeitsspeicher ohne Graph-Aufruf und
    liefert entweder den Fehlertext oder $null.

    .PARAMETER MemberFqdn
    Der Domänenname des zu prüfenden Member-Tenants.

    .PARAMETER MemberTenantId
    Die aufgelöste Tenant-GUID des Members (leer bei fehlgeschlagener Auflösung).

    .PARAMETER MasterTenantId
    Die aufgelöste Tenant-GUID von Master001.

    .OUTPUTS
    System.String oder $null. Die deutsche Fehlermeldung oder $null bei bestandener Vorprüfung.

    .NOTES
    Ein Tenant kann technisch und fachlich keine Governance-Beziehung mit sich selbst eingehen.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [string] $MemberTenantId = '',

        [Parameter(Mandatory)]
        [string] $MasterTenantId
    )

    if (-not $MemberTenantId) {
        return (
            "Die Tenant-ID zu '$MemberFqdn' konnte nicht ermittelt werden (FQDN prüfen oder " +
            'login.microsoftonline.com nicht erreichbar).'
        )
    }

    if ([string]::Equals($MemberTenantId, $MasterTenantId, [System.StringComparison]::OrdinalIgnoreCase)) {
        return 'Der Member-Tenant entspricht dem Master-Tenant; ein Tenant kann sich nicht selbst verwalten.'
    }

    return $null
}

function Get-MemberPlan {
    <#
    .SYNOPSIS
    Bestimmt in Master001 rein lesend den Betriebsmodus (onboarding oder reconciliation) eines Member-Tenants.

    .DESCRIPTION
    Diese Planungsfunktion liest innerhalb der Master001-Sitzung über Get-GovernanceRelationship alle Beziehungen des
    Members. Besteht mindestens eine Beziehung mit status active, gilt reconciliation (keine neue Einladung nötig),
    andernfalls onboarding. Fehler werden in der Eigenschaft Error des zurückgegebenen Plans abgelegt, damit andere
    Member im Stapel weiterlaufen können.

    .PARAMETER MemberFqdn
    Der FQDN des Member-Tenants.

    .PARAMETER MemberTenantId
    Die aufgelöste Tenant-GUID des Members.

    .PARAMETER MasterTenantId
    Die Tenant-GUID von Master001.

    .OUTPUTS
    PSCustomObject mit MemberFqdn, MemberTenantId, Mode, MasterTenantName, ActiveCount, ManagedCount, Error und leeren Template-Feldern.

    .NOTES
    Invoke-TemplateDiscovery füllt im nächsten Schritt Group, Prefix, Templates, KnownTemplates und TemplatesLoaded auf.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [string] $MemberTenantId = '',

        [Parameter(Mandatory)]
        [string] $MasterTenantId
    )

    $plan = [pscustomobject]@{
        MemberFqdn         = $MemberFqdn
        MemberTenantId     = $null
        Mode               = $null
        MasterTenantName   = $null
        ActiveCount        = 0
        ManagedCount       = 0
        Error              = $null
        Group              = $null
        Prefix             = $null
        Templates          = @()
        KnownTemplates     = @()
        TemplatesLoaded    = $false
        NoTemplatesMessage = ''
    }

    $preflightError = Get-MemberPreflightError -MemberFqdn $MemberFqdn -MemberTenantId $MemberTenantId -MasterTenantId $MasterTenantId

    if ($preflightError) {
        $plan.Error = $preflightError
        return $plan
    }

    $plan.MemberTenantId = $MemberTenantId

    # Beziehungen in Master001 abrufen und anhand aktiver Beziehungen zwischen onboarding und reconciliation unterscheiden.
    try {
        $relationshipParameters = @{
            GovernedTenantId  = $MemberTenantId
            GoverningTenantId = $MasterTenantId
        }
        $allRelationships = @(Get-GovernanceRelationship @relationshipParameters)
    }
    catch {
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
        $plan.Error = (
            'Die Beziehungen konnten im Master nicht gelesen werden (Abfrage mit dem Master-Token; der ' +
            "Member-Tenant ist hier nur ein Filterwert, die Anmeldung am Member folgt erst danach): $failure"
        )
        return $plan
    }

    $activeRelationships = @(
        $allRelationships | Where-Object {
            [string] (Get-SafeProperty -InputObject $_ -Name 'status') -eq 'active'
        }
    )
    $plan.ActiveCount = $activeRelationships.Count
    $plan.ManagedCount = @($allRelationships | Where-Object { Test-ManagedRelationship -Relationship $_ }).Count

    if ($activeRelationships.Count -gt 0) {
        $plan.Mode = 'reconciliation'
        $plan.MasterTenantName = [string] (Get-SafeProperty -InputObject $activeRelationships[0] -Name 'governingTenantName')
    }
    else {
        $plan.Mode = 'onboarding'
    }

    return $plan
}

function Invoke-MemberPhase1 {
    <#
    .SYNOPSIS
    Führt Phase 1 (Member-Anmeldung, Rolle, Einladung bei Onboarding) und nahtlos Phase 2 in derselben Member-Sitzung aus.

    .DESCRIPTION
    Diese Orchestrierungsfunktion wird innerhalb von Use-GovernanceSession mit der Member-Sitzung aus
    Invoke-MemberWorkflow aufgerufen. Sie meldet am Member an, stellt die Rolle per Delegation oder PIM bereit, sendet
    oder bestätigt im Modus onboarding die Governance-Einladung in Master001 und übergibt anschließend ohne erneute
    Anmeldung direkt an Invoke-MemberPhase2.

    .PARAMETER MemberSession
    Die aktive Member-Sitzung.

    .PARAMETER MasterSession
    Die aktive Master001-Sitzung für Einladungsbestätigung und Phase 2.

    .PARAMETER Plan
    Der Member-Plan mit Modus und ermittelten Templates.

    .PARAMETER RoleActivationDurationMinutes
    Veralteter Kompatibilitätsparameter. Bei expliziter Übergabe wird ausschließlich 120 Minuten akzeptiert;
    die PIM-Aktivierung verwendet immer den zentralen Atruvia-Standard von genau zwei Stunden.
    .PARAMETER RoleActivationJustification
    Begründungstext für PIM-Aktivierungen.

    .PARAMETER RoleActivationTicketNumber
    Optionale Ticketnummer für PIM.

    .PARAMETER RoleActivationTicketSystem
    Optionales Ticketsystem für PIM.

    .PARAMETER RenewExpiringRole
    Erlaubt die Erneuerung einer bald ablaufenden PIM-Rolle.

    .PARAMETER TimeoutSeconds
    Maximale Wartezeit in Sekunden für Propagations- und Aktivierungsschritte.

    .OUTPUTS
    PSCustomObject mit Status, InvitationId, InvitationReused, Message und Phase2.

    .NOTES
    Einzige Funktion im Toolkit, die Invoke-MemberPhase2 aufruft.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [object] $MemberSession,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object] $Plan,

        [ValidateRange(120, 120)]
        [int] $RoleActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [switch] $RenewExpiringRole,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-ActiveSession -Session $MemberSession

    $memberFqdn = $MemberSession.TenantFqdn
    $masterFqdn = $MasterSession.TenantFqdn
    $mode = [string] $Plan.Mode

    # Am Member anmelden und Verzeichnisrolle (GDAP oder PIM) bereitstellen.
    $null = Connect-GovernanceTenant -Session $MemberSession

    $roleParameters = @{
        Session                  = $MemberSession
        AccessCapability         = 'RequestAcceptance'
        Justification            = $RoleActivationJustification
        TicketNumber             = $RoleActivationTicketNumber
        TicketSystem             = $RoleActivationTicketSystem
        RenewExpiringRole        = [bool] $RenewExpiringRole
        ActivationTimeoutSeconds = [Math]::Min(120, $TimeoutSeconds)
    }

    $null = Initialize-GovernanceRole @roleParameters

    if ($MemberSession.RoleSkippedByWhatIf) {
        $next = if ($mode -eq 'onboarding') {
            'Danach würde die Einladung geprüft und bei Bedarf gesendet.'
        }
        else {
            'Danach würde die Anmeldung bestätigt.'
        }

        return [pscustomobject]@{
            Status           = 'Planned'
            InvitationId     = ''
            InvitationReused = $false
            Message          = (
                "WhatIf (Modus $mode): Die Rolle '$($MemberSession.RoleName)' $($MemberSession.RolePlan). $next"
            )
        }
    }

    # Bei reconciliation keine Einladung senden; bei onboarding gültige Einladung wiederverwenden oder neu senden und im Master bestätigen.
    if ($mode -ne 'onboarding') {
        Write-Log -Symbol Done -Message "${memberFqdn}: Anmeldung und Rolle bestätigt; im Modus reconciliation ist keine Einladung nötig."
        $outcome = [pscustomobject]@{
            Status           = 'Ready'
            InvitationId     = ''
            InvitationReused = $false
            Message          = (
                'Anmeldung und Rolle im Member bestätigt (keine Einladung nötig); ohne -ConfigurationPath entfällt ' +
                'Phase 2 (Request und Annahme).'
            )
            Phase2           = $null
        }
    }
    else {
        $listParameters = @{
            GoverningTenantId = $MasterSession.TenantId
            GovernedTenantId  = $MemberSession.TenantId
            ValidOnly         = $true
        }
        $existing = @(Get-GovernanceInvitation @listParameters)
        $reused = $false

        if ($existing.Count -gt 0) {
            $invitation = $existing[0]
            $reused = $true
            Write-Log -Symbol Info -Message "${memberFqdn}: Eine gültige Einladung an den Master besteht bereits und wird wiederverwendet: $($invitation.Id)"
        }
        else {
            if (-not $PSCmdlet.ShouldProcess($memberFqdn, "Governance-Einladung an den Master $masterFqdn senden")) {
                return [pscustomobject]@{
                    Status           = 'Planned'
                    InvitationId     = ''
                    InvitationReused = $false
                    Message          = (
                        'WhatIf (Modus onboarding): Es besteht keine gültige Einladung an den Master; ' +
                        'sie würde gesendet.'
                    )
                }
            }

            Write-Log -Symbol Action -Message "${memberFqdn}: Sende die Governance-Einladung an den Master $masterFqdn."
            $invitation = New-GovernanceInvitation -GoverningTenantId $MasterSession.TenantId
        }

        $confirmParameters = @{
            MasterTenantId       = $MasterSession.TenantId
            MemberTenantId       = $MemberSession.TenantId
            ExpectedInvitationId = $invitation.Id
            TimeoutSeconds       = $TimeoutSeconds
        }
        $confirmed = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
            Confirm-GovernanceInvitation @confirmParameters
        }

        if ($null -eq $confirmed) {
            throw (
                "Propagation-Timeout: Die Einladung ist nach $TimeoutSeconds Sekunden im Master nicht sichtbar. " +
                'Es wird kein Request erzeugt.'
            )
        }

        $until = Format-UtcAndLocalTime -Utc $confirmed.ExpirationUtc
        Write-Log -Symbol Done -Message "${memberFqdn}: Einladung $($confirmed.Id) im Master bestätigt (gültig bis $until, wiederverwendet: $reused)."
        $outcome = [pscustomobject]@{
            Status           = 'Invited'
            InvitationId     = $confirmed.Id
            InvitationReused = $reused
            Message          = 'Einladung im Master bestätigt; ohne -ConfigurationPath entfällt Phase 2 (Request und Annahme).'
            Phase2           = $null
        }
    }

    # Phase 2 nahtlos in derselben offenen Member-Sitzung anschließen.
    $phase2Parameters = @{
        MemberSession               = $MemberSession
        MasterSession               = $MasterSession
        Plan                        = $Plan
        TimeoutSeconds              = $TimeoutSeconds
        RoleActivationJustification = $RoleActivationJustification
        RoleActivationTicketNumber  = $RoleActivationTicketNumber
        RoleActivationTicketSystem  = $RoleActivationTicketSystem
        RenewExpiringRole           = $RenewExpiringRole
    }

    $phase2 = Invoke-MemberPhase2 @phase2Parameters

    if ($null -ne $phase2) {
        $outcome.Status = $phase2.Status
        $outcome.Message = $phase2.Message
        $outcome.Phase2 = $phase2
    }

    return $outcome
}

function Invoke-MemberWorkflow {
    <#
    .SYNOPSIS
    Verarbeitet einen einzelnen Member-Tenant isoliert in eigener Sitzung und liefert stets ein New-MemberResult-Objekt.

    .DESCRIPTION
    Diese Fehlerisolations- und Workflow-Funktion wird in Invoke-HandshakeBatch für jeden geplanten Member aufgerufen.
    Sie prüft die Restlaufzeit der Master001-Sitzung, legt das Member-Sitzungsobjekt an, führt Invoke-MemberPhase1
    innerhalb von Use-GovernanceSession aus und wandelt sowohl Erfolge als auch Ausnahmen zuverlässig in ein
    New-MemberResult-Objekt um, damit ein fehlerhafter Member niemals den restlichen Stapel abbricht.

    .PARAMETER Plan
    Der vorbereitete Plan des Members.

    .PARAMETER MasterSession
    Die aktive Master001-Sitzung.

    .PARAMETER Engine
    Die laufende AzureApiEngine-Instanz.

    .PARAMETER RoleActivationDurationMinutes
    Veralteter Kompatibilitätsparameter. Bei expliziter Übergabe wird ausschließlich 120 Minuten akzeptiert;
    die PIM-Aktivierung verwendet immer den zentralen Atruvia-Standard von genau zwei Stunden.
    .PARAMETER RoleActivationJustification
    Begründungstext für PIM-Aktivierungen.

    .PARAMETER RoleActivationTicketNumber
    Optionale Ticketnummer für PIM.

    .PARAMETER RoleActivationTicketSystem
    Optionales Ticketsystem für PIM.

    .PARAMETER RenewExpiringRole
    Erlaubt die Erneuerung bald ablaufender PIM-Rollen.

    .PARAMETER TimeoutSeconds
    Maximale Wartezeit in Sekunden je Propagationsschritt.

    .OUTPUTS
    PSCustomObject aus New-MemberResult.

    .NOTES
    Einzige Funktion, die Invoke-MemberPhase1 innerhalb von Use-GovernanceSession -Session $memberSession aufruft.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object] $Engine,

        [ValidateRange(120, 120)]
        [int] $RoleActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [switch] $RenewExpiringRole,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $memberFqdn = [string] $Plan.MemberFqdn
    $mode = [string] $Plan.Mode
    $memberSession = $null

    try {
        # Master-Token-Laufzeit prüfen, Member-Sitzung öffnen und Phase 1 + 2 ausführen.
        try {
            $null = Assert-SessionLifetime -Session $MasterSession
        }
        catch {
            throw (
                "$($_.Exception.Message) Dieser Member wurde nicht bearbeitet; die noch offenen Member bitte in " +
                'einem neuen Lauf starten.'
            )
        }

        $sessionParameters = @{
            Kind              = 'Member'
            Engine            = $Engine
            TenantFqdn        = $memberFqdn
            TenantId          = $Plan.MemberTenantId
            RequiredScopes    = $script:MemberRequiredScopes
            OptionalScopes    = $script:MemberOptionalScopes
            ForbiddenTenantId = $MasterSession.TenantId
        }
        $memberSession = New-GovernanceSession @sessionParameters

        $phaseParameters = @{
            MemberSession               = $memberSession
            MasterSession               = $MasterSession
            Plan                        = $Plan
            RoleActivationJustification = $RoleActivationJustification
            RoleActivationTicketNumber  = $RoleActivationTicketNumber
            RoleActivationTicketSystem  = $RoleActivationTicketSystem
            RenewExpiringRole           = [bool] $RenewExpiringRole
            TimeoutSeconds              = $TimeoutSeconds
        }

        $outcome = Use-GovernanceSession -Session $memberSession -ScriptBlock {
            Invoke-MemberPhase1 @phaseParameters
        }

        $resultParameters = @{
            Member           = $memberFqdn
            Mode             = $mode
            Status           = $outcome.Status
            InvitationId     = $outcome.InvitationId
            InvitationReused = $outcome.InvitationReused
            RoleUsed         = Get-RoleUsedText -Session $memberSession
            RoleActivated    = Test-RoleActivatedInRun -Session $memberSession
            Duration         = $stopwatch.Elapsed
            Message          = $outcome.Message
            Templates        = @(Get-SafeArray -InputObject $Plan -Name 'Templates')
        }
        $phase2 = Get-SafeProperty -InputObject $outcome -Name 'Phase2'

        if ($null -ne $phase2) {
            $resultParameters.Created = $phase2.Created
            $resultParameters.Renewed = $phase2.Renewed
            $resultParameters.Current = $phase2.Current
            $resultParameters.Pending = $phase2.Pending
            $resultParameters.Orphans = $phase2.Orphans
            $resultParameters.Empty = $phase2.Empty
            $resultParameters.Terminated = [int] (Get-SafeProperty -InputObject $phase2 -Name 'Terminated' -Default 0)
            $resultParameters.TerminationFailed = [int] (Get-SafeProperty -InputObject $phase2 -Name 'TerminationFailed' -Default 0)
            $resultParameters.TerminationSkipped = [int] (Get-SafeProperty -InputObject $phase2 -Name 'TerminationSkipped' -Default 0)
            $resultParameters.TerminationDeclined = [int] (Get-SafeProperty -InputObject $phase2 -Name 'TerminationDeclined' -Default 0)
        }

        return New-MemberResult @resultParameters
    }
    catch {
        Register-GovernanceOperationError -ErrorRecord $_ -Tenant $memberFqdn
        $failure = if ($null -ne $_.Exception.Data -and $_.Exception.Data.Contains('GovernanceFriendlyMessage')) {
            Protect-SensitiveText -Value ([string] $_.Exception.Data['GovernanceFriendlyMessage'])
        }
        else {
            Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MemberForbiddenMessage
        }
        Write-Log -Level WARN -Message "${memberFqdn}: $failure"

        $failedParameters = @{
            Member        = $memberFqdn
            Mode          = $mode
            Status        = 'Failed'
            RoleUsed      = if ($null -ne $memberSession) { Get-RoleUsedText -Session $memberSession } else { '' }
            RoleActivated = Test-RoleActivatedInRun -Session $memberSession
            Duration      = $stopwatch.Elapsed
            Message       = $failure
            Templates     = @(Get-SafeArray -InputObject $Plan -Name 'Templates')
        }

        return New-MemberResult @failedParameters
    }
}

function Initialize-MasterPhase {
    <#
    .SYNOPSIS
    Führt die Master001-Phase (Anmeldung, Rolle, Modusbestimmung aller Member und Einladungsprüfung) durch.

    .DESCRIPTION
    Diese Vorbereitungsfunktion wird zu Beginn von Invoke-HandshakeBatch aufgerufen. Sie meldet interaktiv an Master001
    an, stellt die Master-Rolle über Initialize-GovernanceRole bereit, ermittelt je Member rein lesend den Modus
    (Get-MemberPlan) und prüft bei mindestens einem Onboarding-Member über Assert-InvitationsEnabled die Einstellung
    canReceiveInvitations. Jeder Fehler in Master001 bricht den Gesamtlauf vor der ersten Member-Anmeldung ab.

    .PARAMETER Engine
    Die laufende AzureApiEngine-Instanz.

    .PARAMETER GoverningTenantFqdn
    Der FQDN von Master001.

    .PARAMETER MasterTenantId
    Die aufgelöste Tenant-GUID von Master001.

    .PARAMETER Member
    Objekte mit Fqdn und aufgelöster TenantId aller angeforderten Member.

    .PARAMETER RoleActivationDurationMinutes
    Veralteter Kompatibilitätsparameter. Bei expliziter Übergabe wird ausschließlich 120 Minuten akzeptiert;
    die PIM-Aktivierung verwendet immer den zentralen Atruvia-Standard von genau zwei Stunden.
    .PARAMETER RoleActivationJustification
    Begründungstext für eine PIM-Aktivierung in Master001.

    .PARAMETER RoleActivationTicketNumber
    Optionale Ticketnummer für PIM in Master001.

    .PARAMETER RoleActivationTicketSystem
    Optionales Ticketsystem für PIM in Master001.

    .PARAMETER RenewExpiringRole
    Erlaubt die Erneuerung einer bald ablaufenden PIM-Rolle in Master001.

    .PARAMETER TimeoutSeconds
    Zeitlimit in Sekunden für PIM-Wartezeiten.

    .PARAMETER MasterSession
    Optionale, bereits vollständig authentifizierte Master001-Sitzung aus Start-GovernanceToolkit.ps1. Wird sie
    übergeben, erfolgen weder eine zweite Anmeldung noch eine weitere Rollenaktivierung in Master001.

    .OUTPUTS
    PSCustomObject mit Session (Master001-Sitzung), Plans (Member-Pläne) und WhatIfSkipped (bool).

    .NOTES
    Bereitet niemals Beendigungsrollen vor, da Beendigungen ausschließlich im Member-Tenant stattfinden.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Engine,

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [object[]] $Member,

        [ValidateRange(120, 120)]
        [int] $RoleActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [switch] $RenewExpiringRole,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds,

        [AllowNull()]
        [object] $MasterSession = $null
    )

    $reuseMasterSession = $PSBoundParameters.ContainsKey('MasterSession') -and $null -ne $MasterSession
    $masterSession = if ($reuseMasterSession) {
        $MasterSession
    }
    else {
        $sessionParameters = @{
            Kind           = 'Master'
            Engine         = $Engine
            TenantFqdn     = $GoverningTenantFqdn
            TenantId       = $MasterTenantId
            RequiredScopes = $script:MasterRequiredScopes
        }
        New-GovernanceSession @sessionParameters
    }
    $plans = [System.Collections.Generic.List[object]]::new()
    $roleParameters = @{
        Session                  = $masterSession
        Justification            = $RoleActivationJustification
        TicketNumber             = $RoleActivationTicketNumber
        TicketSystem             = $RoleActivationTicketSystem
        RenewExpiringRole        = [bool] $RenewExpiringRole
        ActivationTimeoutSeconds = [Math]::Min(120, $TimeoutSeconds)
    }

    # Master001 anmelden, Rolle vorbereiten, Member-Pläne erstellen und bei Bedarf Einladungsempfang prüfen.
    $null = Use-GovernanceSession -Session $masterSession -ScriptBlock {
        if (-not $reuseMasterSession) {
            $null = Connect-GovernanceTenant -Session $masterSession
            $null = Initialize-GovernanceRole @roleParameters
        }
        elseif (-not [bool] (Get-SafeProperty -InputObject $masterSession -Name 'RoleReady' -Default $false)) {
            throw "Die wiederverwendete Master-Sitzung für '$GoverningTenantFqdn' besitzt keine verifizierte aktive Rolle."
        }

        if ($masterSession.RoleSkippedByWhatIf) {
            return
        }

        foreach ($entry in $Member) {
            $planParameters = @{
                MemberFqdn     = [string] $entry.Fqdn
                MemberTenantId = [string] $entry.TenantId
                MasterTenantId = $masterSession.TenantId
            }
            $plan = Get-MemberPlan @planParameters

            if ($plan.Error) {
                Write-Log -Level WARN -Message "$($entry.Fqdn): $($plan.Error)"
            }
            else {
                Write-Log -Symbol Info -Message "$($entry.Fqdn): Tenant-ID $($plan.MemberTenantId), Modus $($plan.Mode)."
            }

            $plans.Add($plan)
        }

        $onboarding = @($plans | Where-Object { -not $_.Error -and $_.Mode -eq 'onboarding' })

        if ($onboarding.Count -gt 0) {
            Assert-InvitationsEnabled
            Write-Log -Symbol Done -Message 'Einladungen sind im Master aktiviert (canReceiveInvitations = true).'
        }
    }

    return [pscustomobject]@{
        Session       = $masterSession
        Plans         = $plans.ToArray()
        WhatIfSkipped = [bool] $masterSession.RoleSkippedByWhatIf
    }
}

function Invoke-HandshakeBatch {
    <#
    .SYNOPSIS
    Steuert den kompletten End-to-End-Governance-Lauf für einen oder mehrere Member-Tenants in einer Engine-Sitzung.

    .DESCRIPTION
    Invoke-HandshakeBatch ist der zentrale End-to-End-Workflow für Invoke-GovernanceRelationship.ps1,
    Invoke-GovernanceHandshake.ps1 sowie die Menüpunkte [1], [10] und [11] in Start-GovernanceToolkit.ps1. Er prüft
    Obergrenze und Bezeichner, liest optional die Konfigurationsdatei, löst Tenant-IDs auf, startet die AzureApiEngine,
    führt Master001-Phase und Template-Ermittlung aus, verarbeitet jeden Member über Invoke-MemberWorkflow (Einladung,
    Abgleich, Requests, Annahme, Prüfung, Beenden), gibt die Zusammenfassung aus und stoppt die Engine im finally-Block.

    .PARAMETER GoverningTenantFqdn
    Der FQDN oder die Tenant-GUID des Master001-Tenants.

    .PARAMETER GovernedTenantFqdn
    Ein oder mehrere FQDNs bzw. GUIDs der zu verarbeitenden Member-Tenants (maximal 20 je Lauf).

    .PARAMETER ConfigurationPath
    Optionaler Pfad zu governanceRelationships.json für Phase 2 (Template-Ermittlung, Requests, Annahme und Beenden).

    .PARAMETER RoleActivationDurationMinutes
    Veralteter Kompatibilitätsparameter. Bei expliziter Übergabe wird ausschließlich 120 Minuten akzeptiert;
    die PIM-Aktivierung verwendet immer den zentralen Atruvia-Standard von genau zwei Stunden.
    .PARAMETER RoleActivationJustification
    Begründungstext für PIM-Rollenaktivierungen.

    .PARAMETER RoleActivationTicketNumber
    Optionale Ticketnummer für PIM.

    .PARAMETER RoleActivationTicketSystem
    Optionales Ticketsystem für PIM.

    .PARAMETER RenewExpiringRole
    Erlaubt die Erneuerung bald ablaufender PIM-Rollen in Master001 und Member-Tenants.

    .PARAMETER TimeoutMinutes
    Zeitlimit in Minuten (1 bis 240) für Propagations- und Aktivierungswartezeiten.

    .PARAMETER ToolkitSessionContext
    Optionaler persistenter Kontext aus Start-GovernanceToolkit.ps1. Bei Übergabe nutzt der Batch die bereits
    authentifizierte Master001-Sitzung und dieselbe AzureApiEngine, ohne Master-Anmeldung, Rollenaktivierung oder
    Engine-Stopp zu wiederholen.

    .OUTPUTS
    System.Object[]. Je angefordertem Member ein Ergebnisobjekt aus New-MemberResult in Eingabereihenfolge.

    .NOTES
    Setzt zu Beginn alle laufbezogenen Skriptvariablen zurück, sodass wiederholte Aufrufe aus dem Toolkit-Menü sauber isoliert sind.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string[]] $GovernedTenantFqdn,

        [string] $ConfigurationPath = '',

        [ValidateRange(120, 120)]
        [int] $RoleActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [switch] $RenewExpiringRole,

        [ValidateRange(1, 240)]
        [int] $TimeoutMinutes = 10,

        [AllowNull()]
        [object] $ToolkitSessionContext = $null
    )

    # Member-Obergrenze und syntaktische Gültigkeit aller Tenant-Bezeichner vorab sicherstellen.
    Assert-MemberLimit -Member $GovernedTenantFqdn

    foreach ($identifier in (@($GoverningTenantFqdn) + @($GovernedTenantFqdn))) {
        if (-not (Test-TenantIdentifier -Value $identifier)) {
            throw "Ungültiger Tenant-Bezeichner '$identifier'; erwartet wird ein FQDN oder eine Tenant-GUID."
        }
    }

    $timeoutSeconds = $TimeoutMinutes * 60
    $reuseToolkitContext = ($null -ne $ToolkitSessionContext)

    if ($reuseToolkitContext) {
        if (-not [string]::Equals(
                [string] $ToolkitSessionContext.GoverningTenantFqdn,
                $GoverningTenantFqdn,
                [System.StringComparison]::OrdinalIgnoreCase
            )) {
            throw (
                "Der Toolkit-Kontext gehört zum Master '$($ToolkitSessionContext.GoverningTenantFqdn)', " +
                "nicht zu '$GoverningTenantFqdn'."
            )
        }

        Restore-GovernanceToolkitRuntimeState -SessionContext $ToolkitSessionContext
    }
    else {
        $script:GovernanceRoleIds = @{}
        $script:ConsoleIndent = 0
        $script:BetaNoticeShown = $false
        $script:SignInTotals = @{ Master = 0; Member = 0 }
        $script:DeclinedTerminations = @{}
        $script:PhasesRun = [System.Collections.Generic.List[string]]::new()
    }

    Write-Phase -Title 'VORBEREITUNG'
    Write-Log -Symbol Info -Message "Governance-Handshake: Master $GoverningTenantFqdn, $(@($GovernedTenantFqdn).Count) Member."

    # Konfigurationsdatei vor jeder Netzwerkanfrage prüfen und Tenant-IDs von Master001 sowie Membern auflösen.
    $tenantGroups = $null

    if ($ConfigurationPath) {
        $configuration = Read-GovernanceConfiguration -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
        $tenantGroups = @(Get-TenantGroupList -Configuration $configuration)
    }
    else {
        Write-Log -Message (
            'Phase 2 (Template-Ermittlung) entfällt in diesem Lauf: Ohne -ConfigurationPath ist die Zuordnung der ' +
            'Member zu einer Tenant-Gruppe und damit das Template-Präfix nicht bestimmbar. Damit entfallen auch Request ' +
            'und Annahme; es läuft nur Phase 1 (Einladung).'
        )
    }

    $masterTenantId = if ($reuseToolkitContext) {
        [string] $ToolkitSessionContext.MasterSession.TenantId
    }
    else {
        Resolve-GovernanceTenantId -Tenant $GoverningTenantFqdn
    }

    if (-not $masterTenantId) {
        throw (
            "Die Tenant-ID des Masters '$GoverningTenantFqdn' konnte nicht ermittelt werden " +
            '(FQDN prüfen oder login.microsoftonline.com nicht erreichbar).'
        )
    }

    Write-Log -Symbol Info -Message "Master ${GoverningTenantFqdn}: Tenant-ID $masterTenantId."

    $members = @(
        foreach ($fqdn in $GovernedTenantFqdn) {
            [pscustomobject]@{
                Fqdn     = $fqdn
                TenantId = [string] (Resolve-GovernanceTenantId -Tenant $fqdn)
            }
        }
    )

    $assignments = @{}

    if ($null -ne $tenantGroups) {
        foreach ($entry in $members) {
            $assignmentParameters = @{
                MemberFqdn        = $entry.Fqdn
                MemberTenantId    = $entry.TenantId
                TenantGroup       = $tenantGroups
                ConfigurationPath = $ConfigurationPath
            }
            $assignments[$entry.Fqdn] = Resolve-MemberTenantGroup @assignmentParameters
        }
    }

    $roleOptions = @{
        RoleActivationJustification = $RoleActivationJustification
        RoleActivationTicketNumber  = $RoleActivationTicketNumber
        RoleActivationTicketSystem  = $RoleActivationTicketSystem
        RenewExpiringRole           = [bool] $RenewExpiringRole
        TimeoutSeconds              = $timeoutSeconds
    }

    # Engine starten, Master001-Phase, Template-Ermittlung und Member-Schleife ausführen und Engine im finally stoppen.
    $results = [System.Collections.Generic.List[object]]::new()
    $engine = $null
    $ownsEngine = (-not $reuseToolkitContext)

    try {
        if ($reuseToolkitContext) {
            $engine = $ToolkitSessionContext.Engine
        }
        else {
            $engine = New-GovernanceEngine
            Write-Log -Symbol Done -Message 'AzureApiEngine gestartet (eine Engine für alle Tenants; Tokens nur im Arbeitsspeicher).'
        }

        try {
            $masterParameters = @{
                Engine              = $engine
                GoverningTenantFqdn = $GoverningTenantFqdn
                MasterTenantId      = $masterTenantId
                Member              = $members
            }

            if ($reuseToolkitContext) {
                $masterParameters.MasterSession = $ToolkitSessionContext.MasterSession
            }

            Write-Phase -Title "PHASE 1 $($script:ConsoleDot) MASTER"
            $masterPhase = Initialize-MasterPhase @masterParameters @roleOptions
        }
        catch {
            $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
            Write-Log -Level ERROR -Message "Master ${GoverningTenantFqdn}: $failure"

            throw "Der Lauf wurde vor dem ersten Member abgebrochen. Master '$GoverningTenantFqdn': $failure"
        }

        if ($masterPhase.WhatIfSkipped) {
            Write-Log -Message (
                'WhatIf: Solange die Master-Rolle nicht aktiviert oder erneuert ist, sind Modus und Einladungseinstellung ' +
                'nicht verlässlich lesbar; die Member werden nicht angemeldet.'
            )

            if ($null -ne $tenantGroups) {
                Write-Log -Message (
                    'WhatIf: Aus demselben Grund entfällt die Template-Ermittlung im Master; geprüft wird nur, ob jeder ' +
                    'Member genau einer Tenant-Gruppe der Konfiguration angehört.'
                )
            }

            foreach ($entry in $members) {
                $preflightParameters = @{
                    MemberFqdn     = $entry.Fqdn
                    MemberTenantId = $entry.TenantId
                    MasterTenantId = $masterTenantId
                }
                $preflightError = Get-MemberPreflightError @preflightParameters

                if ($preflightError) {
                    $results.Add((New-MemberResult -Member $entry.Fqdn -Status 'Failed' -Message $preflightError))
                    continue
                }

                if ($assignments.ContainsKey($entry.Fqdn) -and $assignments[$entry.Fqdn].Error) {
                    $groupError = [string] $assignments[$entry.Fqdn].Error
                    $results.Add((New-MemberResult -Member $entry.Fqdn -Status 'Failed' -Message $groupError))
                    continue
                }

                $plannedMessage = (
                    "WhatIf: Die Rolle '$($masterPhase.Session.RoleName)' im Master $($masterPhase.Session.RolePlan). " +
                    'Erst danach sind Modus und Einladungseinstellung verlässlich lesbar; der Member wird deshalb ' +
                    'nicht angemeldet.'
                )
                $results.Add((New-MemberResult -Member $entry.Fqdn -Status 'Planned' -Message $plannedMessage))
            }
        }
        else {
            if ($null -ne $tenantGroups) {
                try {
                    $discoveryParameters = @{
                        Plan       = @($masterPhase.Plans)
                        Assignment = $assignments
                    }
                    Write-Phase -Title "PHASE 2 $($script:ConsoleDot) TEMPLATES"
                    $null = Use-GovernanceSession -Session $masterPhase.Session -ScriptBlock {
                        Invoke-TemplateDiscovery @discoveryParameters
                    }
                }
                catch {
                    $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
                    Write-Log -Level ERROR -Message "Master ${GoverningTenantFqdn}: Die Template-Ermittlung ist fehlgeschlagen: $failure"

                    throw (
                        "Der Lauf wurde vor dem ersten Member abgebrochen. Master '$GoverningTenantFqdn': Die " +
                        "Templates konnten nicht gelesen werden: $failure"
                    )
                }
            }

            $total = @($masterPhase.Plans).Count
            $index = 0

            foreach ($plan in $masterPhase.Plans) {
                $index++

                if ($plan.Error) {
                    $results.Add((New-MemberResult -Member $plan.MemberFqdn -Mode ([string] $plan.Mode) -Status 'Failed' -Message $plan.Error))
                    continue
                }

                Write-Phase -Title "MEMBER $index von $total $($script:ConsoleDot) $($plan.MemberFqdn) ($($plan.Mode))" -Kind Member
                Write-GovernanceTrace -Category PHASE -Message "Member $index von ${total}: $($plan.MemberFqdn) (Modus $($plan.Mode))."

                try {
                    $workflowParameters = @{
                        Plan          = $plan
                        MasterSession = $masterPhase.Session
                        Engine        = $engine
                    }
                    $results.Add((Invoke-MemberWorkflow @workflowParameters @roleOptions))
                }
                catch {
                    Register-GovernanceOperationError -ErrorRecord $_ -Tenant $plan.MemberFqdn
                    $failure = if ($null -ne $_.Exception.Data -and $_.Exception.Data.Contains('GovernanceFriendlyMessage')) {
                        Protect-SensitiveText -Value ([string] $_.Exception.Data['GovernanceFriendlyMessage'])
                    }
                    else {
                        Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MemberForbiddenMessage
                    }
                    Write-Log -Level WARN -Message "$($plan.MemberFqdn): $failure"
                    $failedParameters = @{
                        Member    = $plan.MemberFqdn
                        Mode      = [string] $plan.Mode
                        Status    = 'Failed'
                        Message   = $failure
                        Templates = @(Get-SafeArray -InputObject $plan -Name 'Templates')
                    }
                    $results.Add((New-MemberResult @failedParameters))
                }
            }
        }
    }
    finally {
        if ($ownsEngine) {
            Stop-GovernanceEngine -Engine $engine
        }
        else {
            Save-GovernanceToolkitRuntimeState -SessionContext $ToolkitSessionContext
        }
    }

    # Abschließende Zusammenfassung über alle Member-Ergebnisse ausgeben.
    $summary = @(
        $results | Group-Object -Property Status | ForEach-Object { '{0} {1}' -f $_.Count, $_.Name }
    ) -join ', '

    Write-Phase -Title 'ZUSAMMENFASSUNG'

    if ($null -ne $tenantGroups) {
        $phasesText = @($script:SummaryPhaseNames.Values | Where-Object { $script:PhasesRun.Contains($_) }) -join ', '

        if (-not $phasesText) {
            $phasesText = 'keine'
        }

        Write-Log -Symbol Info -Message "Phasen abgeschlossen: $phasesText. Ergebnis: $summary."
    }
    else {
        Write-Log -Symbol Info -Message "Phase 1 abgeschlossen: $summary. Phase 2 (Request und Annahme) entfällt ohne -ConfigurationPath."
    }

    Write-RunSummary -Result @($results)

    if ($WhatIfPreference) {
        Write-Log -Symbol Info -Message (
            'WhatIf: Es wurden nur Anmeldungen und lesende Aufrufe ausgeführt; keine Rolle aktiviert, keine Einladung ' +
            'gesendet, keine Requests angelegt oder angenommen.'
        )
    }

    foreach ($failed in @($results | Where-Object { $_.Status -eq 'Failed' })) {
        Write-Log -Level WARN -Message "Fehlgeschlagen: $($failed.Member): $($failed.Message)"
    }

    return $results.ToArray()
}
