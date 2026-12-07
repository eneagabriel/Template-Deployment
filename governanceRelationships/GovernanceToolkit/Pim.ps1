#Requires -Version 7.6

<#
.SYNOPSIS
    PIM-Rollenprüfung, GDAP-Delegationserkennung, Selbstaktivierung, Rollenerneuerung und Rollen-ID-Registrierung.

.DESCRIPTION
    Dieses Modul bündelt die gesamte Verzeichnisrollenlogik für Master001 und Member-Tenants über Microsoft Graph v1.0.
    Es erkennt delegierte Master-Konten im Member anhand der Token-Claims idp und wids ohne PIM-Aufruf, liest aktive
    und berechtigte PIM-Zuweisungen, aktiviert berechtigte Rollen per selfActivate, erneuert auf ausdrücklichen Wunsch
    bald ablaufende PIM-Aktivierungen per selfDeactivate und selfActivate und sammelt Rollen-IDs aus Master001-Antworten
    ohne fest codierte GUIDs.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# PIM-Zuweisungsabfragen, Rollenauswahl und Master001-Rollenregistrierung
# ---------------------------------------------------------------------------

function Get-SignedInPrincipalId {
    <#
    .SYNOPSIS
    Liest die Benutzer-Objekt-ID (principalId) des angemeldeten Kontos über GET /v1.0/me aus Microsoft Graph.

    .DESCRIPTION
    Diese Abfragefunktion ermittelt zu Beginn einer PIM-Prüfung in Master001 oder einem Member-Tenant die eindeutige
    Benutzer-Objekt-ID des angemeldeten Kontos, da PIM selfActivate auch bei gruppenbasierten Berechtigungen immer die
    persönliche Objekt-ID des Benutzers verlangt. Sie führt einen lesenden GET-Aufruf auf /v1.0/me aus und verändert
    keinen Tenant-Zustand. Bei Konten ohne Benutzerobjekt im Member (GDAP-Delegation) antwortet Graph mit HTTP 400, was
    Initialize-GovernanceRole gezielt abfängt.

    .OUTPUTS
    PSCustomObject mit Id (GUID) und UserPrincipalName (string).

    .NOTES
    Setzt den delegierten Scope User.Read und eine aktive Use-GovernanceSession voraus.
    #>
    param()

    # Eigenes Benutzerprofil minimal selektiert abrufen und zurückgegebene Objekt-ID auf GUID-Format prüfen.
    $me = Invoke-Graph -Method GET -Uri ($script:MeEndpoint + '?$select=id,userPrincipalName')
    $principalId = [string] (Get-SafeProperty -InputObject $me -Name 'id')

    if ($principalId -notmatch $script:GuidPattern) {
        throw 'Die Objekt-ID des angemeldeten Kontos konnte über /me nicht ermittelt werden.'
    }

    return [pscustomobject]@{
        Id                = $principalId
        UserPrincipalName = [string] (Get-SafeProperty -InputObject $me -Name 'userPrincipalName')
    }
}

function Test-ScheduleInstanceValid {
    <#
    .SYNOPSIS
    Prüft, ob eine aktive oder berechtigte PIM-Zeitplaninstanz tenantweit gilt und zum Prüfzeitpunkt gültig ist.

    .DESCRIPTION
    Diese Filterfunktion bewertet einzelne PIM-Instanzen aus Master001 oder einem Member-Tenant in
    Get-GovernanceRoleInstance. Sie akzeptiert ausschließlich tenantweite Zuweisungen (directoryScopeId leer oder /)
    mit bereits erreichtem Startzeitpunkt (inkl. 2 Minuten Uhrentoleranz) und noch nicht abgelaufenem Endzeitpunkt. Sie
    arbeitet rein rechnerisch im Speicher, ruft Microsoft Graph nicht auf und verändert keinen Zustand.

    .PARAMETER Instance
    Das rohe Instanzobjekt aus roleAssignmentScheduleInstances oder roleEligibilityScheduleInstances.

    .PARAMETER ReferenceUtc
    Der Vergleichszeitpunkt in UTC (Standard: aktuelle UTC-Zeit).

    .OUTPUTS
    System.Boolean. $true, wenn die Instanz tenantweit und zeitlich gültig ist, sonst $false.

    .NOTES
    Auf Verwaltungseinheiten beschränkte Zuweisungen genügen für Tenant Governance nicht und werden ausgefiltert.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Instance,

        [DateTime] $ReferenceUtc = [DateTime]::UtcNow
    )

    # Nicht-tenantweite Geltungsbereiche sowie zukünftige oder bereits abgelaufene Zeitfenster ausschließen.
    $scopeId = [string] (Get-SafeProperty -InputObject $Instance -Name 'directoryScopeId')

    if ($scopeId -and $scopeId -ne '/') {
        return $false
    }

    $startUtc = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Instance -Name 'startDateTime')

    if ($null -ne $startUtc -and $startUtc -gt $ReferenceUtc.AddMinutes(2)) {
        return $false
    }

    $endUtc = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Instance -Name 'endDateTime')

    if ($null -ne $endUtc -and $endUtc -le $ReferenceUtc) {
        return $false
    }

    return $true
}

function ConvertTo-ScheduleRoleEntry {
    <#
    .SYNOPSIS
    Überführt eine rohe PIM-Zeitplaninstanz samt expandierter Rollendefinition in ein normiertes Rollenobjekt.

    .DESCRIPTION
    Diese Konvertierungsfunktion liest aus einer PIM-Instanz (aus Master001 oder einem Member-Tenant) die Rollen-ID,
    den Anzeigenamen aus dem expandierten roleDefinition-Objekt, den Zuweisungstyp (Activated oder Assigned) sowie
    Start- und Endzeit in UTC aus. Sie arbeitet rein im Arbeitsspeicher ohne Microsoft-Graph-Aufruf und verändert
    keinen Zustand. Fehlt der Anzeigename, bleibt RoleName leer, sodass niemals über feste GUIDs geraten wird.

    .PARAMETER Instance
    Das Instanzobjekt aus Microsoft Graph mit expandierter Eigenschaft roleDefinition.

    .OUTPUTS
    PSCustomObject mit InstanceId, RoleDefinitionId, RoleName, DirectoryScopeId, MemberType, AssignmentType, StartUtc und EndUtc.

    .NOTES
    Grundlage für Rollenauswahl, Laufzeitberechnung und Erneuerbarkeitsprüfung.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Instance
    )

    # Rollendefinitions-ID, Anzeigenamen und Geltungsbereich sicher extrahieren.
    $roleDefinition = Get-SafeProperty -InputObject $Instance -Name 'roleDefinition'
    $roleDefinitionId = [string] (Get-SafeProperty -InputObject $Instance -Name 'roleDefinitionId')

    if (-not $roleDefinitionId -and $null -ne $roleDefinition) {
        $roleDefinitionId = [string] (Get-SafeProperty -InputObject $roleDefinition -Name 'id')
    }

    $displayName = ''

    if ($null -ne $roleDefinition) {
        $displayName = [string] (Get-SafeProperty -InputObject $roleDefinition -Name 'displayName')
    }

    $directoryScopeId = [string] (Get-SafeProperty -InputObject $Instance -Name 'directoryScopeId')

    if ([string]::IsNullOrWhiteSpace($directoryScopeId)) {
        $directoryScopeId = '/'
    }

    return [pscustomobject]@{
        InstanceId       = [string] (Get-SafeProperty -InputObject $Instance -Name 'id')
        RoleDefinitionId = $roleDefinitionId
        RoleName         = $displayName
        DirectoryScopeId = $directoryScopeId
        MemberType       = [string] (Get-SafeProperty -InputObject $Instance -Name 'memberType')
        AssignmentType   = [string] (Get-SafeProperty -InputObject $Instance -Name 'assignmentType')
        StartUtc         = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Instance -Name 'startDateTime')
        EndUtc           = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Instance -Name 'endDateTime')
    }
}

function Get-GovernanceRoleInstance {
    <#
    .SYNOPSIS
    Liest aktive oder berechtigte PIM-Zuweisungen des angemeldeten Kontos für die relevanten Governance-Rollen aus Graph.

    .DESCRIPTION
    Diese lesende Abfragefunktion ruft in Master001 oder einem Member-Tenant über Get-GraphCollection die Endpunkte
    roleAssignmentScheduleInstances bzw. roleEligibilityScheduleInstances mit filterByCurrentUser(on='principal') und
    expandiertem roleDefinition auf. Sie liefert alle gültigen, tenantweiten Einträge für Tenant Governance
    Administrator und Global Administrator sowie mit -IncludeTerminationRole zusätzlich für Tenant Governance
    Relationship Administrator. Sie verändert keinen Tenant-Zustand. Graph-Fehler werden an den Aufrufer durchgereicht.

    .PARAMETER Kind
    Art der gesuchten PIM-Zuweisungen: Active (aktive Rollen) oder Eligible (aktivierbare Berechtigungen).

    .PARAMETER IncludeTerminationRole
    Bezieht zusätzlich die für Beendigungen im Member erforderliche Rolle Tenant Governance Relationship Administrator ein.

    .OUTPUTS
    PSCustomObject-Elemente aus ConvertTo-ScheduleRoleEntry; Aufrufer fassen das Ergebnis mit @(...) ein.

    .NOTES
    Erfasst sowohl direkte Benutzerzuweisungen als auch über rollenzuweisbare Gruppen vererbte PIM-Berechtigungen.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Active', 'Eligible')]
        [string] $Kind,

        [switch] $IncludeTerminationRole
    )

    # Zielendpunkt und Liste der akzeptierten Rollennamen bestimmen.
    $endpoint = if ($Kind -eq 'Active') {
        $script:RoleAssignmentInstancesEndpoint
    }
    else {
        $script:RoleEligibilityInstancesEndpoint
    }
    $uri = $endpoint + '?$expand=roleDefinition($select=id,displayName)'
    $now = [DateTime]::UtcNow
    $roleNames = @($script:GovernanceRoleNames)

    if ($IncludeTerminationRole) {
        $roleNames += $script:TerminationRoleName
    }

    # Alle Seiten abrufen, zeitlich und räumlich prüfen und über den Anzeigenamen filtern.
    $instances = @(Get-GraphCollection -Uri $uri)
    $instances = @($instances | Where-Object { $null -ne $_ })

    foreach ($instance in $instances) {
        if ($null -eq $instance -or -not (Test-ScheduleInstanceValid -Instance $instance -ReferenceUtc $now)) {
            continue
        }

        $entry = ConvertTo-ScheduleRoleEntry -Instance $instance

        foreach ($governanceRoleName in $roleNames) {
            if ($entry.RoleName -and [string]::Equals($entry.RoleName, $governanceRoleName, [System.StringComparison]::OrdinalIgnoreCase)) {
                $entry
                break
            }
        }
    }
}

function Resolve-GovernanceRole {
    <#
    .SYNOPSIS
    Wählt aus aktiven und berechtigten PIM-Einträgen die zu nutzende Governance-Rolle nach fester Priorität aus.

    .DESCRIPTION
    Diese reine Entscheidungsfunktion bestimmt sowohl für Master001 als auch für Member-Tenants ohne Microsoft-Graph-Aufruf,
    welche Rolle verwendet oder aktiviert wird: zuerst die primäre Rolle aktiv, dann die primäre Rolle berechtigt,
    danach Global Administrator aktiv, zuletzt Global Administrator berechtigt (jeweils mit IsFallback = $true), sonst
    Decision = None. Sie verändert keinen Zustand und ermöglicht über -RoleOrder dieselbe Logik für die Beendigungsrolle.

    .PARAMETER ActiveRoles
    Die aktuell aktiven Rolleneinträge aus Get-GovernanceRoleInstance -Kind Active.

    .PARAMETER EligibleRoles
    Die aktuell berechtigten Rolleneinträge aus Get-GovernanceRoleInstance -Kind Eligible.

    .PARAMETER RoleOrder
    Geordnete Liste der bevorzugten Rollennamen (Standard: Tenant Governance Administrator, Global Administrator).

    .OUTPUTS
    PSCustomObject mit Decision (UseActive, Activate oder None), RoleName, RoleDefinitionId, DirectoryScopeId, IsFallback, Entry und ActiveEntries.

    .NOTES
    Eine berechtigte Primärrolle hat stets Vorrang vor einem bereits aktiven Global Administrator (Least Privilege).
    #>
    param(
        [object[]] $ActiveRoles = @(),

        [object[]] $EligibleRoles = @(),

        [string[]] $RoleOrder = $script:GovernanceRoleNames
    )

    $ActiveRoles = @($ActiveRoles | Where-Object { $null -ne $_ })
    $EligibleRoles = @($EligibleRoles | Where-Object { $null -ne $_ })
    $RoleOrder = @($RoleOrder | Where-Object { $null -ne $_ })
    $comparison = [System.StringComparison]::OrdinalIgnoreCase

    # Rollen in strikter Prioritätsreihenfolge prüfen: erst aktiv, dann berechtigt.
    foreach ($governanceRoleName in $RoleOrder) {
        $active = @($ActiveRoles | Where-Object { [string]::Equals([string] $_.RoleName, $governanceRoleName, $comparison) })
        $eligible = @($EligibleRoles | Where-Object { [string]::Equals([string] $_.RoleName, $governanceRoleName, $comparison) })
        $decision = ''
        $entry = $null

        if ($active.Count -gt 0) {
            $decision = 'UseActive'
            $entry = $active[0]
        }
        elseif ($eligible.Count -gt 0) {
            $decision = 'Activate'
            $entry = $eligible[0]
        }

        if ($decision) {
            $activeEntries = @()

            if ($decision -eq 'UseActive') {
                $activeEntries = @($active | Where-Object { $null -ne $_ })
            }

            return [pscustomobject]@{
                Decision         = $decision
                RoleName         = $governanceRoleName
                RoleDefinitionId = [string] $entry.RoleDefinitionId
                DirectoryScopeId = [string] $entry.DirectoryScopeId
                IsFallback       = ($governanceRoleName -ne $RoleOrder[0])
                Entry            = $entry
                ActiveEntries    = $activeEntries
            }
        }
    }

    return [pscustomobject]@{
        Decision         = 'None'
        RoleName         = ''
        RoleDefinitionId = ''
        DirectoryScopeId = ''
        IsFallback       = $false
        Entry            = $null
        ActiveEntries    = @()
    }
}

