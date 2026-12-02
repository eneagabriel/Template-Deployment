#Requires -Version 7.6

<#
.SYNOPSIS
    Governance-Beziehungen, Einladungen, Requests, Abgleichlogik, Annahme, Prüfung und Gesamtablauf-Orchestrierung.

.DESCRIPTION
    Dieses Modul enthält die fachliche Kernlogik für das Lesen und Herstellen von Entra ID Tenant Governance
    Relationships zwischen Master001 (Governing Tenant) und Member-Tenants (Governed Tenants) über Microsoft Graph. Es
    umfasst die Abfrage von Beziehungen und Einladungen, das Senden und Bestätigen von Onboarding-Einladungen, die
    Berechnung des Soll-Ist-Abgleichs (Get-ReconciliationPlan), das Anlegen von Governance Requests (v1.0 mit
    einmaligem Rückfall auf beta), die Annahme im Member, die Propagationsprüfung in Master001 sowie die Steuerung von
    Einzel- und Stapelläufen.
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
    OriginalObject zugänglich, sodass unbekannte oder zukünftige Eigenschaften nicht verloren gehen. Sie führt keinen
    Graph-Aufruf aus, klassifiziert keine Beziehungen als Current/Missing/Stale/Orphan/Empty und verändert den Rohdatensatz nicht.

    .PARAMETER Relationship
    Das rohe Governance-Relationship-Objekt aus Microsoft Graph.

    .PARAMETER Member
    Optionales konfiguriertes Member-Metadatenobjekt mit FQDN, Anzeigename, Tenant-ID und Order.

    .PARAMETER TemplateDisplayName
    Bereits aus einer gemeinsamen Policy-Template-Abfrage aufgebaute ID-zu-Anzeigename-Zuordnung.

    .OUTPUTS
    PSCustomObject mit RelationshipId, Status, DisplayName, GovernedTenantId, GovernedTenantName, MemberName,
    MemberTenantFqdn, PolicyTemplateId, PolicyTemplateDisplayName, PolicyTemplateVersion, CreatedDateTime,
    RelationshipType, DelegatedRoleSnapshot, ApplicationSnapshot und OriginalObject.

    .NOTES
    Die historisch direkte Roh-Objekt-Ausgabe bleibt verfügbar; diese Funktion wird nur vom finalen Inventarvertrag genutzt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Relationship,

        [AllowNull()]
        [object] $Member,

        [hashtable] $TemplateDisplayName = @{}
    )

    $snapshot = Get-SafeProperty -InputObject $Relationship -Name 'policySnapshot'
    $policyId = [string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId')
    $rawVersion = Get-SafeProperty -InputObject $snapshot -Name 'version'
    $status = [string] (Get-SafeProperty -InputObject $Relationship -Name 'status')
    $governedTenantId = [string] (Get-SafeProperty -InputObject $Relationship -Name 'governedTenantId')
    $governedTenantName = [string] (Get-SafeProperty -InputObject $Relationship -Name 'governedTenantName')
    $configuredName = if ($null -ne $Member) {
        [string] (Get-SafeProperty -InputObject $Member -Name 'MemberName')
    }
    else {
        ''
    }
    $memberFqdn = if ($null -ne $Member) {
        [string] (
            Get-SafeProperty -InputObject $Member -Name 'MemberTenantFqdn' -Default (
                Get-SafeProperty -InputObject $Member -Name 'TenantPrimaryDomain'
            )
        )
    }
    else {
        ''
    }
    $memberOrder = if ($null -ne $Member) {
        [int] (Get-SafeProperty -InputObject $Member -Name 'Order' -Default 0)
    }
    else {
        0
    }
    $memberName = if (-not [string]::IsNullOrWhiteSpace($governedTenantName)) {
        $governedTenantName
    }
    elseif (-not [string]::IsNullOrWhiteSpace($configuredName)) {
        $configuredName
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
        $templateName = if ([string]::Equals($status, 'terminated', [System.StringComparison]::OrdinalIgnoreCase)) {
            'Nicht mehr vorhanden'
        }
        else {
            'Nicht verfügbar'
        }
    }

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
        DelegatedRoleSnapshot     = [object[]] @(Get-SafeArray -InputObject $snapshot -Name 'delegatedAdministrationRoleAssignments')
        ApplicationSnapshot       = [object[]] @(Get-SafeArray -InputObject $snapshot -Name 'multiTenantApplicationsToProvision')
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

function ConvertTo-GovernanceRequestObject {
    <#
    .SYNOPSIS
    Überführt einen rohen Governance Request aus Microsoft Graph in ein normiertes Fachobjekt samt Snapshot-Referenz.

    .DESCRIPTION
    Diese Konvertierungsfunktion bereitet Governance Requests aus Master001- oder Member-Abfragen mit normierter Version,
    UTC-Ablaufzeit sowie Rollen- und Anwendungszählern für den Abgleich und für die Snapshot-Vorschau vor der Annahme
    auf. Sie arbeitet rein im Arbeitsspeicher ohne Microsoft-Graph-Aufruf und verändert keinen Zustand.

    .PARAMETER Item
    Das rohe Request-Objekt aus Microsoft Graph.

    .OUTPUTS
    PSCustomObject mit Id, GoverningTenantId, GovernedTenantId, Status, PolicyId, Version, ExpirationUtc, RoleCount, ApplicationCount und Snapshot.

    .NOTES
    Bewahrt das Original-Snapshot-Objekt unverändert für Write-RequestSnapshot auf.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    $snapshot = Get-SafeProperty -InputObject $Item -Name 'policySnapshot'

    return [pscustomobject]@{
        Id                = [string] (Get-SafeProperty -InputObject $Item -Name 'id')
        GoverningTenantId = [string] (Get-SafeProperty -InputObject $Item -Name 'governingTenantId')
        GovernedTenantId  = [string] (Get-SafeProperty -InputObject $Item -Name 'governedTenantId')
        Status            = [string] (Get-SafeProperty -InputObject $Item -Name 'status')
        PolicyId          = [string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId')
        Version           = ConvertTo-TemplateVersionNumber -Value (Get-SafeProperty -InputObject $snapshot -Name 'version')
        ExpirationUtc     = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Item -Name 'expirationDateTime')
        RoleCount         = @(Get-SafeArray -InputObject $snapshot -Name 'delegatedAdministrationRoleAssignments').Count
        ApplicationCount  = @(Get-SafeArray -InputObject $snapshot -Name 'multiTenantApplicationsToProvision').Count
        Snapshot          = $snapshot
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
    Legt in Master001 einen Governance Request für ein Policy Template an (v1.0 mit einmaligem Rückfall auf beta).

    .DESCRIPTION
    Diese zustandsändernde Funktion ist die einzige Stelle im Toolkit, die Governance Requests in Master001 erzeugt
    (Schritt 2 des Handshakes, New-GovernanceRelationshipRequest.ps1 und New-GovernanceInitialRequest). Sie sendet zuerst POST
    /v1.0/directory/tenantGovernance/governanceRequests mit tenantGovernancePolicyTemplate@odata.bind. Schlägt v1.0
    fehl (außer bei Transportfehler, HTTP 401/403/429 oder bereits angelegtem Request nach 5xx), führt sie genau einen
    protokollierten Rückfall auf den beta-Endpunkt mit governancePolicyTemplate@odata.bind aus. Lehnt Graph wegen einer
    bereits bestehenden Beziehung ab, liefert sie Refused = $true statt einer Ausnahme.

    .PARAMETER GovernedTenantId
    Die Tenant-GUID des Ziel-Member-Tenants.

    .PARAMETER TemplateId
    Die eindeutige ID des Policy Templates in Master001.

    .OUTPUTS
    PSCustomObject mit Refused (bool), Request (PSCustomObject oder $null), Api ('v1.0' oder 'beta') und Message (string).

    .NOTES
    Eine der sechs autorisierten Schreibfunktionen über Invoke-Graph; einziger Ort mit einem beta-Aufruf im gesamten Toolkit.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $GovernedTenantId,

        [Parameter(Mandatory)]
        [string] $TemplateId
    )

    Assert-SessionKind -Kind Master -Operation 'New-GovernanceRequest'

    if ($GovernedTenantId -notmatch $script:GuidPattern) {
        throw "Ungültige Tenant-ID: $GovernedTenantId"
    }

    if ($TemplateId -notmatch $script:SafeIdPattern) {
        throw "Ungültige Template-ID: $TemplateId"
    }

    # Primärversuch über Microsoft Graph v1.0 mit tenantGovernancePolicyTemplate@odata.bind.
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $v1Body = [ordered]@{
        governedTenantId                            = $GovernedTenantId
        'tenantGovernancePolicyTemplate@odata.bind' = "$($script:PolicyTemplatesEndpoint)/$TemplateId"
    }
    $api = 'v1.0'
    $response = $null
    $v1Error = $null

    try {
        $response = Invoke-Graph -Method POST -Uri $script:RequestsEndpoint -Body $v1Body
    }
    catch {
        $v1Error = $_
    }

    # Bei v1.0-Fehler Duplikatablehnung, Berechtigungs-/Transportfehler, 5xx-Nachprüfung und einmaligen beta-Rückfall behandeln.
    if ($null -ne $v1Error) {
        $v1Text = (Get-GraphErrorText -ErrorRecord $v1Error).Trim()

        if (Test-GovernanceRequestRefusal -ErrorRecord $v1Error) {
            return [pscustomobject]@{ Refused = $true; Request = $null; Api = $api; Message = $v1Text }
        }

        $statusCode = Get-GraphStatusCode -ErrorRecord $v1Error

        if ($statusCode -eq 0 -or $statusCode -in @(401, 403, 429)) {
            throw $v1Error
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
                    Where-Object { [string]::Equals($_.PolicyId, $TemplateId, $comparison) }
            )

            if ($existing.Count -gt 0) {
                Write-Log -Level WARN -Message (
                    "Der v1.0-Aufruf für das Template $TemplateId meldete einen Serverfehler ($v1Text), der Request " +
                    "$($existing[0].Id) besteht aber; es wird kein zweiter gesendet."
                )

                return [pscustomobject]@{ Refused = $false; Request = $existing[0]; Api = $api; Message = '' }
            }
        }

        Write-Log -Level WARN -Detail -Message (
            "Das Anlegen des Requests für das Template $TemplateId ist mit v1.0 fehlgeschlagen ($v1Text). " +
            'Einmaliger Rückfall auf beta (Schlüssel governancePolicyTemplate@odata.bind).'
        )

        $api = 'beta'
        $betaBody = [ordered]@{
            governedTenantId                      = $GovernedTenantId
            'governancePolicyTemplate@odata.bind' = "$($script:BetaPolicyTemplatesEndpoint)/$TemplateId"
        }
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

            throw (
                "Der Request für das Template $TemplateId konnte weder mit v1.0 noch mit beta angelegt werden. " +
                "v1.0: $v1Text beta: $betaText"
            )
        }

        Write-Log -Detail -Message "Der Request für das Template $TemplateId wurde über beta angelegt."

        if (-not $script:BetaNoticeShown) {
            $script:BetaNoticeShown = $true
            Write-Log -Symbol Info -Message (
                'Request über beta angelegt (v1.0 lehnte ab; Einzelheiten in der Logdatei oder mit -Diagnostic).'
            )
        }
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
        throw (
            "Für die Tenant-Gruppe $($assignment.Group) (Präfix $prefix) wurden keine verwalteten Templates gefunden; " +
            'das Initial-Onboarding kann nicht zuverlässig geplant werden.'
        )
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
    Optionale, bereits auf Minuten normalisierte PIM-Dauer.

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

        [ValidateRange(1, 1440)]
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

            if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
                $memberOperationParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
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

function Invoke-GovernanceRelationshipComparison {
    <#
    .SYNOPSIS
    Vergleicht in Master001 rein lesend die verwalteten Templates mit aktiven Beziehungen und offenen Requests je Member.

    .DESCRIPTION
    Diese lesende Fachfunktion führt für Compare-GovernanceRelationship.ps1 (Menüpunkt [5]) innerhalb der aktiven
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

        [switch] $SkipMemberLimit
    )

    Assert-SessionKind -Kind Master -Operation 'Invoke-GovernanceRelationshipComparison'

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
    Diese zustandsändernde Fachfunktion bedient New-GovernanceRelationshipRequest.ps1 (Menüpunkt [6]) innerhalb der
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
    Diese zustandsändernde Fachfunktion bedient Approve-GovernanceRelationshipRequest.ps1 (Menüpunkt [7]) innerhalb der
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
    Optionale PIM-Aktivierungsdauer (1 bis 1440 Minuten) für eine spätere Beendigungsrolle.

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

        [ValidateRange(1, 1440)]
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

    Write-Log -Detail -Message "${memberFqdn}: Phase 2 (Abgleich, Request und Annahme) mit $($managed.Count) verwalteten Templates."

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
                    "WhatIf:   POST $($script:RequestsEndpoint) mit governedTenantId $memberId und " +
                    "tenantGovernancePolicyTemplate@odata.bind $($script:PolicyTemplatesEndpoint)/$($item.Template.Id) " +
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

            if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
                $whatIfTerminationParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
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

        if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
            $terminationPhaseParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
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
    Optionale PIM-Aktivierungsdauer (1 bis 1440 Minuten); wird nur bei expliziter Angabe weitergereicht.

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

        [ValidateRange(1, 1440)]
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

    if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
        $roleParameters.DurationMinutes = $RoleActivationDurationMinutes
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

    if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
        $phase2Parameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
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
    Optionale PIM-Aktivierungsdauer (1 bis 1440 Minuten).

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

        [ValidateRange(1, 1440)]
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

        if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
            $phaseParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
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
    Optionale PIM-Aktivierungsdauer (1 bis 1440 Minuten).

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

        [ValidateRange(1, 1440)]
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

    if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
        $roleParameters.DurationMinutes = $RoleActivationDurationMinutes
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
    Optionale PIM-Aktivierungsdauer (1 bis 1440 Minuten); wird nur bei expliziter Angabe weitergegeben.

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

        [ValidateRange(1, 1440)]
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

    if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
        $roleOptions.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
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
                Write-Log -Detail -Message "Member $index von ${total}: $($plan.MemberFqdn) (Modus $($plan.Mode))."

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