function Register-GovernanceRoleId {
    <#
    .SYNOPSIS
    Speichert die zur Laufzeit aus Master001 gelesene GUID einer bekannten Governance-Rolle im Sitzungsspeicher.

    .DESCRIPTION
    Da das Toolkit keinerlei fest codierte Rollen-GUIDs enthält, sammelt diese Funktion während Master001-Abfragen
    (PIM-Zuweisungen, Beziehungs-Snapshots und Policy-Templates) die Zuordnung von Anzeigename zu Rollen-GUID für die
    drei Governance-Rollen in $script:GovernanceRoleIds. Spätere Member-Sitzungen erkennen daran delegierte Rollen im
    Token-Claim wids. Sie arbeitet rein im Speicher ohne eigenen Graph-Aufruf und ignoriert unbekannte Rollennamen.

    .PARAMETER Name
    Der aus einer Graph-Antwort gelesene Anzeigename der Verzeichnisrolle.

    .PARAMETER Id
    Die zugehörige Rollendefinitions-GUID aus derselben Graph-Antwort.

    .OUTPUTS
    Kein Rückgabewert. Befüllt bei Treffer $script:GovernanceRoleIds.

    .NOTES
    Reset-GovernanceRunState und Invoke-HandshakeBatch leeren $script:GovernanceRoleIds zu Beginn jedes Laufs.
    #>
    param(
        [string] $Name,

        [string] $Id
    )

    if ([string]::IsNullOrWhiteSpace($Name) -or $Id -notmatch $script:GuidPattern) {
        return
    }

    # Nur die drei fachlich relevanten Governance-Rollennamen in einheitlicher Kleinschreibung der GUID übernehmen.
    foreach ($governanceRoleName in $script:KnownRoleNames) {
        if (-not [string]::Equals($Name.Trim(), $governanceRoleName, [System.StringComparison]::OrdinalIgnoreCase)) {
            continue
        }

        if (-not $script:GovernanceRoleIds.ContainsKey($governanceRoleName)) {
            $script:GovernanceRoleIds[$governanceRoleName] = $Id.ToLowerInvariant()
        }

        return
    }
}

function Register-SnapshotRoleId {
    <#
    .SYNOPSIS
    Extrahiert und registriert bekannte Governance-Rollen-IDs aus einem Policy-Template oder Beziehungs-Snapshot.

    .DESCRIPTION
    Diese Hilfsfunktion durchläuft beim Lesen von Templates (Get-ManagedTemplate) und Beziehungen
    (Get-GovernanceRelationship, Get-AllGovernanceRelationship) in Master001 alle roleTemplates unter
    delegatedAdministrationRoleAssignments und übergibt Namen sowie IDs an Register-GovernanceRoleId. Sie arbeitet rein
    im Arbeitsspeicher ohne Microsoft-Graph-Aufruf und verändert keinen Tenant-Zustand.

    .PARAMETER Snapshot
    Ein Policy-Template-Objekt oder das policySnapshot-Objekt einer Beziehung. Darf $null sein.

    .OUTPUTS
    Kein Rückgabewert. Ergänzt gefundene Rollen-IDs in $script:GovernanceRoleIds.

    .NOTES
    Stellt sicher, dass selbst Rollen, die das Master-Konto nicht direkt in PIM hält (z. B. Relationship Administrator), für GDAP bekannt sind.
    #>
    param(
        [AllowNull()]
        [object] $Snapshot
    )

    foreach ($assignment in @(Get-SafeArray -InputObject $Snapshot -Name 'delegatedAdministrationRoleAssignments')) {
        foreach ($roleTemplate in @(Get-SafeArray -InputObject $assignment -Name 'roleTemplates')) {
            $templateName = [string] (Get-SafeProperty -InputObject $roleTemplate -Name 'name')
            $templateId = [string] (Get-SafeProperty -InputObject $roleTemplate -Name 'id')
            Register-GovernanceRoleId -Name $templateName -Id $templateId
        }
    }
}

# ---------------------------------------------------------------------------
# GDAP-Delegationserkennung, Laufzeitberechnung und PIM-Selbstaktivierung
# ---------------------------------------------------------------------------

function Test-MasterAccount {
    <#
    .SYNOPSIS
    Prüft anhand der Token-Claims, ob sich ein Konto aus Master001 per Delegation an einem Member-Tenant angemeldet hat.

    .DESCRIPTION
    Diese reine Prüffunktion vergleicht in Initialize-GovernanceRole vor dem ersten PIM-Aufruf im Member-Tenant die
    HomeTenantId des Tokens (aus dem Claim idp) mit der Tenant-ID von Master001. Stimmen beide überein und liegt ein
    anderer Ziel-Tenant vor, handelt es sich um ein Master001-Konto im Member. Die Funktion ruft Microsoft Graph nicht
    auf und verändert keinen Zustand.

    .PARAMETER Claims
    Die dekodierten Token-Claims der Member-Sitzung.

    .PARAMETER MasterTenantId
    Die Tenant-GUID von Master001 (bei Member-Sitzungen in ForbiddenTenantId hinterlegt).

    .OUTPUTS
    System.Boolean. $true bei einem Konto mit Heimat-Tenant Master001 in einem fremden Member-Tenant, sonst $false.

    .NOTES
    Vermeidet unnötige HTTP-400-Fehler auf /me bei delegierten Administratoren ohne lokales Benutzerobjekt im Member.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Claims,

        [string] $MasterTenantId
    )

    $homeTenantId = [string] (Get-SafeProperty -InputObject $Claims -Name 'HomeTenantId')

    if ([string]::IsNullOrWhiteSpace($MasterTenantId)) {
        return $false
    }

    $comparison = [System.StringComparison]::OrdinalIgnoreCase

    if ([string]::Equals($homeTenantId, [string] $Claims.TenantId, $comparison)) {
        return $false
    }

    return [string]::Equals($homeTenantId, $MasterTenantId, $comparison)
}

function Resolve-DelegatedRole {
    <#
    .SYNOPSIS
    Ermittelt aus dem JWT-Claim wids eine über Delegation gewährte Governance-Rolle im Member-Tenant.

    .DESCRIPTION
    Diese reine Berechnungsfunktion prüft bei einer Member-Sitzung, ob das gehaltene Zugriffstoken im Claim wids eine
    aus Master001 bekannte Rollen-GUID enthält (in der Reihenfolge von RoleOrder: regulär Tenant Governance
    Administrator vor Global Administrator; beim Beenden Tenant Governance Relationship Administrator vor Global
    Administrator). Sie arbeitet ausschließlich im Speicher ohne Microsoft-Graph-Aufruf und verändert keinen Zustand.

    .PARAMETER Claims
    Die dekodierten Token-Claims der Member-Sitzung.

    .PARAMETER RoleOrder
    Priorisierte Liste der akzeptierten Rollennamen.

    .OUTPUTS
    PSCustomObject mit Decision (Delegated oder None), RoleName, RoleDefinitionId und IsFallback.

    .NOTES
    Setzt voraus, dass die Master001-Sitzung zuvor Rollen-IDs über Register-GovernanceRoleId erfassen konnte.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Claims,

        [string[]] $RoleOrder = $script:GovernanceRoleNames
    )

    $widIds = @(Get-SafeArray -InputObject $Claims -Name 'Wids' | ForEach-Object { ([string] $_).ToLowerInvariant() })

    # Bekannte Rollen-IDs in Prioritätsreihenfolge gegen die wids-Einträge des Tokens abgleichen.
    foreach ($governanceRoleName in $RoleOrder) {
        $roleId = [string] $script:GovernanceRoleIds[$governanceRoleName]

        if ($roleId -and $widIds -contains $roleId.ToLowerInvariant()) {
            return [pscustomobject]@{
                Decision         = 'Delegated'
                RoleName         = $governanceRoleName
                RoleDefinitionId = $roleId
                IsFallback       = ($governanceRoleName -ne $RoleOrder[0])
            }
        }
    }

    return [pscustomobject]@{
        Decision         = 'None'
        RoleName         = ''
        RoleDefinitionId = ''
        IsFallback       = $false
    }
}

function Test-NoUserObjectFailure {
    <#
    .SYNOPSIS
    Erkennt den spezifischen HTTP-400-Fehler, mit dem Microsoft Graph Konten ohne lokales Benutzerobjekt bei /me abweist.

    .DESCRIPTION
    Diese Prüffunktion dient in Initialize-GovernanceRole als zweite Erkennungsstufe für delegierte Administratoren im
    Member-Tenant, falls das Token keinen eindeutigen idp-Claim trug und der erste Aufruf auf /me mit HTTP 400
    scheiterte. Sie wertet lediglich den übergebenen ErrorRecord im Speicher aus und ruft Microsoft Graph nicht auf.

    .PARAMETER ErrorRecord
    Der beim Aufruf von Get-SignedInPrincipalId oder den PIM-Endpunkten abgefangene Fehlerdatensatz.

    .OUTPUTS
    System.Boolean. $true bei HTTP 400 wegen fehlendem Benutzerobjekt im Tenant, sonst $false.

    .NOTES
    Ermöglicht bei vorhandenem Claim wids den nahtlosen Übergang auf Initialize-DelegatedRole -Detected Refusal.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    if ((Get-GraphStatusCode -ErrorRecord $ErrorRecord) -ne 400) {
        return $false
    }

    return [bool] ((Get-GraphErrorText -ErrorRecord $ErrorRecord) -match $script:NoUserObjectPattern)
}

function Get-RoleEndUtc {
    <#
    .SYNOPSIS
    Bestimmt aus allen aktiven Zuweisungseinträgen einer Rolle das späteste Ablaufdatum in UTC oder $null für unbefristet.

    .DESCRIPTION
    Da ein Konto eine Rolle in Master001 oder einem Member-Tenant gleichzeitig direkt und über Gruppen halten kann,
    ermittelt diese Funktion das späteste EndUtc aller aktiven Instanzen. Besitzt mindestens eine aktive Instanz kein
    Enddatum, gilt die Rolle als unbefristet ($null). Die Funktion arbeitet rein rechnerisch ohne Microsoft-Graph-Aufruf.

    .PARAMETER Entries
    Die aktiven Rolleneinträge derselben Rolle aus ConvertTo-ScheduleRoleEntry.

    .OUTPUTS
    System.Nullable[System.DateTime]. Das späteste Enddatum in UTC oder $null bei unbefristeter Rolle.

    .NOTES
    Wird für die Laufzeitprüfung der Sitzung in Get-RoleLifetime und Assert-SessionLifetime genutzt.
    #>
    param(
        [object[]] $Entries = @()
    )

    $Entries = @($Entries | Where-Object { $null -ne $_ })
    $latest = $null

    foreach ($entry in $Entries) {
        if ($null -eq $entry) {
            continue
        }

        if ($null -eq $entry.EndUtc) {
            return $null
        }

        if ($null -eq $latest -or $entry.EndUtc -gt $latest) {
            $latest = $entry.EndUtc
        }
    }

    return $latest
}

function Get-RoleLifetime {
    <#
    .SYNOPSIS
    Berechnet die verbleibende Restlaufzeit einer aktiven Rolle in Minuten und prüft die Mindestlaufzeit.

    .DESCRIPTION
    Diese reine Berechnungsfunktion bestimmt für aktive Rollen in Master001 oder einem Member-Tenant anhand von
    Get-RoleEndUtc, wie viele volle Minuten bis zum Rollenende verbleiben und ob der Schwellenwert MinimumMinutes
    unterschritten ist (TooShort). Sie ruft Microsoft Graph nicht auf und verändert keinen Zustand.

    .PARAMETER Entries
    Die aktiven Zuweisungseinträge der gewählten Rolle.

    .PARAMETER MinimumMinutes
    Erforderliche Mindestrestlaufzeit in Minuten (Standard: 15).

    .PARAMETER ReferenceUtc
    Vergleichszeitpunkt in UTC (Standard: aktuelle UTC-Zeit).

    .OUTPUTS
    PSCustomObject mit EndUtc, Minutes (int oder $null bei unbefristet) und TooShort (bool).

    .NOTES
    Unbefristete Rollen ergeben Minutes = $null und TooShort = $false.
    #>
    param(
        [object[]] $Entries = @(),

        [int] $MinimumMinutes = $script:MinimumRemainingMinutes,

        [DateTime] $ReferenceUtc = [DateTime]::UtcNow
    )

    $Entries = @($Entries | Where-Object { $null -ne $_ })
    $endUtc = Get-RoleEndUtc -Entries $Entries

    if ($null -eq $endUtc) {
        return [pscustomobject]@{
            EndUtc   = $null
            Minutes  = $null
            TooShort = $false
        }
    }

    $remaining = ([DateTime] $endUtc).ToUniversalTime() - $ReferenceUtc

    return [pscustomobject]@{
        EndUtc   = $endUtc
        Minutes  = [Math]::Max(0, [int] [Math]::Floor($remaining.TotalMinutes))
        TooShort = ($remaining.TotalMinutes -lt $MinimumMinutes)
    }
}

function Get-GovernanceRoleAssignmentMetadata {
    <#
    .SYNOPSIS
    Ermittelt aus den aktiven PIM-Instanzen einer Rolle die tatsächlich wirksamen Start- und Ablaufzeitpunkte.

    .DESCRIPTION
    Diese fachliche Auswertungsfunktion wird nach der bestehenden Rollenauflösung in Master001 oder einem
    Member-Tenant aufgerufen, damit die Toolkit-Sitzung den tatsächlichen PIM-Zeitbereich und Zuweisungstyp bewahren
    kann. Die Funktion liest keine Microsoft-Graph-Ressource neu und verändert keinen Tenant-Zustand; sie verarbeitet
    ausschließlich Instanzen, die Get-GovernanceRoleInstance bereits geliefert hat. Bei mehreren befristeten Instanzen
    wählt sie dieselbe Instanz wie Get-RoleEndUtc, also die mit dem spätesten Ablauf. Eine Instanz ohne Ende stellt
    eine dauerhaft aktive Zuweisung dar.

    .PARAMETER Entries
    Alle gültigen aktiven Zuweisungsinstanzen derselben Verzeichnisrolle.

    .OUTPUTS
    PSCustomObject mit StartUtc, EndUtc, AssignmentType und IsPermanent.

    .NOTES
    Leere Listen ergeben leere Zeitwerte und IsPermanent = $false. PIM-Richtlinien werden nicht gelesen.
    #>
    param(
        [object[]] $Entries = @()
    )

    # Die tatsächlich aktiven Instanzen ohne $null-Einträge auswerten.
    $activeEntries = @($Entries | Where-Object { $null -ne $_ })

    if ($activeEntries.Count -eq 0) {
        return [pscustomobject]@{
            StartUtc       = $null
            EndUtc         = $null
            AssignmentType = ''
            IsPermanent    = $false
        }
    }

    # Eine dauerhafte Zuweisung begrenzt die Laufzeit nicht und wird im Header entsprechend gekennzeichnet.
    $permanentEntry = $activeEntries |
        Where-Object { $null -eq $_.EndUtc } |
        Sort-Object -Property StartUtc -Descending |
        Select-Object -First 1

    if ($null -ne $permanentEntry) {
        return [pscustomobject]@{
            StartUtc       = $permanentEntry.StartUtc
            EndUtc         = $null
            AssignmentType = [string] $permanentEntry.AssignmentType
            IsPermanent    = $true
        }
    }

    # Bei mehreren PIM-Aktivierungen zählt das späteste Ablaufdatum; Start und Typ stammen exakt von diesem Eintrag.
    $latestEntry = $activeEntries |
        Sort-Object -Property EndUtc -Descending |
        Select-Object -First 1

    return [pscustomobject]@{
        StartUtc       = $latestEntry.StartUtc
        EndUtc         = $latestEntry.EndUtc
        AssignmentType = [string] $latestEntry.AssignmentType
        IsPermanent    = $false
    }
}

function Get-RoleActivatedMinutes {
    <#
    .SYNOPSIS
    Berechnet aus Start- und Endzeitpunkt einer frisch aktivierten PIM-Rolle die vom Tenant gewährte Dauer in Minuten.

    .DESCRIPTION
    Wenn selfActivate ohne explizite Dauer gesendet wird, legt Master001 bzw. der Member-Tenant die Dauer selbst fest.
    Diese Funktion berechnet nach der Aktivierung aus dem Eintrag mit dem spätesten EndUtc die gewährten Minuten für die
    Operator-Meldung. Sie arbeitet rein rechnerisch ohne Microsoft-Graph-Aufruf und verändert keinen Zustand.

    .PARAMETER Entries
    Die aktiven Zuweisungseinträge der frisch aktivierten Rolle.

    .PARAMETER ReferenceUtc
    Ersatz-Startzeitpunkt in UTC, falls startDateTime auf dem Eintrag leer ist.

    .OUTPUTS
    System.Nullable[System.Int32]. Die gerundete Aktivierungsdauer in Minuten oder $null bei unbefristeter Zuweisung.

    .NOTES
    Liest ausschließlich die tatsächlich entstandene Rolleninstanz aus, niemals Richtlinienobjekte.
    #>
    param(
        [object[]] $Entries = @(),

        [DateTime] $ReferenceUtc = [DateTime]::UtcNow
    )

    $Entries = @($Entries | Where-Object { $null -ne $_ })
    $latest = $null

    foreach ($entry in $Entries) {
        if ($null -eq $entry) {
            continue
        }

        if ($null -eq $entry.EndUtc) {
            return $null
        }

        if ($null -eq $latest -or $entry.EndUtc -gt $latest.EndUtc) {
            $latest = $entry
        }
    }

    if ($null -eq $latest) {
        return $null
    }

    $from = if ($null -ne $latest.StartUtc) { ([DateTime] $latest.StartUtc).ToUniversalTime() } else { $ReferenceUtc }
    $span = ([DateTime] $latest.EndUtc).ToUniversalTime() - $from

    return [Math]::Max(0, [int] [Math]::Round($span.TotalMinutes))
}

function Assert-RoleRenewable {
    <#
    .SYNOPSIS
    Prüft vor jeder Rollenerneuerung, dass die aktive Rolle per PIM aktiviert wurde und mindestens 5 Minuten alt ist.

    .DESCRIPTION
    Diese Sicherheitsprüfung schützt aktive Rollenzuweisungen in Master001 und Member-Tenants davor, unzulässig
    deaktiviert zu werden. Sie erlaubt eine Erneuerung ausschließlich dann, wenn sämtliche aktiven Instanzen den
    assignmentType Activated tragen und die letzte Aktivierung mindestens 5 Minuten zurückliegt (Mindestalter von PIM
    für selfDeactivate). Sie arbeitet rein im Speicher ohne Microsoft-Graph-Aufruf und bricht bei Verstoß ab, bevor
    etwas deaktiviert wird.

    .PARAMETER Entries
    Alle aktiven Zuweisungseinträge der zu erneuernden Rolle.

    .PARAMETER Lifetime
    Das zugehörige Laufzeitobjekt aus Get-RoleLifetime.

    .PARAMETER TenantFqdn
    Der FQDN des betroffenen Tenants für die Fehlermeldung.

    .PARAMETER ReferenceUtc
    Vergleichszeitpunkt in UTC (Standard: aktuelle UTC-Zeit).

    .OUTPUTS
    Kein Rückgabewert. Bricht bei direkt zugewiesener oder zu junger Rolle mit einer Ausnahme ab.

    .NOTES
    Direkt zugewiesene Rollen (Assigned) werden durch das Toolkit niemals angetastet.
    #>
    param(
        [Parameter(Mandatory)]
        [object[]] $Entries,

        [Parameter(Mandatory)]
        [object] $Lifetime,

        [Parameter(Mandatory)]
        [string] $TenantFqdn,

        [DateTime] $ReferenceUtc = [DateTime]::UtcNow
    )

    $Entries = @($Entries | Where-Object { $null -ne $_ })
    $roleText = [string] $Entries[0].RoleName
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $notActivated = @($Entries | Where-Object { -not [string]::Equals([string] $_.AssignmentType, 'Activated', $comparison) })
    $endsIn = "endet in $($Lifetime.Minutes) Minuten (erforderlich sind mindestens $($script:MinimumRemainingMinutes))"

    # Nur echte PIM-Aktivierungen (Activated) dürfen per selfDeactivate erneuert werden.
    if ($notActivated.Count -gt 0) {
        $types = @($notActivated | ForEach-Object { [string] $_.AssignmentType } | Select-Object -Unique)
        $reason = if ($types.Count -eq 1 -and [string]::Equals($types[0], 'Assigned', $comparison)) {
            "Sie ist direkt als aktiv zugewiesen (assignmentType 'Assigned') und wurde nicht per PIM aktiviert."
        }
        else {
            $shown = @($types | ForEach-Object { if ([string]::IsNullOrWhiteSpace($_)) { 'leer' } else { "'$_'" } }) -join ', '
            "Ob sie per PIM aktiviert wurde, ist nicht erkennbar (assignmentType $shown)."
        }

        throw (
            "Die Rolle '$roleText' in '$TenantFqdn' ist aktiv, $endsIn, und das Skript kann sie nicht erneuern. " +
            "$reason Das Skript erneuert nur PIM-Aktivierungen (assignmentType 'Activated'). Ein Administrator muss " +
            'die Zuweisung verlängern, oder die Rolle muss in PIM als berechtigt (eligible) zugewiesen werden. Es ' +
            'wurde nichts deaktiviert; der Tenant wird nicht weiterverarbeitet.'
        )
    }

    # PIM-Sperrfrist von 5 Minuten ab Aktivierungsbeginn vor dem Deaktivieren prüfen.
    $starts = @($Entries | ForEach-Object { $_.StartUtc })

    if ($starts -contains $null) {
        throw (
            "Die Rolle '$roleText' in '$TenantFqdn' ist aktiv und $endsIn. Der Beginn der Aktivierung ist nicht " +
            'lesbar (startDateTime fehlt); ob PIM das Deaktivieren schon erlaubt (frühestens ' +
            "$($script:PimMinimumActivationAgeMinutes) Minuten nach der Aktivierung), ist nicht erkennbar. Das " +
            'Skript erneuert die Rolle deshalb nicht. Es wurde nichts deaktiviert; der Tenant wird nicht ' +
            'weiterverarbeitet.'
        )
    }

    $startUtc = ([DateTime] ($starts | Sort-Object -Descending | Select-Object -First 1)).ToUniversalTime()
    $age = $ReferenceUtc - $startUtc

    if ($age.TotalMinutes -lt $script:PimMinimumActivationAgeMinutes) {
        $ageMinutes = [Math]::Max(0, [int] [Math]::Floor($age.TotalMinutes))
        $waitMinutes = [int] [Math]::Ceiling($script:PimMinimumActivationAgeMinutes - $age.TotalMinutes)

        throw (
            "Die Rolle '$roleText' in '$TenantFqdn' wurde erst vor $ageMinutes Minuten aktiviert (Beginn " +
            "$(Format-UtcAndLocalTime -Utc $startUtc)) und $endsIn. PIM erlaubt das Deaktivieren frühestens " +
            "$($script:PimMinimumActivationAgeMinutes) Minuten nach der Aktivierung; das Skript kann die Rolle " +
            "deshalb jetzt nicht erneuern. Bitte noch $waitMinutes Minuten warten und das Skript dann erneut " +
            'starten. Es wurde nichts deaktiviert; der Tenant wird nicht weiterverarbeitet.'
        )
    }
}

function Assert-RenewalRequested {
    <#
    .SYNOPSIS
    Stellt sicher, dass eine bald ablaufende PIM-Rolle nur bei ausdrücklich gesetztem -RenewExpiringRole deaktiviert wird.

    .DESCRIPTION
    Diese Schutzfunktion verhindert in Initialize-GovernanceRole für Master001 und Member-Tenants ein überraschendes
    Deaktivieren einer noch aktiven Rolle. Fehlt -RenewExpiringRole, bricht sie mit einer klaren Handlungsanweisung
    (Entra Admin Center oder Neustart mit -RenewExpiringRole) ab, ohne Microsoft Graph aufzurufen oder den Zustand zu
    verändern.

    .PARAMETER Lifetime
    Das Laufzeitobjekt aus Get-RoleLifetime mit der verbleibenden Minutenzahl.

    .PARAMETER RoleEntry
    Der gewählte Rolleneintrag mit RoleName.

    .PARAMETER TenantFqdn
    Der FQDN des betroffenen Tenants.

    .PARAMETER RenewExpiringRole
    Der vom Operator übergebene Schalter zur Freigabe der automatischen Rollenerneuerung.

    .OUTPUTS
    Kein Rückgabewert. Löst ohne gesetzten Schalter eine erklärende Ausnahme aus.

    .NOTES
    Wird erst nach Assert-RoleRenewable aufgerufen, sodass der Hinweis nur bei tatsächlich erneuerbaren Rollen erscheint.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Lifetime,

        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [Parameter(Mandatory)]
        [string] $TenantFqdn,

        [switch] $RenewExpiringRole
    )

    if ($RenewExpiringRole) {
        return
    }

    $roleText = [string] $RoleEntry.RoleName

    throw (
        "Die Rolle '$roleText' in '$TenantFqdn' ist aktiv und endet in $($Lifetime.Minutes) Minuten (erforderlich " +
        "sind mindestens $($script:MinimumRemainingMinutes)). Das Skript deaktiviert eine aktive Rolle nur mit " +
        '-RenewExpiringRole. Bitte die Rolle im Entra Admin Center (Privileged Identity Management, Meine Rollen, ' +
        'Aktive Zuweisungen) deaktivieren und das Skript erneut starten; es aktiviert die Rolle dann selbst. Oder ' +
        'das Skript mit -RenewExpiringRole starten: Dann deaktiviert und aktiviert es die Rolle selbst. Es wurde ' +
        'nichts deaktiviert; der Tenant wird nicht weiterverarbeitet.'
    )
}

function Get-PimFailureMessage {
    <#
    .SYNOPSIS
    Übersetzt technische PIM-Fehlercodes aus Microsoft Graph in konkrete Handlungsanweisungen für den Operator.

    .DESCRIPTION
    Diese Diagnosefunktion wertet fehlgeschlagene PIM-Abfragen und -Aktivierungen in Master001 oder einem Member-Tenant
    aus (ExpirationRule, MfaRule/AuthenticationContext, TicketingRule, JustificationRule, EligibilityRule sowie HTTP
    403). Sie arbeitet rein im Arbeitsspeicher ohne Microsoft-Graph-Aufruf und verändert keinen Zustand.

    .PARAMETER ErrorRecord
    Der von Invoke-Graph gelieferte Fehlerdatensatz.

    .PARAMETER RoleEntry
    Optionaler Rolleneintrag zur Nennung des exakten Rollennamens in der Meldung.

    .PARAMETER DurationMinutes
    Optional angeforderte Aktivierungsdauer in Minuten für präzise Hinweise bei ExpirationRule.

    .OUTPUTS
    System.String. Die fachlich aufbereitete deutsche Fehlermeldung.

    .NOTES
    Erkennt Tenant-Anforderungen allein aus der Antwort auf die PIM-Anfrage, ohne jemals PIM-Richtlinien zu lesen.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord,

        [AllowNull()]
        [object] $RoleEntry = $null,

        [int] $DurationMinutes = 0
    )

    $roleText = if ($null -ne $RoleEntry -and $RoleEntry.RoleName) { [string] $RoleEntry.RoleName } else { 'Governance-Rolle' }
    $text = (Get-GraphErrorText -ErrorRecord $ErrorRecord).Trim()
    $requested = if ($DurationMinutes -gt 0) { "Die angeforderte Dauer von $DurationMinutes Minuten" } else { 'Die angeforderte Dauer' }

    # Bekannte PIM-Regelverstöße gezielt in klare Parameterhinweise übersetzen.
    if ($text -match '(?i)ExpirationRule|maximum\s+allowed\s+duration|maximal\s+zulässige\s+Dauer') {
        $errorInfo = Get-GraphErrorInfo -Value $ErrorRecord -FallbackMessage $text
        return (
            "Die PIM-Aktivierung der Rolle '$roleText' wurde abgelehnt (ExpirationRule): $requested ist nach der " +
            'PIM-Richtlinie des Tenants nicht zulässig (Höchstdauer der Richtlinie oder Ende der Berechtigung). ' +
            "Meldung des Tenants: error.code='$($errorInfo.Code)', error.message='$($errorInfo.Message)'. " +
            'Bitte -RoleActivationDurationMinutes verringern oder weglassen.'
        )
    }

    if ($text -match '(?i)MfaRule|AuthenticationContext|Multi-Factor|claims') {
        return (
            "Die PIM-Aktivierung der Rolle '$roleText' verlangt MFA oder einen Conditional-Access-" +
            'Authentifizierungskontext, der in dieser Anmeldesitzung nicht erfüllt ist. Bitte mit MFA anmelden ' +
            'oder die Rolle vorab im Entra Admin Center aktivieren.'
        )
    }

    if ($text -match '(?i)TicketingRule') {
        return (
            "Die PIM-Richtlinie verlangt für die Rolle '$roleText' Ticketangaben (TicketingRule). " +
            'Bitte -RoleActivationTicketNumber und -RoleActivationTicketSystem angeben.'
        )
    }

    if ($text -match '(?i)JustificationRule') {
        return (
            "Die PIM-Richtlinie verlangt für die Rolle '$roleText' eine Begründung (JustificationRule). " +
            'Bitte -RoleActivationJustification angeben.'
        )
    }

    if ($text -match '(?i)EligibilityRule|RoleEligibilityScheduleRequest|not\s+eligible|SubjectNotFound') {
        return (
            "Für das angemeldete Konto besteht keine gültige PIM-Berechtigung (eligible) für die Rolle " +
            "'$roleText'."
        )
    }

    if (Test-GraphForbidden -ErrorRecord $ErrorRecord) {
        $errorInfo = Get-GraphErrorInfo -Value $ErrorRecord -FallbackMessage $text
        return (
            "Microsoft Graph meldet HTTP 403 beim Prüfen oder Aktivieren der PIM-Rolle: " +
            "error.code='$($errorInfo.Code)', error.message='$($errorInfo.Message)'. Mögliche Ursachen: " +
            'fehlende Administratoreinwilligung für RoleEligibilitySchedule.Read.Directory bzw. ' +
            'RoleAssignmentSchedule.ReadWrite.Directory, falscher Tenant oder noch nicht wirksame Aktivierung.'
        )
    }

    return $text
}

function Enable-GovernancePimRole {
    <#
    .SYNOPSIS
    Aktiviert eine berechtigte Verzeichnisrolle für das angemeldete Konto per PIM selfActivate in Microsoft Graph v1.0.

    .DESCRIPTION
    Diese zustandsändernde PIM-Funktion sendet in Master001 oder einem Member-Tenant einen POST-Aufruf an
    /v1.0/roleManagement/directory/roleAssignmentScheduleRequests mit action = selfActivate. Ohne -DurationMinutes wird
    kein scheduleInfo gesendet, sodass der Tenant die Dauer bestimmt; verlangt der Tenant eine explizite Dauer, meldet
    die Funktion dies eindeutig, ohne einen Wert zu raten. Wurde die Rolle parallel bereits aktiviert
    (RoleAssignmentExists), liefert sie AlreadyActive = $true; bei Genehmigungspflicht bricht sie klar ab.

    .PARAMETER PrincipalId
    Die Benutzer-Objekt-ID des angemeldeten Kontos aus Get-SignedInPrincipalId.

    .PARAMETER RoleEntry
    Der aufgelöste berechtigte Rolleneintrag mit RoleName, RoleDefinitionId und DirectoryScopeId.

    .PARAMETER DurationMinutes
    Optionale Aktivierungsdauer in Minuten (1 bis 1440); ohne Angabe sendet selfActivate keine eigene Dauer.

    .PARAMETER Justification
    Begründungstext für die PIM-Rollenaktivierung.

    .PARAMETER TicketNumber
    Optionale Ticketnummer für Tenants mit aktiver TicketingRule.

    .PARAMETER TicketSystem
    Optionales Ticketsystem für Tenants mit aktiver TicketingRule.

    .OUTPUTS
    PSCustomObject mit RequestId, Status und AlreadyActive (bool).

    .NOTES
    Eine der sechs autorisierten Schreibfunktionen des Toolkits über Invoke-Graph.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $PrincipalId,

        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [ValidateRange(1, 1440)]
        [int] $DurationMinutes,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Justification,

        [string] $TicketNumber = '',

        [string] $TicketSystem = ''
    )

    # Eingabe-GUIDs prüfen und Anfragekörper für selfActivate zusammenstellen.
    $roleText = [string] $RoleEntry.RoleName
    $roleDefinitionId = [string] $RoleEntry.RoleDefinitionId
    $hasDuration = $PSBoundParameters.ContainsKey('DurationMinutes')

    if ($PrincipalId -notmatch $script:GuidPattern) {
        throw "Ungültige Principal-ID für die PIM-Aktivierung: $PrincipalId"
    }

    if ($roleDefinitionId -notmatch $script:GuidPattern) {
        throw "Ungültige Rollendefinitions-ID für die PIM-Aktivierung: $roleDefinitionId"
    }

    $scope = if ([string]::IsNullOrWhiteSpace([string] $RoleEntry.DirectoryScopeId)) { '/' } else { [string] $RoleEntry.DirectoryScopeId }

    $body = [ordered]@{
        action           = 'selfActivate'
        principalId      = $PrincipalId
        roleDefinitionId = $roleDefinitionId
        directoryScopeId = $scope
        justification    = $Justification
    }

    if ($hasDuration) {
        $body['scheduleInfo'] = [ordered]@{
            startDateTime = [DateTime]::UtcNow.ToString('o')
            expiration    = [ordered]@{
                type     = 'AfterDuration'
                duration = [System.Xml.XmlConvert]::ToString([TimeSpan]::FromMinutes($DurationMinutes))
            }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($TicketNumber) -or -not [string]::IsNullOrWhiteSpace($TicketSystem)) {
        $body['ticketInfo'] = [ordered]@{
            ticketNumber = $TicketNumber
            ticketSystem = $TicketSystem
        }
    }

    # Aktivierungsantrag absenden und Sonderfälle (bereits aktiv, fehlende Pflichtdauer) gezielt auswerten.
    try {
        $response = Invoke-Graph -Method POST -Uri $script:RoleAssignmentRequestsEndpoint -Body $body
    }
    catch {
        $errorText = Get-GraphErrorText -ErrorRecord $_

        if ($errorText -match '(?i)\bRoleAssignmentExists\b|role assignment already exists|Rollenzuweisung ist bereits vorhanden') {
            return [pscustomobject]@{
                RequestId     = ''
                Status        = 'Provisioned'
                AlreadyActive = $true
            }
        }

        if (-not $hasDuration -and (Get-GraphStatusCode -ErrorRecord $_) -eq 400 -and $errorText -match $script:DurationRefusalPattern) {
            $errorInfo = Get-GraphErrorInfo -Value $_ -FallbackMessage $errorText

            throw (
                'Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben. ' +
                "Die PIM-Aktivierung der Rolle '$roleText' wurde ohne eigene Dauer angefordert (kein scheduleInfo) und " +
                "mit HTTP 400 abgelehnt: error.code='$($errorInfo.Code)', error.message='$($errorInfo.Message)'. Das " +
                'Skript rät keinen Wert und sendet den Request nicht erneut; die Rolle wurde nicht aktiviert.'
            )
        }

        $requestedMinutes = if ($hasDuration) { $DurationMinutes } else { 0 }
        $failure = Get-PimFailureMessage -ErrorRecord $_ -RoleEntry $RoleEntry -DurationMinutes $requestedMinutes
        throw $failure
    }

    # Antwortstatus auf Genehmigungspflicht oder Ablehnung prüfen.
    $requestId = [string] (Get-SafeProperty -InputObject $response -Name 'id')
    $status = [string] (Get-SafeProperty -InputObject $response -Name 'status')

    if ($status -in @('PendingApproval', 'PendingAdminDecision')) {
        throw (
            "Die PIM-Aktivierung der Rolle '$roleText' erfordert eine Genehmigung und wartet auf Freigabe " +
            "(Status: $status, Request-ID: $requestId). Bitte nach der Genehmigung erneut starten."
        )
    }

    if ($status -in @('Denied', 'Failed', 'Canceled', 'Revoked')) {
        throw "Die PIM-Aktivierung der Rolle '$roleText' wurde nicht gewährt (Status: $status, Request-ID: $requestId)."
    }

    return [pscustomobject]@{
        RequestId     = $requestId
        Status        = $status
        AlreadyActive = $false
    }
}

function Wait-GovernanceRoleActivation {
    <#
    .SYNOPSIS
    Wartet nach selfActivate mit Backoff, bis die aktivierte Rolle als aktive PIM-Zuweisung in Graph sichtbar ist.

    .DESCRIPTION
    Diese lesende Prüffunktion fragt nach Enable-GovernancePimRole in Master001 oder einem Member-Tenant wiederholt
    Get-GovernanceRoleInstance -Kind Active -IncludeTerminationRole ab, bis die Rolle aktiv erscheint oder das Zeitlimit
    abläuft. Sie verändert keinen Zustand und liefert alle aktiven Instanzen der Rolle zur Bestimmung des Enddatums.

    .PARAMETER RoleEntry
    Der aktivierte Rolleneintrag mit RoleName und RoleDefinitionId.

    .PARAMETER TimeoutSeconds
    Maximale Wartezeit in Sekunden bis zur Sichtbarkeit der aktiven Zuweisung (Standard: 60).

    .OUTPUTS
    System.Object[]. Alle aktiven Zuweisungsinstanzen der Rolle; Aufruf immer mit @(...).

    .NOTES
    Bricht nach Ablauf von TimeoutSeconds mit einer klaren Zeitüberschreitungsmeldung ab.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [int] $TimeoutSeconds = 60
    )

    $roleText = [string] $RoleEntry.RoleName
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $delay = 2
    $attempt = 0

    # Aktive Rolleninstanzen mit exponentiellem Backoff bis maximal 15 Sekunden Intervall prüfen.
    while ($true) {
        $attempt++
        $activeAssignments = @(Get-GovernanceRoleInstance -Kind Active -IncludeTerminationRole)
        $active = @(
            $activeAssignments |
                Where-Object { $_.RoleDefinitionId -eq $RoleEntry.RoleDefinitionId }
        )

        if ($active.Count -gt 0) {
            return $active
        }

        $remaining = ($deadline - [DateTime]::UtcNow).TotalSeconds

        if ($remaining -le 0) {
            throw (
                "Zeitüberschreitung nach der PIM-Aktivierung: Die Rolle '$roleText' ist nach $TimeoutSeconds " +
                'Sekunden noch nicht als aktive Rollenzuweisung sichtbar.'
            )
        }

        $wait = [int] [Math]::Min($delay, [Math]::Ceiling($remaining))
        Write-Log -Message (
            "Warte auf die Bereitstellung der aktivierten PIM-Rolle '$roleText' (Versuch $attempt, " +
            "erneute Prüfung in $wait Sekunden)."
        )
        Start-Sleep -Seconds $wait
        $delay = [Math]::Min(15, $delay * 2)
    }
}

function Disable-GovernancePimRole {
    <#
    .SYNOPSIS
    Deaktiviert eine bald ablaufende, per PIM aktivierte Rolle im Rahmen einer angeforderten Rollenerneuerung.

    .DESCRIPTION
    Diese zustandsändernde PIM-Funktion sendet innerhalb von Invoke-GovernanceRoleRenewal (nur bei gesetztem
    -RenewExpiringRole) in Master001 oder einem Member-Tenant POST /v1.0/roleManagement/directory/roleAssignmentScheduleRequests
    mit action = selfDeactivate. Lehnt Graph wegen der 5-Minuten-Sperrfrist (ActiveDurationTooShort) oder aus anderen
    Gründen ab, formuliert sie eine eindeutige Fehlermeldung.

    .PARAMETER PrincipalId
    Die Benutzer-Objekt-ID des angemeldeten Kontos.

    .PARAMETER RoleEntry
    Der zu deaktivierende Rolleneintrag mit RoleName, RoleDefinitionId und DirectoryScopeId.

    .PARAMETER Justification
    Begründungstext für den Deaktivierungsantrag.

    .OUTPUTS
    PSCustomObject mit RequestId und Status.

    .NOTES
    Eine der sechs autorisierten Schreibfunktionen des Toolkits über Invoke-Graph.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $PrincipalId,

        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Justification
    )

    $roleText = [string] $RoleEntry.RoleName
    $roleDefinitionId = [string] $RoleEntry.RoleDefinitionId

    if ($PrincipalId -notmatch $script:GuidPattern) {
        throw "Ungültige Principal-ID für die PIM-Deaktivierung: $PrincipalId"
    }

    if ($roleDefinitionId -notmatch $script:GuidPattern) {
        throw "Ungültige Rollendefinitions-ID für die PIM-Deaktivierung: $roleDefinitionId"
    }

    $scope = if ([string]::IsNullOrWhiteSpace([string] $RoleEntry.DirectoryScopeId)) { '/' } else { [string] $RoleEntry.DirectoryScopeId }

    $body = [ordered]@{
        action           = 'selfDeactivate'
        principalId      = $PrincipalId
        roleDefinitionId = $roleDefinitionId
        directoryScopeId = $scope
        justification    = $Justification
    }

    # Deaktivierungsantrag senden und Sperrfristfehler explizit abfangen.
    try {
        $response = Invoke-Graph -Method POST -Uri $script:RoleAssignmentRequestsEndpoint -Body $body
    }
    catch {
        $errorText = Get-GraphErrorText -ErrorRecord $_

        if ($errorText -match '(?i)ActiveDurationTooShort|duration\s+is\s+too\s+short') {
            throw (
                "PIM hat die Deaktivierung der Rolle '$roleText' abgelehnt (ActiveDurationTooShort): PIM erlaubt das " +
                "Deaktivieren frühestens $($script:PimMinimumActivationAgeMinutes) Minuten nach der Aktivierung. Die " +
                'Rolle ist unverändert aktiv. Bitte kurz warten und das Skript erneut starten.'
            )
        }

        $failure = Get-PimFailureMessage -ErrorRecord $_ -RoleEntry $RoleEntry
        throw "Die PIM-Deaktivierung der Rolle '$roleText' ist fehlgeschlagen: $failure"
    }

    $requestId = [string] (Get-SafeProperty -InputObject $response -Name 'id')
    $status = [string] (Get-SafeProperty -InputObject $response -Name 'status')

    if ($status -in @('Denied', 'Failed', 'Canceled')) {
        throw "Die PIM-Deaktivierung der Rolle '$roleText' wurde nicht ausgeführt (Status: $status, Request-ID: $requestId)."
    }

    return [pscustomobject]@{
        RequestId = $requestId
        Status    = $status
    }
}

function Wait-GovernanceRoleDeactivation {
    <#
    .SYNOPSIS
    Wartet nach selfDeactivate mit Backoff, bis keine aktive Zuweisung der Rolle mehr in Microsoft Graph besteht.

    .DESCRIPTION
    Diese lesende Wartefunktion stellt innerhalb von Invoke-GovernanceRoleRenewal in Master001 oder einem Member-Tenant
    sicher, dass die alte Rollenzuweisung vollständig entfernt ist, bevor selfActivate erneut gesendet wird. Sie liest
    wiederholt Get-GovernanceRoleInstance -Kind Active und verändert selbst keinen Zustand.

    .PARAMETER RoleEntry
    Der deaktivierte Rolleneintrag mit RoleName und RoleDefinitionId.

    .PARAMETER TimeoutSeconds
    Maximale Wartezeit in Sekunden (Standard: 60).

    .OUTPUTS
    Kein Rückgabewert. Kehrt zurück, sobald keine aktive Instanz der Rolle mehr sichtbar ist.

    .NOTES
    Bricht bei Zeitüberschreitung ab, ohne einen erneuten Aktivierungsversuch auszulösen.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [int] $TimeoutSeconds = 60
    )

    $roleText = [string] $RoleEntry.RoleName
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $delay = 2
    $attempt = 0

    while ($true) {
        $attempt++
        $activeAssignments = @(Get-GovernanceRoleInstance -Kind Active)
        $active = @(
            $activeAssignments |
                Where-Object { $_.RoleDefinitionId -eq $RoleEntry.RoleDefinitionId }
        )

        if ($active.Count -eq 0) {
            return
        }

        $remaining = ($deadline - [DateTime]::UtcNow).TotalSeconds

        if ($remaining -le 0) {
            throw (
                "Zeitüberschreitung nach der PIM-Deaktivierung: Die Rolle '$roleText' ist nach $TimeoutSeconds " +
                'Sekunden noch als aktive Rollenzuweisung sichtbar. Es wurde nicht neu aktiviert.'
            )
        }

        $wait = [int] [Math]::Min($delay, [Math]::Ceiling($remaining))
        Write-Log -Message (
            "Warte auf die Deaktivierung der PIM-Rolle '$roleText' (Versuch $attempt, " +
            "erneute Prüfung in $wait Sekunden)."
        )
        Start-Sleep -Seconds $wait
        $delay = [Math]::Min(15, $delay * 2)
    }
}

function Resolve-ActivationDuration {
    <#
    .SYNOPSIS
    Prüft eine vom Operator vorgegebene PIM-Aktivierungsdauer oder überlässt die Dauer ohne Vorgabe dem Ziel-Tenant.

    .DESCRIPTION
    Diese Vorprüfungsfunktion wird vor jeder PIM-Aktivierung oder -Erneuerung in Master001 und Member-Tenants
    aufgerufen. Wurde keine Dauer übergeben ($null), liefert sie Source = Tenant und Minutes = $null. Wurde eine Dauer
    übergeben, muss sie strikt größer als die Mindestrestlaufzeit (15 Minuten) sein, damit die anschließende
    Laufzeitprüfung nach der Zweitanmeldung erfüllbar ist. Sie ruft Microsoft Graph nicht auf.

    .PARAMETER RoleEntry
    Der zu aktivierende Rolleneintrag für die Fehlermeldung.

    .PARAMETER TenantFqdn
    Der FQDN des Ziel-Tenants.

    .PARAMETER OperatorMinutes
    Vom Operator übergebene Dauer in Minuten oder $null.

    .OUTPUTS
    PSCustomObject mit Minutes (int oder $null) und Source (Operator oder Tenant).

    .NOTES
    Es existiert bewusst kein fester Standardwert für die Aktivierungsdauer im Toolkit.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [Parameter(Mandatory)]
        [string] $TenantFqdn,

        [Nullable[int]] $OperatorMinutes = $null
    )

    if ($null -eq $OperatorMinutes) {
        Write-Log -Detail -Message 'Aktivierungsdauer: keine Vorgabe; der Tenant legt sie fest (die aktive Zuweisung nennt das Ende)'

        return [pscustomobject]@{
            Minutes = $null
            Source  = 'Tenant'
        }
    }

    $minutes = [int] $OperatorMinutes
    $roleText = [string] $RoleEntry.RoleName
    Write-Log -Detail -Message "Aktivierungsdauer: $minutes Minuten (Vorgabe des Operators)"

    # Vorgaben bis einschließlich 15 Minuten vor jeder Schreibaktion abweisen, da danach mindestens 15 Minuten bleiben müssen.
    if ($minutes -le $script:MinimumRemainingMinutes) {
        throw (
            "Die vorgegebene Aktivierungsdauer von $minutes Minuten (-RoleActivationDurationMinutes) genügt nicht: Je " +
            "Tenant müssen nach Anmeldung und Rolle mindestens $($script:MinimumRemainingMinutes) Minuten Laufzeit " +
            "bleiben, die Dauer muss also länger als $($script:MinimumRemainingMinutes) Minuten sein (die Anmeldung " +
            "braucht Zeit). Die Rolle '$roleText' in '$TenantFqdn' wurde weder aktiviert noch deaktiviert. Bitte " +
            '-RoleActivationDurationMinutes erhöhen oder weglassen.'
        )
    }

    return [pscustomobject]@{
        Minutes = $minutes
        Source  = 'Operator'
    }
}

function Invoke-GovernanceRoleRenewal {
    <#
    .SYNOPSIS
    Führt die vollständige PIM-Rollenerneuerung (selfDeactivate, Warten, selfActivate, Warten) für einen Tenant aus.

    .DESCRIPTION
    Diese zustandsändernde Orchestrierungsfunktion erneuert in Master001 oder einem Member-Tenant eine bald ablaufende
    PIM-Rolle, nachdem Assert-RoleRenewable und Assert-RenewalRequested erfüllt sind. Sie deaktiviert die alte
    Zuweisung, wartet auf deren Verschwinden und aktiviert die Rolle sofort neu. Scheitert die Neuaktivierung nach
    erfolgreicher Deaktivierung, meldet sie eindeutig 'Rolle deaktiviert, Neuaktivierung fehlgeschlagen'.

    .PARAMETER PrincipalId
    Die Benutzer-Objekt-ID des angemeldeten Kontos.

    .PARAMETER RoleEntry
    Der zu erneuernde Rolleneintrag.

    .PARAMETER TenantFqdn
    Der FQDN des betroffenen Tenants.

    .PARAMETER DurationMinutes
    Optionale Aktivierungsdauer (1 bis 1440 Minuten); ohne Angabe legt der Tenant die Dauer fest.

    .PARAMETER Justification
    Begründungstext für Deaktivierung und Neuaktivierung.

    .PARAMETER TicketNumber
    Optionale Ticketnummer für die Neuaktivierung.

    .PARAMETER TicketSystem
    Optionales Ticketsystem für die Neuaktivierung.

    .PARAMETER TimeoutSeconds
    Maximale Wartezeit je Schritt in Sekunden (Standard: 60).

    .OUTPUTS
    System.Object[]. Die neuen aktiven Zuweisungsinstanzen aus Wait-GovernanceRoleActivation.

    .NOTES
    Danach ist stets eine zweite Anmeldung erforderlich, damit das neue Token für die frische Laufzeit gilt.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $PrincipalId,

        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [Parameter(Mandatory)]
        [string] $TenantFqdn,

        [ValidateRange(1, 1440)]
        [int] $DurationMinutes,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Justification,

        [string] $TicketNumber = '',

        [string] $TicketSystem = '',

        [int] $TimeoutSeconds = 60
    )

    $roleText = [string] $RoleEntry.RoleName
    $hasDuration = $PSBoundParameters.ContainsKey('DurationMinutes')
    $durationText = if ($hasDuration) { "für $DurationMinutes Minuten" } else { 'ohne eigene Dauer (der Tenant legt sie fest)' }

    # Schritt 1: bestehende PIM-Aktivierung aufheben und ihr Verschwinden abwarten.
    Write-Log -Symbol Action -Message "Deaktiviere die Rolle '$roleText' in $TenantFqdn über PIM (selfDeactivate); danach folgt die Neuaktivierung."
    $null = Disable-GovernancePimRole -PrincipalId $PrincipalId -RoleEntry $RoleEntry -Justification $Justification
    Wait-GovernanceRoleDeactivation -RoleEntry $RoleEntry -TimeoutSeconds $TimeoutSeconds
    Write-Log -Symbol Action -Message "Die Rolle '$roleText' ist in $TenantFqdn deaktiviert. Aktiviere sie über PIM $durationText..."

    # Schritt 2: Rolle sofort neu aktivieren und bei Fehlschlag den Zwischenzustand unmissverständlich kennzeichnen.
    $enableParameters = @{
        PrincipalId   = $PrincipalId
        RoleEntry     = $RoleEntry
        Justification = $Justification
        TicketNumber  = $TicketNumber
        TicketSystem  = $TicketSystem
    }

    if ($hasDuration) {
        $enableParameters.DurationMinutes = $DurationMinutes
    }

    try {
        $null = Enable-GovernancePimRole @enableParameters
    }
    catch {
        $detail = ([string] $_.Exception.Message).Trim().TrimEnd('.')

        throw (
            "Rolle deaktiviert, Neuaktivierung fehlgeschlagen: Die Rolle '$roleText' in '$TenantFqdn' wurde " +
            "deaktiviert, die erneute Aktivierung scheiterte aber: $detail. Die Rolle ist jetzt nicht mehr aktiv und " +
            'muss neu aktiviert werden (neuer Lauf, sofern sie berechtigt ist, oder im Entra Admin Center). Der ' +
            'Tenant wird nicht weiterverarbeitet.'
        )
    }

    $activeAssignments = @(Wait-GovernanceRoleActivation -RoleEntry $RoleEntry -TimeoutSeconds $TimeoutSeconds)
    $activeEntries = @($activeAssignments | Where-Object { $null -ne $_ })

    return $activeEntries
}

# ---------------------------------------------------------------------------
# Delegationsrollen, Sitzungsrollenvorbereitung und Beendigungsrollenplan
# ---------------------------------------------------------------------------

function Initialize-DelegatedRole {
    <#
    .SYNOPSIS
    Übernimmt eine per GDAP-Delegation im Token enthaltene Governance-Rolle für eine Member-Sitzung ohne PIM-Aufrufe.

    .DESCRIPTION
    Meldet sich ein Master001-Konto per Delegation am Member-Tenant an, besitzt es dort kein lokales Benutzerobjekt und
    keine lokale PIM-Zuweisung, trägt die Rolle aber im JWT-Claim wids. Diese Funktion setzt die gefundene Rolle in die
    Member-Sitzung ein, prüft die Token-Restlaufzeit (Assert-SessionLifetime) und verifiziert den Lesezugriff auf die
    Tenant-Governance-API über Test-GovernanceAccess. Sie führt weder /me noch PIM-Abfragen noch eine zweite Anmeldung
    aus und verändert keinen Tenant-Zustand.

    .PARAMETER Session
    Die aktive Member-Sitzung.

    .PARAMETER Role
    Das Ergebnis aus Resolve-DelegatedRole mit Decision = Delegated.

    .PARAMETER Detected
    Erkennungsweg: Token (über Claim idp vor jedem Graph-Aufruf) oder Refusal (nach HTTP 400 auf /me).

    .PARAMETER AccessCapability
    Explizite fachliche Zugriffskategorie für die einmalige Leseprobe nach der Delegationsrollenprüfung.

    .OUTPUTS
    Kein Rückgabewert. Markiert die Member-Sitzung bei erfolgreichem Lesezugriff als RoleReady = $true.

    .NOTES
    Enthält bewusst keinerlei Aufrufe von PIM- oder Token-Erneuerungsfunktionen.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Role,

        [Parameter(Mandatory)]
        [ValidateSet('Token', 'Refusal')]
        [string] $Detected,

        [ValidateSet('RequestAcceptance', 'MaintenanceRequestAcceptance', 'InvitationManagement', 'GeneralGovernanceRead', 'TokenValidationOnly')]
        [string] $AccessCapability = 'GeneralGovernanceRead'
    )

    Assert-ActiveSession -Session $Session

    # Delegationszustand auf der Sitzung vermerken; eine PIM-Aktivierung fand nicht statt.
    $fqdn = $Session.TenantFqdn
    $roleText = [string] $Role.RoleName
    $account = [string] $Session.Account

    $Session.RoleName = $roleText
    $Session.RoleDefinitionId = [string] $Role.RoleDefinitionId
    $Session.RoleActivated = $false
    $Session.RoleDelegated = $true
    $Session.RoleStartUtc = $null
    $Session.RoleEndUtc = $null
    $Session.RoleExpirationUtc = $null
    $Session.RoleAssignmentType = 'Delegation'
    $Session.RoleAssignments = @()
    $Session.ForbiddenRetryRemaining = 0

    if ($Detected -eq 'Token') {
        $homeTenantId = [string] (Get-SafeProperty -InputObject $Session.Claims -Name 'HomeTenantId')

        Write-Log -Detail -Message (
            "Das Konto '$account' stammt aus dem Master-Tenant $homeTenantId (Claim idp) und meldet sich in '$fqdn' " +
            "per Delegation an. Das Token enthält die Rolle '$roleText' (Claim wids): PIM wird nicht abgefragt, nichts " +
            'aktiviert, und es folgt keine zweite Anmeldung.'
        )
    }
    else {
        Write-Log -Detail -Message (
            "Graph lehnt die PIM-Abfrage in '$fqdn' mit HTTP 400 ab: Das Konto '$account' hat dort kein " +
            "Benutzerobjekt (delegierter Administrator). Das Token enthält die Rolle '$roleText' (Claim wids); sie " +
            'gilt über Delegation, ohne Aktivierung und ohne zweite Anmeldung.'
        )
    }

    Write-TokenRoleLog -Session $Session -Detail

    if ($Role.IsFallback) {
        Write-RoleFallbackWarning -Session $Session -RoleDisplayName $roleText -Message (
            "Rückfall auf '$roleText' in '$fqdn': Das Token enthält '$($script:PrimaryGovernanceRoleName)' nicht " +
            "(Claim wids), aber '$roleText'. Die Rolle gilt über Delegation; sie ist weitreichender als für den " +
            'Handshake nötig.'
        )
    }

    # Token-Restlaufzeit und tatsächlichen Lesezugriff auf die Tenant-Governance-API prüfen.
    $lifetime = Assert-SessionLifetime -Session $Session
    $access = if ($AccessCapability -in @('TokenValidationOnly', 'RequestAcceptance', 'MaintenanceRequestAcceptance')) {
        [pscustomobject]@{
            Success = $true
            StatusCode = 0
            Message = 'Nur Token- und Rollenclaims wurden geprüft; die fachliche Request-Abfrage und der PATCH liefern die autoritative Prüfung.'
            ErrorRecord = $null
        }
    }
    else {
        Test-GovernanceAccess -Session $Session -Capability $AccessCapability
    }

    if (-not $access.Success) {
        $friendly = (
            "Der Governance-Lesezugriff ($AccessCapability) in '$fqdn' ist mit der Rolle '$roleText' aus dem " +
            "Token (Delegation) fehlgeschlagen: $($access.Message)"
        )

        if ($null -ne $access.ErrorRecord) {
            $access.ErrorRecord.Exception.Data['GovernanceFriendlyMessage'] = $friendly
            Register-GovernanceOperationError -ErrorRecord $access.ErrorRecord -Tenant $fqdn
            throw $access.ErrorRecord
        }

        throw $friendly
    }

    Write-Log -Detail -Message "Governance-Lesezugriff in '$fqdn': HTTP 200."
    $Session.RoleReady = $true
    Write-Log -Detail -Message (
        "Rolle über Delegation im Token, Restlaufzeit $($lifetime.RemainingMinutes) Minuten " +
        "(begrenzt durch: $($lifetime.LimitedBy))"
    )
    Save-GovernanceAuthenticationContext -Session $Session
    Write-Log -Symbol Done -Message "Rolle '$roleText' (Delegation): $(Get-RemainingTimeText -Lifetime $lifetime)"
}

function Initialize-DelegatedTerminationRole {
    <#
    .SYNOPSIS
    Prüft und übernimmt die Rolle zum Beenden von Beziehungen aus dem Token eines delegierten Master001-Kontos im Member.

    .DESCRIPTION
    Diese Prüffunktion wird in Resolve-TerminationPrerequisite aufgerufen, wenn die Member-Sitzung über GDAP-Delegation
    (RoleDelegated) läuft. Sie sucht im gehaltenen Claim wids nach Tenant Governance Relationship Administrator oder
    ersatzweise Global Administrator anhand der in Master001 ermittelten Rollen-IDs. Sie führt keinerlei Microsoft-Graph-,
    PIM- oder Anmeldeaufrufe aus und verändert keinen Tenant-Zustand. Fehlt die Rolle, gibt sie den Grund in MissingRole
    zurück, damit der Aufrufer gesammelt warnen kann.

    .PARAMETER Session
    Die aktive, über Delegation angemeldete Member-Sitzung.

    .PARAMETER ScopePresent
    Gibt an, ob der optionale Scope TenantGovernance-Relationship.ReadWrite.All im Token vorhanden ist.

    .OUTPUTS
    PSCustomObject mit Ready (bool) und MissingRole (string).

    .NOTES
    Tenant Governance Administrator genügt zum Beenden einer Beziehung fachlich nicht und wird nie akzeptiert.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [bool] $ScopePresent = $true
    )

    $fqdn = $Session.TenantFqdn
    $account = [string] $Session.Account
    $role = Resolve-DelegatedRole -Claims $Session.Claims -RoleOrder $script:TerminationRoleNames
    $primaryIdKnown = -not [string]::IsNullOrWhiteSpace([string] $script:GovernanceRoleIds[$script:TerminationRoleName])
    $unknownIdText = (
        "Die Rollen-ID von '$($script:TerminationRoleName)' ist aus den Abfragen der Master-Sitzung nicht bekannt " +
        '(kein Template, kein Snapshot einer Beziehung und keine PIM-Zuweisung des Master-Kontos nennt die Rolle); ob ' +
        'das Token sie enthält (Claim wids), lässt sich daher nicht prüfen'
    )

    # Ohne passende Beendigungsrolle im Token den genauen Grund ohne eigene Warnung an den Aufrufer liefern.
    if ($role.Decision -ne 'Delegated') {
        $missingText = (
            "Rolle '$($script:TerminationRoleName)' (ersatzweise '$($script:FallbackGovernanceRoleName)'; " +
            "'$($script:PrimaryGovernanceRoleName)' genügt nicht) im Token (Claim wids)"
        )

        if (-not $primaryIdKnown) {
            $missingText = "$missingText; $unknownIdText"
        }

        $Session.TerminationRoleProblem = $missingText

        return [pscustomobject]@{ Ready = $false; MissingRole = $missingText }
    }

    if (-not $ScopePresent) {
        if (-not $primaryIdKnown) {
            Write-Log -Detail -Message "${fqdn}: $unknownIdText. Zum Beenden käme ersatzweise '$($role.RoleName)' aus dem Token in Frage."
        }

        return [pscustomobject]@{ Ready = $false; MissingRole = '' }
    }

    # Gefundene delegierte Beendigungsrolle in der Sitzung festhalten und ggf. Rückfall protokollieren.
    $Session.TerminationRoleName = [string] $role.RoleName
    $Session.TerminationRoleDefinitionId = [string] $role.RoleDefinitionId
    $Session.TerminationRoleActivated = $false
    $Session.TerminationRoleDelegated = $true
    $Session.TerminationRoleEndUtc = $null
    $Session.TerminationRoleProblem = ''
    $Session.TerminationRoleReady = $true

    if (-not $primaryIdKnown) {
        Write-Log -Level WARN -Message "${fqdn}: $unknownIdText. Zum Beenden wird ersatzweise '$($role.RoleName)' aus dem Token verwendet."
    }

    Write-Log -Detail -Message (
        "Rolle zum Beenden über Delegation im Token: '$($role.RoleName)' (Claim wids) für das Konto '$account' in " +
        "'$fqdn'. Es folgen keine PIM-Abfrage, keine Aktivierung und keine zweite Anmeldung."
    )

    if ($role.IsFallback) {
        $reasonText = if ($primaryIdKnown) {
            "Das Token enthält '$($script:TerminationRoleName)' nicht (Claim wids), aber '$($role.RoleName)'."
        }
        else {
            "Die Rollen-ID von '$($script:TerminationRoleName)' ist nicht bekannt; das Token enthält '$($role.RoleName)' (Claim wids)."
        }

        Write-RoleFallbackWarning -Session $Session -RoleDisplayName ([string] $role.RoleName) -Message (
            "Rückfall auf '$($role.RoleName)' zum Beenden in '$fqdn': $reasonText Die Rolle gilt über " +
            'Delegation; sie ist weitreichender als zum Beenden einer Beziehung nötig.'
        )
    }

    Save-GovernanceAuthenticationContext -Session $Session
    return [pscustomobject]@{ Ready = $true; MissingRole = '' }
}

function Initialize-RelationshipManagementSession {
    <#
    .SYNOPSIS
    Bereitet eine Member-Sitzung der sichtbaren Option [6] ohne jede Rollenaktivierung für die spätere Beendigung vor.

    .DESCRIPTION
    Diese Vorbereitungsfunktion wird ausschließlich von Invoke-MemberGovernanceOperation mit AccessCapability
    RelationshipManagement direkt nach Connect-GovernanceTenant aufgerufen. Sie ersetzt für die Bereinigung die reguläre
    Rollenvorbereitung (Initialize-GovernanceRole), weil Option [6] weder Tenant Governance Administrator noch eine
    Einladungs-, Request- oder Settings-Probe benötigt und die Beendigungsrolle erst nach der ersten gültigen
    Einzelbestätigung bereitgestellt werden darf. Sie erkennt ein per Delegation (GDAP) angemeldetes Master001-Konto
    am Claim idp oder an der HTTP-400-Ablehnung von /me ohne Benutzerobjekt und markiert die Sitzung dann als
    delegiert, damit Resolve-TerminationPrerequisite ausschließlich den Claim wids prüft. Lokale Member-Konten bleiben
    für die spätere, rein lesende PIM-Prüfung unverändert. Zuletzt prüft sie die Mindestrestlaufzeit des Tokens. Die
    Funktion aktiviert keine PIM-Rolle, fordert kein neues Token an und sendet keine Schreibanforderung.

    .PARAMETER Session
    Die angemeldete, über Use-GovernanceSession aktive Member-Sitzung.

    .OUTPUTS
    PSCustomObject mit AccountMode (Delegation oder Local), Detected (Token, Refusal oder Principal) und
    RemainingMinutes.

    .NOTES
    Eine primäre Member-Rolle (RoleName, RoleDefinitionId) wird bewusst nicht gesetzt. Complete-TerminationRole erkennt
    daran die reine Beziehungsverwaltungs-Sitzung und übernimmt nach einer PIM-Aktivierung die Beendigungsrolle als
    einzige Pflichtrolle ins neue Token.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    Assert-ActiveSession -Session $Session
    Assert-SessionKind -Kind Member -Operation 'Initialize-RelationshipManagementSession'

    if ($null -eq $Session.Claims) {
        throw (
            "Die Sitzung für den Tenant '$($Session.TenantFqdn)' ist nicht angemeldet; vor der Vorbereitung der " +
            'Beziehungsverwaltung muss Connect-GovernanceTenant laufen.'
        )
    }

    $fqdn = [string] $Session.TenantFqdn
    $accountMode = 'Local'
    $detected = 'Principal'

    # Delegierte Master001-Konten zuerst am Token erkennen; erst danach /me lesen, um HTTP 400 ohne Benutzerobjekt zu vermeiden.
    if (Test-MasterAccount -Claims $Session.Claims -MasterTenantId ([string] $Session.ForbiddenTenantId)) {
        $accountMode = 'Delegation'
        $detected = 'Token'
    }
    else {
        try {
            $null = Get-SignedInPrincipalId
        }
        catch {
            if (-not (Test-NoUserObjectFailure -ErrorRecord $_)) {
                $failure = Get-PimFailureMessage -ErrorRecord $_

                if ($null -ne $_.Exception.Data) {
                    $_.Exception.Data['GovernanceFriendlyMessage'] = (
                        "Das angemeldete Konto konnte in '$fqdn' für die Beziehungsverwaltung nicht gelesen werden: $failure"
                    )
                }

                Register-GovernanceOperationError -ErrorRecord $_ -Tenant $fqdn
                throw
            }

            $accountMode = 'Delegation'
            $detected = 'Refusal'
        }
    }

    if ($accountMode -eq 'Delegation') {
        $Session.RoleDelegated = $true
        $Session.RoleActivated = $false
        $Session.RoleAssignmentType = 'Delegation'
        $Session.ForbiddenRetryRemaining = 0
        Write-Log -Detail -Message (
            "Das Konto '$($Session.Account)' meldet sich in '$fqdn' per Delegation an ($detected). Die Rolle zum " +
            'Beenden wird ausschließlich im Claim wids geprüft; PIM wird dafür nicht abgefragt und nichts aktiviert.'
        )
    }
    else {
        Write-Log -Detail -Message (
            "Das Konto '$($Session.Account)' besitzt in '$fqdn' ein eigenes Benutzerobjekt. Die Rolle zum Beenden wird " +
            'vor der ersten Rückfrage nur lesend in PIM geprüft und frühestens nach der ersten gültigen Bestätigung aktiviert.'
        )
    }

    $lifetime = Assert-SessionLifetime -Session $Session
    Save-GovernanceAuthenticationContext -Session $Session

    return [pscustomobject]@{
        AccountMode      = $accountMode
        Detected         = $detected
        RemainingMinutes = [int] $lifetime.RemainingMinutes
    }
}

function Get-RoleUsedText {
    <#
    .SYNOPSIS
    Erzeugt die Rollenbeschreibung einer Member-Sitzung (inkl. Delegationszusatz und Beendigungsrolle) für Ergebnisobjekte.

    .DESCRIPTION
    Diese reine Formatierungsfunktion liest aus dem Sitzungsobjekt eines Member-Tenants die genutzte primäre Rolle und
    optional die bereitgestellte Beendigungsrolle aus, ergänzt bei GDAP den Zusatz (Delegation) und liefert den Text für
    New-MemberResult. Sie ruft Microsoft Graph nicht auf und verändert keine Daten.

    .PARAMETER Session
    Das Member-Sitzungsobjekt.

    .OUTPUTS
    System.String. Die lesbare Bezeichnung der im Lauf eingesetzten Rolle(n).

    .NOTES
    Erhält das bestehende Feldformat RoleUsed im Ergebnisobjekt vollständig.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $roleText = [string] (Get-SafeProperty -InputObject $Session -Name 'RoleName')

    if ($roleText -and [bool] (Get-SafeProperty -InputObject $Session -Name 'RoleDelegated' -Default $false)) {
        $roleText = "$roleText (Delegation)"
    }

    $terminationText = [string] (Get-SafeProperty -InputObject $Session -Name 'TerminationRoleName')

    if ($terminationText -and [bool] (Get-SafeProperty -InputObject $Session -Name 'TerminationRoleReady' -Default $false)) {
        if ([bool] (Get-SafeProperty -InputObject $Session -Name 'TerminationRoleDelegated' -Default $false)) {
            $terminationText = "$terminationText (Delegation)"
        }

        $roleText = "$roleText; Beenden: $terminationText"
    }

    return $roleText
}

function Test-RoleActivatedInRun {
    <#
    .SYNOPSIS
    Prüft, ob in dieser Sitzung die reguläre Rolle oder die Beendigungsrolle aktiv über PIM aktiviert wurde.

    .DESCRIPTION
    Diese Hilfsfunktion berechnet auf Erfolgs- und Fehlerpfaden eines Members zuverlässig das boolesche Ergebnisfeld
    RoleActivated, damit auch nach einem späteren Abbruch dokumentiert bleibt, ob das Skript eine PIM-Aktivierung
    ausgelöst hat. Sie arbeitet rein im Speicher ohne Microsoft-Graph-Aufruf und verändert keinen Zustand.

    .PARAMETER Session
    Das zu prüfende Sitzungsobjekt. Darf im frühen Fehlerfall $null sein.

    .OUTPUTS
    System.Boolean. $true, falls RoleActivated oder TerminationRoleActivated auf der Sitzung gesetzt ist, sonst $false.

    .NOTES
    Bei reiner GDAP-Delegation oder bereits ausreichend lang aktiver Rolle liefert die Funktion stets $false.
    #>
    param(
        [AllowNull()]
        [object] $Session
    )

    if ($null -eq $Session) {
        return $false
    }

    return [bool] (
        (Get-SafeProperty -InputObject $Session -Name 'RoleActivated' -Default $false) -or
        (Get-SafeProperty -InputObject $Session -Name 'TerminationRoleActivated' -Default $false)
    )
}

function Initialize-GovernanceRole {
    <#
    .SYNOPSIS
    Bereitet die Verzeichnisrolle einer angemeldeten Master001- oder Member-Sitzung per Delegation oder PIM vollständig vor.

    .DESCRIPTION
    Diese zentrale Rollenfunktion wird unmittelbar nach Connect-GovernanceTenant in jedem Operator-Skript und im
    Gesamtlauf aufgerufen. Bei Member-Sitzungen prüft sie vor jedem Graph-Aufruf, ob ein delegiertes Master001-Konto die
    Rolle bereits im Token trägt (Initialize-DelegatedRole). Andernfalls liest sie über Microsoft Graph v1.0 (/me und
    PIM-Zeitplaninstanzen) aktive und berechtigte Rollen, registriert in Master001 die Rollen-IDs, aktiviert bei Bedarf
    berechtigte Rollen oder erneuert bald ablaufende Rollen (nur mit -RenewExpiringRole), holt bei fehlendem wids-Eintrag
    ein frisches Token und prüft Lesezugriff sowie Mindestrestlaufzeit. Unter -WhatIf überspringt sie PIM-Schreibaufrufe
    und setzt RoleSkippedByWhatIf.

    .PARAMETER Session
    Die angemeldete, aktuell über Use-GovernanceSession aktive Master- oder Member-Sitzung.

    .PARAMETER DurationMinutes
    Optionale PIM-Aktivierungsdauer (1 bis 1440 Minuten); ohne Angabe legt der Tenant die Dauer fest.

    .PARAMETER DurationProvider
    Optionaler, vom Launcher explizit übergebener ScriptBlock. Er bindet die Konsoleneingabe und alle Status-Hilfen
    außerhalb von Pim.ps1 als konkrete Befehle, liefert erst bei einer tatsächlich notwendigen PIM-Aktivierung oder
    -Erneuerung Minuten und wird nicht als versteckte Namensabhängigkeit aus dem PIM-Modul gesucht. Er wird nur
    verwendet, wenn DurationMinutes nicht direkt übergeben wurde.

    .PARAMETER AccessCapability
    Fachliche Zugriffskategorie der Rollenprüfung. RequestAcceptance verwendet den Request-Endpunkt und hält PIM-/
    Rollenauswahl für das Annehmen von Governance Requests getrennt von Beziehungsterminierung. Bei RequestAcceptance
    prüft Initialize-GovernanceRole nach PIM ausschließlich Tenant, Konto, Pflichtscope und wids; die anschließende
    request-spezifische Member-Abfrage und der echte PATCH liefern die autoritative Operationsprüfung.
    TemplateManagement, RelationshipRead und ComparisonRead verschieben die Endpoint-Prüfung in den direkt folgenden
    einmaligen
    Inventarabruf, damit eine getrennte Leseprobe keine zweite vollständige Sammlung erzeugt.

    .PARAMETER RenewExpiringRole
    Erlaubt das Deaktivieren und Neuaktivieren einer per PIM aktivierten Rolle mit weniger als 15 Minuten Restlaufzeit.

    .PARAMETER Justification
    Begründungstext für PIM-Aktivierungen oder -Erneuerungen.

    .PARAMETER TicketNumber
    Optionale Ticketnummer für PIM.

    .PARAMETER TicketSystem
    Optionales Ticketsystem für PIM.

    .PARAMETER ActivationTimeoutSeconds
    Zeitlimit in Sekunden für das Abwarten von PIM-Zustandswechseln (Standard: 60).

    .OUTPUTS
    Kein Rückgabewert. Befüllt RoleName, RoleDefinitionId, RoleActivated, RoleDelegated, RoleEndUtc und RoleReady auf Session.

    .NOTES
    Die separate Beendigungsrolle im Member wird erst später bedarfsgesteuert in Resolve-TerminationPrerequisite geprüft.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [ValidateRange(1, 1440)]
        [int] $DurationMinutes,

        [scriptblock] $DurationProvider,

        [ValidateSet('RequestAcceptance', 'MaintenanceRequestAcceptance', 'RelationshipRead', 'ComparisonRead', 'MaintenanceUpdate', 'InvitationManagement', 'GeneralGovernanceRead', 'TemplateManagement', 'TokenValidationOnly')]
        [string] $AccessCapability = 'GeneralGovernanceRead',

        [switch] $RenewExpiringRole,

        [ValidateNotNullOrEmpty()]
        [string] $Justification = $script:DefaultActivationJustification,

        [string] $TicketNumber = '',

        [string] $TicketSystem = '',

        [int] $ActivationTimeoutSeconds = 60
    )

    Assert-ActiveSession -Session $Session

    if ($null -eq $Session.Claims) {
        throw (
            "Die Sitzung für den Tenant '$($Session.TenantFqdn)' ist nicht angemeldet; vor der Rollenvorbereitung " +
            'muss Connect-GovernanceTenant laufen.'
        )
    }

    $fqdn = $Session.TenantFqdn
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $delegatedRole = [pscustomobject]@{ Decision = 'None' }

    # Vor jedem Graph-Aufruf im Member prüfen, ob ein delegiertes Master001-Konto die Rolle bereits im Claim wids trägt.
    if ($Session.Kind -eq 'Member') {
        $delegatedRole = Resolve-DelegatedRole -Claims $Session.Claims

        if ($delegatedRole.Decision -eq 'Delegated' -and (Test-MasterAccount -Claims $Session.Claims -MasterTenantId $Session.ForbiddenTenantId)) {
            Initialize-DelegatedRole -Session $Session -Role $delegatedRole -Detected Token -AccessCapability $AccessCapability

            return
        }
    }

    # PIM-Zuweisungen des angemeldeten Kontos lesen; Konten ohne Benutzerobjekt im Member im catch abfangen.
    try {
        $principal = Get-SignedInPrincipalId
        $activeAssignments = @(Get-GovernanceRoleInstance -Kind Active)
        $activeRoles = @($activeAssignments | Where-Object { $null -ne $_ })
        $eligibleRoles = @()

        # Microsoft Graph bzw. die Engine kann value als fehlenden Wert, genau ein Objekt oder eine Liste liefern.
        # Die Rollenfilterung läuft daher vollständig über ein explizites Array; Count wird nie direkt am gefilterten
        # Einzelobjekt gelesen, da ein PSCustomObject unter StrictMode keine Count-Eigenschaft garantieren muss.
        [object[]] $primaryActiveMatches = @(
            $activeRoles | Where-Object { [string]::Equals([string] $_.RoleName, $script:PrimaryGovernanceRoleName, $comparison) }
        )
        [object[]] $primaryActive = @($primaryActiveMatches)

        if (@($primaryActive).Count -eq 0) {
            $eligibleAssignments = @(Get-GovernanceRoleInstance -Kind Eligible)
            $eligibleRoles = @($eligibleAssignments | Where-Object { $null -ne $_ })
        }
    }
    catch {
        if ($Session.Kind -eq 'Member' -and (Test-NoUserObjectFailure -ErrorRecord $_)) {
            if ($delegatedRole.Decision -eq 'Delegated') {
                Initialize-DelegatedRole -Session $Session -Role $delegatedRole -Detected Refusal -AccessCapability $AccessCapability

                return
            }

            Write-TokenRoleLog -Session $Session

            throw (
                'Das Konto ist ein delegierter Administrator ohne Benutzerobjekt und hat die Rolle nicht im Token. ' +
                'Gruppenmitgliedschaft im Master und die Rolle im Template prüfen.'
            )
        }

        $failure = Get-PimFailureMessage -ErrorRecord $_

        if ($null -ne $_.Exception.Data) {
            $_.Exception.Data['GovernanceFriendlyMessage'] = "Die Prüfung der PIM-Rollen in '$fqdn' ist fehlgeschlagen: $failure"
        }

        Register-GovernanceOperationError -ErrorRecord $_ -Tenant $fqdn

        # Direktaufrufe behalten ihr bestehendes Fehlerprotokoll; beim Toolkit übernimmt der äußere Dialog die
        # einzige Operatorausgabe, damit derselbe kurze Fehler nicht zweimal direkt hintereinander erscheint.
        if ($null -eq (Get-GovernanceToolkitSessionContext)) {
            Write-Log -Level ERROR -Message "Die Prüfung der PIM-Rollen in '$fqdn' ist fehlgeschlagen: $failure"
        }

        # Der original ErrorRecord trägt InvocationInfo, ScriptStackTrace und InnerException des tatsächlich
        # fehlgeschlagenen Ausdrucks. Ein neues throw mit einer eingebetteten Meldung würde diese Herkunft verlieren.
        throw
    }

    # In Master001 alle gefundenen Rollen-GUIDs für spätere GDAP-Prüfungen registrieren und Zielrolle wählen.
    if ($Session.Kind -eq 'Master') {
        foreach ($listedRole in @($activeRoles) + @($eligibleRoles)) {
            Register-GovernanceRoleId -Name ([string] $listedRole.RoleName) -Id ([string] $listedRole.RoleDefinitionId)
        }
    }

    $role = Resolve-GovernanceRole -ActiveRoles $activeRoles -EligibleRoles $eligibleRoles

    if ($role.Decision -eq 'None') {
        throw (
            "Das Konto '$($Session.Account)' besitzt im Tenant '$fqdn' ($($Session.TenantId)) weder eine aktive noch " +
            "eine in PIM aktivierbare Zuweisung für die Rollen '$($script:PrimaryGovernanceRoleName)' oder " +
            "'$($script:FallbackGovernanceRoleName)'. Ohne eine dieser Rollen können die Handshake-Operationen nicht " +
            'ausgeführt werden.'
        )
    }

    $Session.RoleName = $role.RoleName
    $Session.RoleDefinitionId = $role.RoleDefinitionId

    $operatorMinutes = if ($PSBoundParameters.ContainsKey('DurationMinutes')) { $DurationMinutes } else { $null }
    $activeEntries = @($role.ActiveEntries | Where-Object { $null -ne $_ })
    $lifetime = $null
    $renew = $false
    $remainingText = ''

    if ($role.Decision -eq 'UseActive') {
        $lifetime = Get-RoleLifetime -Entries $activeEntries
        $renew = [bool] $lifetime.TooShort
        $remainingText = if ($null -eq $lifetime.Minutes) { 'unbefristet' } else { "$($lifetime.Minutes) Minuten" }
    }

    if ($role.IsFallback) {
        $usage = if ($role.Decision -eq 'Activate') {
            'ist berechtigt und wird aktiviert'
        }
        elseif ($renew -and $RenewExpiringRole) {
            "ist bereits aktiv, Restlaufzeit $remainingText, und wird erneuert"
        }
        else {
            "ist bereits aktiv, Restlaufzeit $remainingText"
        }
        Write-RoleFallbackWarning -Session $Session -RoleDisplayName ([string] $role.RoleName) -Message (
            "Rückfall auf '$($role.RoleName)' in '$fqdn': '$($script:PrimaryGovernanceRoleName)' ist weder aktiv " +
            "noch in PIM berechtigt. '$($role.RoleName)' $usage; die Rolle ist weitreichender als für den " +
            'Handshake nötig.'
        )
    }

    # Vorab-Leseprobe auf die Tenant-Governance-API ausführen (außer vor einer Erneuerung).
    $heldTokenHasRole = $Session.Claims.Wids -contains $role.RoleDefinitionId

    if (-not $renew -and $AccessCapability -notin @('TokenValidationOnly', 'RequestAcceptance', 'MaintenanceRequestAcceptance', 'TemplateManagement', 'RelationshipRead', 'ComparisonRead', 'MaintenanceUpdate')) {
        $before = Test-GovernanceAccess -Session $Session -Capability $AccessCapability
        $beforeLabel = if ($role.Decision -eq 'Activate') { ' vor der Aktivierung' } else { '' }

        if ($before.Success) {
            Write-Log -Detail -Message "Governance-Lesezugriff in '$fqdn'${beforeLabel}: HTTP 200."
        }
        elseif ($before.StatusCode -eq 403 -and ($role.Decision -eq 'Activate' -or -not $heldTokenHasRole)) {
            Write-Log -Detail -Message (
                "Governance-Lesezugriff in '$fqdn'${beforeLabel}: HTTP 403 (erwartet; die Rolle ist im gehaltenen " +
                'Token noch nicht wirksam).'
            )
        }
        else {
            if ($null -ne $before.ErrorRecord) {
                $before.ErrorRecord.Exception.Data['GovernanceFriendlyMessage'] = (
                    "Der Governance-Lesezugriff ($AccessCapability) in '$fqdn' ist mit der Rolle '$($role.RoleName)' fehlgeschlagen: " +
                    $before.Message
                )
                Register-GovernanceOperationError -ErrorRecord $before.ErrorRecord -Tenant $fqdn
                throw $before.ErrorRecord
            }

            throw "Der Governance-Lesezugriff ($AccessCapability) in '$fqdn' ist mit der Rolle '$($role.RoleName)' fehlgeschlagen: $($before.Message)"
        }
    }

    # Berechtigte Rolle aktivieren oder bald ablaufende Rolle erneuern (unter Berücksichtigung von -WhatIf).
    $activated = $false
    $renewed = $false
    $activationResult = $null

    if ($role.Decision -eq 'Activate' -or $renew) {
        if ($renew) {
            $renewNote = if ($RenewExpiringRole) { 'die Rolle wird erneuert (-RenewExpiringRole)' } else { 'ohne -RenewExpiringRole wird sie nicht erneuert' }
            Write-Log -Message (
                "Rolle '$($role.RoleName)' ist in $fqdn bereits aktiv, Restlaufzeit $remainingText " +
                "(gültig bis $(Format-UtcAndLocalTime -Utc $lifetime.EndUtc)); erforderlich sind mindestens " +
                "$($script:MinimumRemainingMinutes) Minuten, $renewNote."
            )
            Assert-RoleRenewable -Entries $activeEntries -Lifetime $lifetime -TenantFqdn $fqdn
            $requestParameters = @{
                Lifetime          = $lifetime
                RoleEntry         = $role.Entry
                TenantFqdn        = $fqdn
                RenewExpiringRole = [bool] $RenewExpiringRole
            }
            Assert-RenewalRequested @requestParameters
        }

        # Erst nach erfolgreicher Authentifizierung, Rollenauswahl und bestätigtem Erneuerungsbedarf die Dauer ermitteln.
        # Bereits aktive oder ohne -RenewExpiringRole nicht zu erneuernde Rollen fragen den Operator daher nicht.
        if ($null -eq $operatorMinutes -and -not $WhatIfPreference) {
            $resolvedProvider = if ($PSBoundParameters.ContainsKey('DurationProvider')) {
                $DurationProvider
            }
            else {
                $toolkitContext = Get-GovernanceToolkitSessionContext
                Get-SafeProperty -InputObject $toolkitContext -Name 'RoleActivationDurationProvider'
            }

            if ($null -ne $resolvedProvider) {
                if ($role.Decision -eq 'Activate') {
                    Write-Log -Message "Die Rolle '$($role.RoleName)' ist über PIM verfügbar, aber noch nicht aktiv."
                }

                $operatorMinutes = [int] (& $resolvedProvider $Session $role.Entry)

                if ($operatorMinutes -lt 1 -or $operatorMinutes -gt 1440) {
                    throw "Der PIM-Dauerresolver lieferte '$operatorMinutes' Minuten; zulässig sind 1 bis 1440 Minuten."
                }
            }
        }

        $durationParameters = @{
            RoleEntry       = $role.Entry
            TenantFqdn      = $fqdn
            OperatorMinutes = $operatorMinutes
        }
        $duration = Resolve-ActivationDuration @durationParameters
        $minutes = $duration.Minutes
        $durationText = if ($null -ne $minutes) { "für $minutes Minuten" } else { 'ohne eigene Dauer (der Tenant legt sie fest)' }
        $durationAction = if ($null -ne $minutes) { "Dauer: $minutes Minuten" } else { 'ohne eigene Dauer' }

        if ($renew) {
            $plan = "ist aktiv, hat aber nur noch $remainingText Restlaufzeit, und würde deaktiviert und $durationText neu aktiviert"
            $action = "PIM-Rolle erneuern (deaktivieren, danach aktivieren; $durationAction)"
        }
        else {
            $plan = "ist berechtigt, aber nicht aktiv, und würde $durationText aktiviert"
            $action = "PIM-Rolle aktivieren ($durationAction)"
        }

        if (-not $PSCmdlet.ShouldProcess("$($role.RoleName) ($fqdn)", $action)) {
            Write-Log -Message "WhatIf: Die Rolle '$($role.RoleName)' in $fqdn $plan."
            $Session.RolePlan = $plan
            $Session.RoleSkippedByWhatIf = $true

            return
        }

        if ($renew) {
            $renewalParameters = @{
                PrincipalId    = $principal.Id
                RoleEntry      = $role.Entry
                TenantFqdn     = $fqdn
                Justification  = $Justification
                TicketNumber   = $TicketNumber
                TicketSystem   = $TicketSystem
                TimeoutSeconds = $ActivationTimeoutSeconds
            }

            if ($null -ne $minutes) {
                $renewalParameters.DurationMinutes = $minutes
            }

            $renewedAssignments = @(Invoke-GovernanceRoleRenewal @renewalParameters)
            $activeEntries = @($renewedAssignments | Where-Object { $null -ne $_ })
            $Session.RoleActivationId = ''
            $Session.RoleActivationStatus = ''
            $Session.RoleActivationRoleDefinitionId = ''
            $Session.RoleActivationStartUtc = $null
            $Session.RoleActivationEndUtc = $null
            $activated = $true
            $renewed = $true
            $Session.RoleActivated = $true
            $Session.ForbiddenRetryRemaining = 1
            $grantedMinutes = Get-RoleActivatedMinutes -Entries $activeEntries
            $grantedText = if ($null -ne $grantedMinutes) { "für $grantedMinutes Minuten" } else { 'ohne Ende' }
            Write-Log -Symbol Done -Message "Rolle erneuert: Restlaufzeit vorher $($lifetime.Minutes) Minuten, aktiviert $grantedText"
        }
        else {
            Write-Log -Symbol Action -Message (
                "Die Rolle '$($role.RoleName)' ist in $fqdn noch nicht aktiv. Aktiviere sie über PIM $durationText..."
            )

            $enableParameters = @{
                PrincipalId   = $principal.Id
                RoleEntry     = $role.Entry
                Justification = $Justification
                TicketNumber  = $TicketNumber
                TicketSystem  = $TicketSystem
            }

            if ($null -ne $minutes) {
                $enableParameters.DurationMinutes = $minutes
            }

            $activation = Enable-GovernancePimRole @enableParameters
            $activationResult = $activation
            $activatedAssignments = @(Wait-GovernanceRoleActivation -RoleEntry $role.Entry -TimeoutSeconds $ActivationTimeoutSeconds)
            $activeEntries = @($activatedAssignments | Where-Object { $null -ne $_ })
            $activated = -not $activation.AlreadyActive
            $Session.RoleActivated = $activated
            $untilUtc = Get-RoleEndUtc -Entries $activeEntries
            $untilText = if ($null -ne $untilUtc) { ", gültig bis $(Format-UtcAndLocalTime -Utc $untilUtc)" } else { '' }

            if ($activated) {
                $grantedMinutes = if ($null -eq $minutes) { Get-RoleActivatedMinutes -Entries $activeEntries } else { $null }
                $tenantText = if ($null -ne $grantedMinutes) { ", vom Tenant festgelegte Dauer: $grantedMinutes Minuten" } else { '' }
                Write-Log -Symbol Done -Message "PIM-Rolle '$($role.RoleName)' in $fqdn aktiviert (Status: $($activation.Status)$untilText$tenantText)."
                $Session.ForbiddenRetryRemaining = 1
            }
            else {
                Write-Log -Symbol Info -Message "Rolle '$($role.RoleName)' war in $fqdn bereits aktiv$untilText."
            }
        }
    }
    else {
        $untilText = if ($null -ne $lifetime.EndUtc) { " (gültig bis $(Format-UtcAndLocalTime -Utc $lifetime.EndUtc))" } else { '' }
        Write-Log -Detail -Message "Rolle '$($role.RoleName)' ist in $fqdn bereits aktiv, Restlaufzeit $remainingText$untilText."
    }

    # Sichere Aktivierungsmetadaten vor der ersten Neuanmeldung persistieren. Dadurch kann ein erneuter Aufruf nach
    # abgebrochenem Propagationsdialog dieselbe aktive Zuweisung wiederverwenden, ohne Enable-GovernancePimRole erneut zu senden.
    if (
        $null -ne $activationResult -and
        [string]::Equals(
            [string] $activationResult.Status,
            'Provisioned',
            [System.StringComparison]::OrdinalIgnoreCase
        )
    ) {
        $activationMetadata = Get-GovernanceRoleAssignmentMetadata -Entries $activeEntries
        $Session.RoleActivationId = [string] $activationResult.RequestId
        $Session.RoleActivationStatus = [string] $activationResult.Status
        $Session.RoleActivationRoleDefinitionId = [string] $role.Entry.RoleDefinitionId
        $Session.RoleActivationStartUtc = $activationMetadata.StartUtc
        $Session.RoleActivationEndUtc = $activationMetadata.EndUtc
        Save-GovernanceAuthenticationContext -Session $Session
    }

    # Token-Präsenz im Claim wids sicherstellen und nach Aktivierung/Tokenwechsel Zugriff sowie Restlaufzeit bestätigen.
    $refreshed = $false
    $heldWids = @(Get-SafeArray -InputObject $Session.Claims -Name 'Wids')

    if ($renewed) {
        $null = Update-GovernanceSessionToken -Session $Session -RoleEntry $role.Entry -AfterRenewal
        $refreshed = $true
    }
    elseif ($heldWids -contains [string] $role.Entry.RoleDefinitionId) {
        Write-Log -Detail -Message "Das Zugriffstoken enthält die Rolle '$($role.RoleName)' (Claim wids)."
    }
    else {
        $null = Update-GovernanceSessionToken -Session $Session -RoleEntry $role.Entry
        $refreshed = $true
    }

    if (($activated -or $refreshed) -and $AccessCapability -notin @('TokenValidationOnly', 'RequestAcceptance', 'MaintenanceRequestAcceptance', 'TemplateManagement', 'RelationshipRead', 'ComparisonRead', 'MaintenanceUpdate')) {
        $after = Test-GovernanceAccess -Session $Session -Capability $AccessCapability

        if (-not $after.Success) {
            $friendly = (
                "Der Governance-Lesezugriff ($AccessCapability) in '$fqdn' schlägt auch mit der Rolle '$($role.RoleName)' im Token " +
                "fehl: $($after.Message)"
            )

            if ($null -ne $after.ErrorRecord) {
                $after.ErrorRecord.Exception.Data['GovernanceFriendlyMessage'] = $friendly
                Register-GovernanceOperationError -ErrorRecord $after.ErrorRecord -Tenant $fqdn
                throw $after.ErrorRecord
            }

            throw $friendly
        }

        Write-Log -Detail -Message "Governance-Lesezugriff in '$fqdn' mit der Rolle im Token: HTTP 200."
    }

    # Für TemplateManagement, RelationshipRead und ComparisonRead liefert der direkt folgende Inventarabruf die fachliche
    # Zugriffprüfung. Einen einmaligen 403-Retry nach einer frischen PIM-Aktivierung deshalb bis dahin erhalten.
    if ($AccessCapability -notin @('TemplateManagement', 'RelationshipRead', 'ComparisonRead', 'MaintenanceUpdate')) {
        $Session.ForbiddenRetryRemaining = 0
    }
    $Session.RoleActivated = $activated
    $roleMetadata = Get-GovernanceRoleAssignmentMetadata -Entries $activeEntries
    $Session.RoleStartUtc = $roleMetadata.StartUtc
    $Session.RoleEndUtc = $roleMetadata.EndUtc
    $Session.RoleExpirationUtc = $roleMetadata.EndUtc
    $Session.RoleAssignmentType = [string] $roleMetadata.AssignmentType
    $Session.RoleAssignments = @(
        @($activeRoles | Where-Object {
                $null -ne $_ -and
                -not [string]::Equals(
                    [string] $_.RoleDefinitionId,
                    [string] $role.RoleDefinitionId,
                    [System.StringComparison]::OrdinalIgnoreCase
                )
            }) +
        @($activeEntries)
    )
    $sessionLifetime = Assert-SessionLifetime -Session $Session
    $Session.RoleReady = $true
    Save-GovernanceAuthenticationContext -Session $Session

    $stateText = if ($renewed) { 'erneuert' } elseif ($activated) { 'neu aktiviert' } else { 'bereits aktiv' }
    Write-Log -Detail -Message (
        "Rolle '$($role.RoleName)' in ${fqdn}: $stateText; Restlaufzeit $($sessionLifetime.RemainingMinutes) Minuten " +
        "(begrenzt durch: $($sessionLifetime.LimitedBy)); Anmeldungen: $($Session.SignInCount)."
    )
    Write-GovernanceRoleReadyStatus -RoleEntry $role.Entry -State $stateText -Session $Session
}

function Resolve-TerminationRolePlan {
    <#
    .SYNOPSIS
    Wählt aus PIM-Zuweisungen die Rolle zum Beenden von Beziehungen im Member und erkennt Gleichheit mit der Primärrolle.

    .DESCRIPTION
    Diese reine Entscheidungsfunktion bestimmt in Resolve-TerminationPrerequisite für Member-Konten mit Benutzerobjekt
    ohne erneuten Graph-Aufruf die Beendigungsrolle nach Priorität (Tenant Governance Relationship Administrator vor
    Global Administrator; Tenant Governance Administrator gilt nie). Ist die gefundene Rolle identisch mit der bereits
    vorbereiteten Member-Rolle (z. B. Global Administrator), setzt sie Same = $true, um Doppelaktivierungen zu vermeiden.

    .PARAMETER ActiveRoles
    Die aktiven PIM-Zuweisungen inkl. Beendigungsrolle.

    .PARAMETER EligibleRoles
    Die berechtigten PIM-Zuweisungen inkl. Beendigungsrolle.

    .PARAMETER PrimaryRole
    Die bereits aktive primäre Rolle der Member-Sitzung mit RoleName und RoleDefinitionId.

    .OUTPUTS
    PSCustomObject aus Resolve-GovernanceRole ergänzt um die boolesche Eigenschaft Same.

    .NOTES
    Wird ausschließlich für die Beendigungsvorbereitung im Member-Tenant verwendet.
    #>
    param(
        [object[]] $ActiveRoles = @(),

        [object[]] $EligibleRoles = @(),

        [Parameter(Mandatory)]
        [object] $PrimaryRole
    )

    $ActiveRoles = @($ActiveRoles | Where-Object { $null -ne $_ })
    $EligibleRoles = @($EligibleRoles | Where-Object { $null -ne $_ })
    $plan = Resolve-GovernanceRole -ActiveRoles $ActiveRoles -EligibleRoles $EligibleRoles -RoleOrder $script:TerminationRoleNames
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $same = ($plan.Decision -ne 'None') -and
        [string]::Equals([string] $plan.RoleDefinitionId, [string] $PrimaryRole.RoleDefinitionId, $comparison)

    return ($plan | Add-Member -NotePropertyName Same -NotePropertyValue $same -PassThru)
}
