#Requires -Version 7.6

<#
.SYNOPSIS
    Kandidatenermittlung, Einzelbestätigung, Rollenschutz und sicheres Beenden verwaister oder leerer Beziehungen.

.DESCRIPTION
    Dieses Modul kapselt sämtliche Sicherheits-, Auswahl-, Rückfrage- und Ausführungsschritte zum Beenden verwaister
    (Orphan) und leerer (Empty) Governance-Beziehungen zwischen Master001 und einem Member-Tenant. Es verwendet niemals
    ShouldProcess (damit -Confirm:$false niemals automatisch beendet), erzwingt je Beziehung einzeln die Eingabe der
    ersten acht Zeichen der Beziehungs-ID, aktiviert eine PIM-Beendigungsrolle erst nach der ersten gültigen
    Bestätigung, liest Templates und Beziehungen unmittelbar vor dem PATCH erneut in Master001 nach, verhindert eine
    GDAP-Selbstaussperrung und prüft in Master001 mit Backoff, dass die Beziehung nicht mehr aktiv ist.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Interaktivitätserkennung und getippte 8-Zeichen-Einzelbestätigung
# ---------------------------------------------------------------------------

function Test-InteractiveHost {
    <#
    .SYNOPSIS
    Prüft zuverlässig, ob die laufende PowerShell-Sitzung interaktive Benutzereingaben an der Konsole erlaubt.

    .DESCRIPTION
    Diese Sicherheitsfunktion schützt sowohl die Beendigungsrückfrage (Get-TerminationPromptMode) als auch interaktive
    Parameterabfragen (Read-GovernanceOperatorInput) davor, in unbeaufsichtigten Prozessen, unter -NonInteractive oder
    bei umgeleiteter Standardeingabe auf eine Eingabe zu warten. Sie arbeitet rein lokal ohne Bezug zu Master001 oder
    einem Member-Tenant und ohne Microsoft-Graph-Aufruf und entscheidet im Zweifel konservativ auf $false.

    .PARAMETER UserInteractive
    Prüfwert für [Environment]::UserInteractive (für Offline-Tests überschreibbar).

    .PARAMETER CommandLineArgument
    Kommandozeilenargumente des Prozesses zur Erkennung von -NonInteractive.

    .PARAMETER HostName
    Name des aktuellen PowerShell-Hosts.

    .PARAMETER TestInputRedirected
    Skriptblock zur Abfrage von [Console]::IsInputRedirected.

    .OUTPUTS
    System.Boolean. $true bei interaktiver Benutzersitzung, sonst $false.

    .NOTES
    Die optionalen Parameter besitzen die Laufzeitwerte als Standard und dienen deterministischen Offline-Pester-Tests.
    #>
    param(
        [bool] $UserInteractive = [Environment]::UserInteractive,

        [string[]] $CommandLineArgument = [Environment]::GetCommandLineArgs(),

        [string] $HostName = $Host.Name,

        [scriptblock] $TestInputRedirected = { [Console]::IsInputRedirected }
    )

    if (-not $UserInteractive) {
        return $false
    }

    foreach ($argument in $CommandLineArgument) {
        if ($argument -match '(?i)^[-/]noni') {
            return $false
        }
    }

    if ($HostName -eq 'ConsoleHost') {
        try {
            if (& $TestInputRedirected) {
                return $false
            }
        }
        catch {
            return $false
        }
    }

    return $true
}

function Get-TerminationPromptMode {
    <#
    .SYNOPSIS
    Ermittelt den Sicherheitsmodus für Beendigungsrückfragen: Ask, WhatIf, ConfirmOff oder NonInteractive.

    .DESCRIPTION
    Da das Beenden einer Governance-Beziehung im Member-Tenant nicht umkehrbar ist, verwendet die Beendigungslogik
    bewusst kein ShouldProcess: Sowohl -WhatIf als auch -Confirm:$false (ConfirmPreference = None) und nicht interaktive
    Sitzungen führen dazu, dass nichts beendet wird. Nur im Modus Ask stellt Invoke-TerminationPhase einzeln je
    Beziehung die Bestätigungsfrage. Die Funktion arbeitet rein lokal ohne Microsoft-Graph-Aufruf.

    .OUTPUTS
    System.String. Einer der Werte WhatIf, ConfirmOff, NonInteractive oder Ask.

    .NOTES
    Garantiert, dass Automatisierungsläufe mit -Confirm:$false niemals unbeabsichtigt Beziehungen terminieren.
    #>
    param()

    if ($WhatIfPreference) {
        return 'WhatIf'
    }

    if ($ConfirmPreference -eq 'None') {
        return 'ConfirmOff'
    }

    if (-not (Test-InteractiveHost)) {
        return 'NonInteractive'
    }

    return 'Ask'
}

function Read-TerminationAnswer {
    <#
    .SYNOPSIS
    Liest an der Konsole genau eine Zeile für die Einzelbestätigung zum Beenden einer Governance-Beziehung.

    .DESCRIPTION
    Diese Eingabefunktion wird ausschließlich aus Invoke-TerminationPhase aufgerufen, um für jeweils eine konkrete
    Beziehung im Member-Tenant die ersten acht Zeichen ihrer Beziehungs-ID vom Operator einzulesen. Es gibt keine
    Sammelbestätigung für mehrere Beziehungen. Sie arbeitet lokal über ReadLine() der Host-UI ohne Microsoft-Graph-Aufruf;
    Lesefehler werden als Warnung protokolliert und sicher als leere Antwort (Nein) gewertet.

    .PARAMETER RelationshipId
    Die vollständige ID der zur Beendigung angebotenen Beziehung.

    .PARAMETER ExpectedInput
    Die erwarteten ersten acht Zeichen der Beziehungs-ID.

    .PARAMETER Prompt
    Der dem Operator ausgegebene Aufforderungstext.

    .PARAMETER Detail
    Die vorab protokollierten Detailzeilen des Kandidaten.

    .PARAMETER HostUi
    Optionale Host-UI-Referenz für Offline-Tests (Standard: $Host.UI).

    .OUTPUTS
    System.String. Die unveränderte Benutzereingabe oder eine leere Zeichenfolge (gilt als Ablehnung).

    .NOTES
    PipelineStoppedException (Strg+C) wird unverändert weitergereicht, damit der Operator jederzeit abbrechen kann.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RelationshipId,

        [Parameter(Mandatory)]
        [string] $ExpectedInput,

        [Parameter(Mandatory)]
        [string] $Prompt,

        [string[]] $Detail = @(),

        [AllowNull()]
        [object] $HostUi = $null
    )

    $null = $RelationshipId, $ExpectedInput, $Prompt, $Detail
    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }

    # Einzelne Eingabezeile lesen; jeder Fehler außer Strg+C führt konservativ zu einer leeren Antwort (Nein).
    try {
        $typed = $ui.ReadLine()
    }
    catch [System.Management.Automation.PipelineStoppedException] {
        throw
    }
    catch {
        Write-Log -Level WARN -Message (
            'Die Rückfrage zum Beenden konnte nicht gelesen werden und gilt als Nein: ' +
            (Protect-SensitiveText -Value $_.Exception.Message)
        )

        return ''
    }

    if ($null -eq $typed) {
        return ''
    }

    return [string] $typed
}

function Test-TerminationConfirmation {
    <#
    .SYNOPSIS
    Prüft zeichengenau (Ordinal), ob die Eingabe des Operators den erwarteten ersten acht Zeichen der Beziehungs-ID gleicht.

    .DESCRIPTION
    Diese reine Prüffunktion wertet in Invoke-TerminationPhase die Rückgabe von Read-TerminationAnswer aus. Nur eine
    exakte Zeichenübereinstimmung (inkl. Groß-/Kleinschreibung, ohne zusätzliche Leerzeichen) gilt als Zustimmung; jede
    andere Eingabe wie Leerzeile oder das Wort ja bedeutet Nein. Kein Microsoft-Graph-Aufruf.

    .PARAMETER TypedInput
    Der vom Operator eingegebene Wert. Darf $null sein.

    .PARAMETER ExpectedInput
    Die erwarteten ersten acht Zeichen der Beziehungs-ID.

    .OUTPUTS
    System.Boolean. $true ausschließlich bei exakter Übereinstimmung, sonst $false.

    .NOTES
    Rein deterministische Berechnung ohne Seiteneffekte.
    #>
    param(
        [AllowNull()]
        [object] $TypedInput,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $ExpectedInput
    )

    if ($TypedInput -isnot [string] -or $TypedInput.Length -eq 0) {
        return $false
    }

    return [string]::Equals($TypedInput, $ExpectedInput, [System.StringComparison]::Ordinal)
}

# ---------------------------------------------------------------------------
# Snapshot-Auswertung, Rollenabdeckung und Kandidatenauswahl (Orphan / Empty)
# ---------------------------------------------------------------------------

function Get-SnapshotRoleName {
    <#
    .SYNOPSIS
    Extrahiert die eindeutigen Rollennamen (ersatzweise Rollen-IDs) aus dem policySnapshot einer Beziehung.

    .DESCRIPTION
    Diese reine Hilfsfunktion ermittelt für Kandidatenlisten (Get-TerminationCandidate) und Beendigungsrückfragen,
    welche delegierten Verzeichnisrollen eine Beziehung im Member-Tenant bereitstellt. Sie arbeitet rein im Speicher
    ohne Microsoft-Graph-Aufruf und verändert keine Objekte.

    .PARAMETER Snapshot
    Das policySnapshot-Objekt einer Governance-Beziehung. Darf $null sein.

    .OUTPUTS
    System.String[]. Eindeutige Liste der Rollennamen bzw. Rollen-IDs; Aufruf immer mit @(...).

    .NOTES
    Ein leerer oder fehlender Snapshot liefert ein leeres Array.
    #>
    param(
        [AllowNull()]
        [object] $Snapshot
    )

    $names = [System.Collections.Generic.List[string]]::new()

    foreach ($assignment in @(Get-SafeArray -InputObject $Snapshot -Name 'delegatedAdministrationRoleAssignments')) {
        foreach ($roleTemplate in @(Get-SafeArray -InputObject $assignment -Name 'roleTemplates')) {
            $name = ([string] (Get-SafeProperty -InputObject $roleTemplate -Name 'name')).Trim()

            if (-not $name) {
                $name = ([string] (Get-SafeProperty -InputObject $roleTemplate -Name 'id')).Trim()
            }

            if ($name -and -not $names.Contains($name)) {
                $names.Add($name)
            }
        }
    }

    return $names.ToArray()
}

function Get-SnapshotApplicationText {
    <#
    .SYNOPSIS
    Formatiert die im policySnapshot einer Beziehung enthaltenen mehrinstanzenfähigen Anwendungen als Textliste.

    .DESCRIPTION
    Diese reine Hilfsfunktion bereitet für Get-TerminationCandidate und Get-TerminationPromptContext die im Member-Tenant
    bereitgestellten Anwendungen im Format Anzeigename (appId) auf. Sie arbeitet lokal im Speicher ohne Graph-Aufruf.

    .PARAMETER Snapshot
    Das policySnapshot-Objekt einer Governance-Beziehung. Darf $null sein.

    .OUTPUTS
    System.String[]. Eindeutige Liste der formatierten Anwendungsbezeichnungen; Aufruf immer mit @(...).

    .NOTES
    Keine Seiteneffekte.
    #>
    param(
        [AllowNull()]
        [object] $Snapshot
    )

    $applications = [System.Collections.Generic.List[string]]::new()

    foreach ($application in @(Get-SafeArray -InputObject $Snapshot -Name 'multiTenantApplicationsToProvision')) {
        $displayName = ([string] (Get-SafeProperty -InputObject $application -Name 'displayName')).Trim()
        $appId = ([string] (Get-SafeProperty -InputObject $application -Name 'appId')).Trim()
        $entryText = if ($displayName -and $appId) {
            "$displayName ($appId)"
        }
        elseif ($displayName) {
            $displayName
        }
        else {
            $appId
        }

        if ($entryText -and -not $applications.Contains($entryText)) {
            $applications.Add($entryText)
        }
    }

    return $applications.ToArray()
}

function Test-RelationshipGrantsRole {
    <#
    .SYNOPSIS
    Prüft anhand des policySnapshots, ob eine Beziehung eine bestimmte Verzeichnisrolle nach ID oder Name gewährt.

    .DESCRIPTION
    Diese reine Prüffunktion bildet die Grundlage für die Rollenabdeckungsanzeige (Get-SnapshotRoleCoverage), die
    Sortierung von Sitzungsrollenträgern ans Ende und den Schutz vor GDAP-Selbstaussperrung (Get-TerminationLockout).
    Sie wertet ausschließlich den im Speicher vorliegenden Snapshot aus und führt keinen Microsoft-Graph-Aufruf aus.

    .PARAMETER Relationship
    Das zu prüfende Beziehungsobjekt. Darf $null sein.

    .PARAMETER RoleDisplayName
    Optionaler Anzeigename der gesuchten Verzeichnisrolle.

    .PARAMETER RoleDefinitionId
    Optionale Rollendefinitions-GUID der gesuchten Verzeichnisrolle.

    .OUTPUTS
    System.Boolean. $true, wenn der Snapshot die Rolle per ID oder Anzeigename aufführt, sonst $false.

    .NOTES
    Vergleicht sowohl ID als auch Namen ohne Beachtung der Groß-/Kleinschreibung.
    #>
    param(
        [AllowNull()]
        [object] $Relationship,

        [string] $RoleDisplayName = '',

        [string] $RoleDefinitionId = ''
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $snapshot = Get-SafeProperty -InputObject $Relationship -Name 'policySnapshot'

    foreach ($assignment in @(Get-SafeArray -InputObject $snapshot -Name 'delegatedAdministrationRoleAssignments')) {
        foreach ($roleTemplate in @(Get-SafeArray -InputObject $assignment -Name 'roleTemplates')) {
            $templateId = ([string] (Get-SafeProperty -InputObject $roleTemplate -Name 'id')).Trim()
            $templateName = ([string] (Get-SafeProperty -InputObject $roleTemplate -Name 'name')).Trim()

            if ($RoleDefinitionId -and [string]::Equals($templateId, $RoleDefinitionId, $comparison)) {
                return $true
            }

            if ($RoleDisplayName -and [string]::Equals($templateName, $RoleDisplayName, $comparison)) {
                return $true
            }
        }
    }

    return $false
}

function Get-SnapshotRoleCoverage {
    <#
    .SYNOPSIS
    Teilt die Rollen einer Beziehung in weiterhin durch andere aktive Beziehungen gedeckte (Kept) und entfallende (Dropped) auf.

    .DESCRIPTION
    Diese reine Berechnungsfunktion unterstützt sowohl die Vorab-Folgenabschätzung in Get-TerminationPromptContext als
    auch den Nachbericht in Write-TerminationRoleCoverage. Sie vergleicht die Snapshot-Rollen der betrachteten Beziehung
    mit den Snapshots der übrigen aktiven Beziehungen (RemainingActive), ohne Microsoft Graph oder lokale Member-Rollen
    abzufragen.

    .PARAMETER Relationship
    Die zu bewertende Governance-Beziehung.

    .PARAMETER RemainingActive
    Die übrigen aktiven Beziehungen desselben Members.

    .PARAMETER FallbackRoleName
    Ersatzliste von Rollennamen, falls der Snapshot keine detaillierten roleTemplates enthält.

    .OUTPUTS
    PSCustomObject mit Kept (List[string]) und Dropped (List[string]).

    .NOTES
    Gibt echte Listenobjekte zurück, damit .Count auch bei null oder einem Eintrag stabil bleibt.
    #>
    param(
        [AllowNull()]
        [object] $Relationship,

        [object[]] $RemainingActive = @(),

        [string[]] $FallbackRoleName = @()
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $kept = [System.Collections.Generic.List[string]]::new()
    $dropped = [System.Collections.Generic.List[string]]::new()
    $snapshot = Get-SafeProperty -InputObject $Relationship -Name 'policySnapshot'
    $roleEntries = [System.Collections.Generic.List[object]]::new()

    foreach ($assignment in @(Get-SafeArray -InputObject $snapshot -Name 'delegatedAdministrationRoleAssignments')) {
        foreach ($roleTemplate in @(Get-SafeArray -InputObject $assignment -Name 'roleTemplates')) {
            $rName = ([string] (Get-SafeProperty -InputObject $roleTemplate -Name 'name')).Trim()
            $rId = ([string] (Get-SafeProperty -InputObject $roleTemplate -Name 'id')).Trim()
            $label = if ($rName) { $rName } else { $rId }

            if (-not $label) {
                continue
            }

            if (@($roleEntries | Where-Object { [string]::Equals([string] $_.Label, $label, $comparison) }).Count -eq 0) {
                $roleEntries.Add([pscustomobject]@{ Label = $label; Name = $rName; Id = $rId })
            }
        }
    }

    if ($roleEntries.Count -eq 0) {
        foreach ($rName in @($FallbackRoleName)) {
            if ($rName) {
                $roleEntries.Add([pscustomobject]@{ Label = [string] $rName; Name = [string] $rName; Id = '' })
            }
        }
    }

    foreach ($roleEntry in $roleEntries) {
        $grantedElsewhere = $false

        foreach ($other in @($RemainingActive)) {
            if (Test-RelationshipGrantsRole -Relationship $other -RoleDisplayName ([string] $roleEntry.Name) -RoleDefinitionId ([string] $roleEntry.Id)) {
                $grantedElsewhere = $true
                break
            }
        }

        if ($grantedElsewhere) {
            $kept.Add([string] $roleEntry.Label)
        }
        else {
            $dropped.Add([string] $roleEntry.Label)
        }
    }

    return [pscustomobject]@{ Kept = $kept; Dropped = $dropped }
}

function Test-TerminationEligible {
    <#
    .SYNOPSIS
    Prüft, ob eine Beziehung alle technischen und fachlichen Schutzbedingungen für ein Beendigungsangebot erfüllt.

    .DESCRIPTION
    Diese Schutzfunktion lässt ausschließlich verwaltete aktive Beziehungen mit createdType approvedByAdmin, sicherer
    Beziehungs-ID und nicht-leerer policyId zu. Systembeziehungen (default), addOnTenant-Beziehungen oder Beziehungen
    ohne lesbare policyId werden strikt abgewiesen. Sie arbeitet lokal im Speicher ohne Microsoft-Graph-Aufruf.

    .PARAMETER Relationship
    Das zu prüfende Beziehungsobjekt. Darf $null sein.

    .OUTPUTS
    System.Boolean. $true, wenn die Beziehung grundsätzlich zum Beenden angeboten werden darf, sonst $false.

    .NOTES
    Wird sowohl bei der Kandidatenermittlung als auch unmittelbar vor dem PATCH in Invoke-RelationshipTermination geprüft.
    #>
    param(
        [AllowNull()]
        [object] $Relationship
    )

    if ($null -eq $Relationship -or -not (Test-ManagedRelationship -Relationship $Relationship)) {
        return $false
    }

    $createdType = [string] (Get-SafeProperty -InputObject $Relationship -Name 'createdType')

    if (-not [string]::Equals($createdType, $script:TerminationCreatedType, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }

    $id = [string] (Get-SafeProperty -InputObject $Relationship -Name 'id')

    if ($id -notmatch $script:SafeIdPattern) {
        return $false
    }

    return -not [string]::IsNullOrWhiteSpace((Get-RelationshipPolicy -Relationship $Relationship).PolicyId)
}

function Get-TerminationCandidate {
    <#
    .SYNOPSIS
    Extrahiert aus einem Abgleichergebnis alle zulässigen Orphan- und Empty-Beziehungen als Beendigungskandidaten.

    .DESCRIPTION
    Diese reine Auswahlfunktion wird in Find-GovernanceRelationshipCandidate.ps1 (Menüpunkt [8]), Invoke-MemberPhase2,
    Invoke-TerminationPhase und Select-CurrentTermination aufgerufen. Sie liefert ausschließlich Kandidaten, wenn
    TemplatesLoaded = $true gilt (Schutz vor leeren Template-Antworten), filtert im aktuellen Lauf neu angelegte oder
    erneuerte Beziehungen aus und erzeugt normierte Kandidatenobjekte ohne Microsoft-Graph-Aufruf.

    .PARAMETER Reconciliation
    Das Abgleichergebnis aus Get-ReconciliationPlan.

    .PARAMETER TemplatesLoaded
    Muss $true sein (Master001 lieferte mindestens ein Template), andernfalls wird niemals ein Kandidat angeboten.

    .PARAMETER ExcludeRelationshipId
    Beziehungs-IDs, die im aktuellen Lauf erneuert wurden und ausgeschlossen bleiben.

    .PARAMETER ExcludePolicyId
    Template-IDs, für die im aktuellen Lauf Beziehungen angelegt oder erneuert wurden.

    .OUTPUTS
    System.Object[]. Kandidaten mit Id, PolicyId, Version, Kind (Orphan oder Empty), TemplateName, CreatedUtc, RoleNames, Applications, Relationship und Decision.

    .NOTES
    Beziehungen anderer Gruppen (OtherGroup) werden hier grundsätzlich niemals aufgenommen.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Reconciliation,

        [bool] $TemplatesLoaded = $false,

        [string[]] $ExcludeRelationshipId = @(),

        [string[]] $ExcludePolicyId = @()
    )

    if (-not $TemplatesLoaded) {
        return
    }

    $excludedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $excludedPolicies = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($item in @($ExcludeRelationshipId)) {
        if ($item) {
            [void] $excludedIds.Add([string] $item)
        }
    }

    foreach ($item in @($ExcludePolicyId)) {
        if ($item) {
            [void] $excludedPolicies.Add([string] $item)
        }
    }

    # Orphan- und Empty-Einträge zusammenführen und gegen Test-TerminationEligible sowie Ausschlusslisten prüfen.
    $found = [System.Collections.Generic.List[object]]::new()
    $entries = [System.Collections.Generic.List[object]]::new()

    foreach ($relationship in @(Get-SafeArray -InputObject $Reconciliation -Name 'Orphan')) {
        $entries.Add([pscustomobject]@{ Relationship = $relationship; Kind = 'Orphan'; TemplateName = '' })
    }

    foreach ($entry in @(Get-SafeArray -InputObject $Reconciliation -Name 'Empty')) {
        $entries.Add([pscustomobject]@{
                Relationship = $entry.Relationship
                Kind         = 'Empty'
                TemplateName = [string] $entry.Template.DisplayName
            })
    }

    foreach ($entry in $entries) {
        if (-not (Test-TerminationEligible -Relationship $entry.Relationship)) {
            continue
        }

        $id = [string] (Get-SafeProperty -InputObject $entry.Relationship -Name 'id')
        $policy = Get-RelationshipPolicy -Relationship $entry.Relationship

        if ($excludedIds.Contains($id) -or $excludedPolicies.Contains([string] $policy.PolicyId)) {
            continue
        }

        $snapshot = Get-SafeProperty -InputObject $entry.Relationship -Name 'policySnapshot'
        $createdUtc = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $entry.Relationship -Name 'creationDateTime')
        $found.Add([pscustomobject]@{
                Id           = $id
                PolicyId     = $policy.PolicyId
                Version      = $policy.Version
                Kind         = $entry.Kind
                TemplateName = $entry.TemplateName
                CreatedUtc   = $createdUtc
                RoleNames    = @(Get-SnapshotRoleName -Snapshot $snapshot)
                Applications = @(Get-SnapshotApplicationText -Snapshot $snapshot)
                Relationship = $entry.Relationship
                Decision     = 'Offered'
            })
    }

    return $found.ToArray()
}

function Find-MasterTerminationCandidate {
    <#
    .SYNOPSIS
    Sucht in Master001 rein lesend alle verwaisten (Orphan) und leeren (Empty) Beziehungen für konfigurierte Member.

    .DESCRIPTION
    Diese lesende Discovery-Funktion bedient Find-GovernanceRelationshipCandidate.ps1 (Menüpunkt [8]) innerhalb einer
    aktiven Master001-Sitzung ohne Member-Anmeldung und ohne Rückfragen. Sie führt den Abgleich über
    Invoke-GovernanceRelationshipComparison aus, ermittelt je Member die zulässigen Kandidaten mit
    Get-TerminationCandidate, gibt eine Übersicht über Write-TerminationCandidateList aus und liefert die Kandidaten im
    bestehenden Kandidatenschema (ergänzt um Member und MemberTenantId) zurück.

    .PARAMETER MasterSession
    Die aktive Master001-Sitzung.

    .PARAMETER GoverningTenantFqdn
    Der FQDN des Master001-Tenants.

    .PARAMETER ConfigurationPath
    Pfad zur Konfigurationsdatei governanceRelationships.json.

    .PARAMETER GovernedTenantFqdn
    Optionale Eingrenzung auf einen oder mehrere Member-FQDNs.

    .OUTPUTS
    PSCustomObject-Elemente aus Get-TerminationCandidate ergänzt um Member und MemberTenantId.

    .NOTES
    Vollständig schreibfrei; stellt keine Fragen und verändert weder Master001 noch Member-Tenants.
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

    Assert-SessionKind -Kind Master -Operation 'Find-MasterTerminationCandidate'

    $comparisons = @(
        Invoke-GovernanceRelationshipComparison -MasterSession $MasterSession -GoverningTenantFqdn $GoverningTenantFqdn -ConfigurationPath $ConfigurationPath -GovernedTenantFqdn $GovernedTenantFqdn
    )

    foreach ($item in $comparisons) {
        if ($null -eq $item.Reconciliation) {
            continue
        }

        $candidates = @(
            Get-TerminationCandidate -Reconciliation $item.Reconciliation -TemplatesLoaded ([bool] $item.TemplatesLoaded)
        )
        Write-TerminationCandidateList -Member $item.Member -Candidate $candidates

        foreach ($candidate in $candidates) {
            Set-PlanValue -Plan $candidate -Name 'Member' -Value ([string] $item.Member)
            Set-PlanValue -Plan $candidate -Name 'MemberTenantId' -Value ([string] $item.MemberTenantId)
            $candidate
        }
    }
}

function Get-TerminationTemplateText {
    <#
    .SYNOPSIS
    Formatiert den Template-Namen eines Beendigungskandidaten für Protokollmeldungen oder liefert (keines) bei Orphan.

    .DESCRIPTION
    Diese reine Formatierungsfunktion liefert bei Empty-Kandidaten den in Hochkommata gesetzten Template-Namen und bei
    verwaisten Beziehungen (Orphan) den Platzhalter (keines). Kein Microsoft-Graph-Aufruf, keine Zustandsänderung.

    .PARAMETER Candidate
    Das Kandidatenobjekt aus Get-TerminationCandidate.

    .OUTPUTS
    System.String. Der formatierte Template-Text.

    .NOTES
    Wird in Protokollzeilen und Zusammenfassungen der Beendigungsphase genutzt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Candidate
    )

    if ($Candidate.TemplateName) {
        return "'$($Candidate.TemplateName)'"
    }

    return '(keines)'
}

function Get-TerminationLabel {
    <#
    .SYNOPSIS
    Erstellt die eindeutige Protokollbezeichnung eines Kandidaten aus Beziehungs-ID, policyId und Template.

    .DESCRIPTION
    Diese reine Hilfsfunktion sorgt in allen Bestätigungs-, Übersprung-, Erfolgs- und Ablehnungszeilen der
    Beendigungsphase für eine einheitliche Kennzeichnung jeder Beziehung. Kein Microsoft-Graph-Aufruf.

    .PARAMETER Candidate
    Das Kandidatenobjekt aus Get-TerminationCandidate.

    .OUTPUTS
    System.String. Die vollständige Bezeichnung der Beziehung.

    .NOTES
    Erscheint unter anderem in $script:DeclinedTerminations für die Laufzusammenfassung.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Candidate
    )

    return "Beziehung $($Candidate.Id) (policyId '$($Candidate.PolicyId)', Template $(Get-TerminationTemplateText -Candidate $Candidate))"
}

function Get-TerminationReasonText {
    <#
    .SYNOPSIS
    Formuliert den fachlichen Grund (fehlendes Template mit ID oder leeres Template mit Namen) für die Rückfrage.

    .DESCRIPTION
    Diese reine Hilfsfunktion erklärt dem Operator im Rahmen von Get-TerminationPromptContext präzise, warum eine
    Beziehung zum Beenden vorgeschlagen wird. Kein Microsoft-Graph-Aufruf, keine Zustandsänderung.

    .PARAMETER Candidate
    Das Kandidatenobjekt aus Get-TerminationCandidate.

    .OUTPUTS
    System.String. Die deutsche Begründung für Orphan oder Empty.

    .NOTES
    Keine Seiteneffekte.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Candidate
    )

    if ($Candidate.Kind -eq 'Empty') {
        return "leeres Template $($Candidate.TemplateName)"
    }

    return "kein zugehöriges Template (fehlende Template-ID: $($Candidate.PolicyId))"
}

function Get-TerminationPromptContext {
    <#
    .SYNOPSIS
    Berechnet sämtliche Detailzeilen, Rahmenzeilen, Warnhinweise und die erwartete 8-Zeichen-Eingabe einer Rückfrage.

    .DESCRIPTION
    Diese reine Berechnungsfunktion stellt in Invoke-TerminationPhase vor jeder Einzelrückfrage im Member-Tenant alle
    Entscheidungsgrundlagen zusammen: ID, Tenant, Grund, Snapshot-Daten, Erstellungsdatum, Rollenabdeckung durch andere
    aktive Beziehungen, Warnung bei der letzten aktiven Nicht-Default-Beziehung sowie Hinweis auf GDAP-Rollenträger. Sie
    führt keinen Microsoft-Graph-Aufruf aus und verändert keine Daten.

    .PARAMETER Candidate
    Der aktuell abgefragte Kandidat aus Get-TerminationCandidate.

    .PARAMETER Position
    Laufende Nummer des Kandidaten (1-basiert).

    .PARAMETER Total
    Gesamtzahl der angebotenen Kandidaten dieses Laufs.

    .PARAMETER MemberFqdn
    Der FQDN des Member-Tenants.

    .PARAMETER MemberTenantId
    Die Tenant-GUID des Member-Tenants.

    .PARAMETER ActiveRelationships
    Alle aktuell in Master001 gelesenen Beziehungen des Members zur Berechnung der Rollenabdeckung.

    .PARAMETER ExcludedIds
    Bereits beendete oder ausgeschlossene Beziehungs-IDs.

    .PARAMETER RoleInUse
    Über GDAP-Delegation genutzte Sitzungsrollen aus Get-DelegatedRoleInUse.

    .PARAMETER PlannedNewCount
    Unter -WhatIf geplante neue Beziehungen, die bei der Prüfung auf letzte Beziehung mitgezählt werden.

    .OUTPUTS
    PSCustomObject mit ExpectedInput, Prompt, Detail, BoxRows, IsLastRelationship, IsCarrier und SharedRoles.

    .NOTES
    ExpectedInput umfasst exakt die ersten bis zu acht Zeichen der Beziehungs-ID.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Candidate,

        [Parameter(Mandatory)]
        [int] $Position,

        [Parameter(Mandatory)]
        [int] $Total,

        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [object[]] $ActiveRelationships = @(),

        [string[]] $ExcludedIds = @(),

        [object[]] $RoleInUse = @(),

        [int] $PlannedNewCount = 0
    )

    # Erwartete 8-Zeichen-Kennung, Zeitangaben, Rollen und Anwendungen des Kandidaten aufbereiten.
    $id = [string] $Candidate.Id
    $prefixLength = [Math]::Min(8, $id.Length)
    $expectedInput = $id.Substring(0, $prefixLength)
    $reasonText = Get-TerminationReasonText -Candidate $Candidate
    $versionText = Get-VersionText -Value $Candidate.Version
    $createdUtcValue = Get-SafeProperty -InputObject $Candidate -Name 'CreatedUtc'
    $createdBoxText = if ($null -eq $createdUtcValue) {
        'erstellt: nicht verfügbar'
    }
    else {
        "erstellt $(Format-UtcAndLocalTime -Utc $createdUtcValue)"
    }
    $createdDetailText = if ($null -eq $createdUtcValue) {
        'erstellt: nicht verfügbar'
    }
    else {
        "erstellt am $(Format-UtcAndLocalTime -Utc $createdUtcValue)"
    }
    $roles = @(Get-SafeArray -InputObject $Candidate -Name 'RoleNames')
    $roleText = if ($roles.Count -gt 0) { $roles -join ', ' } else { 'keine' }
    $applications = @(Get-SafeArray -InputObject $Candidate -Name 'Applications')
    $applicationText = if ($applications.Count -gt 0) { $applications -join ', ' } else { 'keine' }
    $consequenceLine = "Beenden entfernt, was diese Beziehung im Member-Tenant bereitgestellt hat ($roleText). Das ist nicht umkehrbar."

    # Verbleibende aktive Beziehungen und Rollenabdeckung nach einem Beenden dieses Kandidaten berechnen.
    $excludedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    [void] $excludedSet.Add($id)

    foreach ($excludedId in @($ExcludedIds)) {
        if ($excludedId) {
            [void] $excludedSet.Add([string] $excludedId)
        }
    }

    $remainingActive = @(
        $ActiveRelationships | Where-Object {
            $null -ne $_ -and
            [string] (Get-SafeProperty -InputObject $_ -Name 'status') -eq 'active' -and
            -not $excludedSet.Contains([string] (Get-SafeProperty -InputObject $_ -Name 'id'))
        }
    )

    $coverage = Get-SnapshotRoleCoverage -Relationship $Candidate.Relationship -RemainingActive $remainingActive -FallbackRoleName $roles
    $sharedRoles = $coverage.Kept
    $droppedRoles = $coverage.Dropped

    $sharedRoleLine = if ($sharedRoles.Count -gt 0 -and $droppedRoles.Count -gt 0) {
        "Eine weitere aktive Beziehung gewährt ebenfalls: $($sharedRoles -join ', '); vollständig entfallen: $($droppedRoles -join ', ')."
    }
    elseif ($sharedRoles.Count -gt 0) {
        "Eine weitere aktive Beziehung gewährt ebenfalls: $($sharedRoles -join ', ')."
    }
    else {
        'Diese Rollen entfallen vollständig.'
    }

    # Warnung bei letzter aktiver Nicht-Default-Beziehung und Trägerhinweis für GDAP-Sitzungsrollen ergänzen.
    $remainingNonDefault = @(
        $remainingActive | Where-Object {
            (Get-RelationshipPolicy -Relationship $_).PolicyId -ne $script:DefaultTemplateId
        }
    ).Count + $PlannedNewCount
    $isLastRelationship = ($remainingNonDefault -le 0)
    $lastRelationshipLine = if ($isLastRelationship) {
        "Warnung: Dies ist die letzte aktive Beziehung außer '$($script:DefaultTemplateId)'; danach besteht im Member keine aktive Beziehung mehr außer '$($script:DefaultTemplateId)'."
    }
    else {
        ''
    }

    $carrierRoles = [System.Collections.Generic.List[string]]::new()

    foreach ($sessionRole in @($RoleInUse)) {
        if (Test-RelationshipGrantsRole -Relationship $Candidate.Relationship -RoleDisplayName ([string] $sessionRole.Name) -RoleDefinitionId ([string] $sessionRole.Id)) {
            $sessionRoleName = [string] $sessionRole.Name

            if (-not $carrierRoles.Contains($sessionRoleName)) {
                $carrierRoles.Add($sessionRoleName)
            }
        }
    }

    $isCarrier = ($carrierRoles.Count -gt 0)
    $carrierLine = if ($isCarrier) {
        "Hinweis: Diese Beziehung trägt die Rolle der aktuellen Sitzung ($($carrierRoles -join ', '), Delegation) und wird zuletzt beendet."
    }
    else {
        ''
    }

    # Detailzeilen für die Logdatei und Rahmenzeilen für die Konsole zusammensetzen.
    $detail = [System.Collections.Generic.List[string]]::new()
    $detail.Add("Beenden $Position von ${Total}: Beziehung (ID: $id) mit dem Tenant $MemberFqdn (Tenant-ID: $MemberTenantId) — Grund: $reasonText.")
    $detail.Add("Snapshot der Beziehung: policyId '$($Candidate.PolicyId)', Version $versionText, $createdDetailText, Rollen: $roleText, Anwendungen: $applicationText.")
    $detail.Add($consequenceLine)
    $detail.Add($sharedRoleLine)

    if ($lastRelationshipLine) {
        $detail.Add($lastRelationshipLine)
    }

    if ($carrierLine) {
        $detail.Add($carrierLine)
    }

    $dot = $script:ConsoleDot
    $boxRows = [System.Collections.Generic.List[object]]::new()
    $boxRows.Add([pscustomobject]@{ Label = 'Beziehung'; Text = $id; Color = '' })
    $boxRows.Add([pscustomobject]@{ Label = 'Tenant'; Text = "$MemberFqdn ($MemberTenantId)"; Color = '' })
    $boxRows.Add([pscustomobject]@{ Label = 'Grund'; Text = $reasonText; Color = 'Yellow' })
    $boxRows.Add([pscustomobject]@{ Label = 'Snapshot'; Text = "policyId $($Candidate.PolicyId) $dot Version $versionText $dot $createdBoxText"; Color = '' })
    $boxRows.Add([pscustomobject]@{ Label = 'Rollen'; Text = $roleText; Color = '' })
    $boxRows.Add([pscustomobject]@{ Label = 'Anwendung'; Text = $applicationText; Color = '' })
    $boxRows.Add([pscustomobject]@{ Label = 'Folge'; Text = $consequenceLine; Color = 'Yellow' })
    $boxRows.Add([pscustomobject]@{ Label = 'Abdeckung'; Text = $sharedRoleLine; Color = if ($sharedRoles.Count -eq 0) { 'Yellow' } else { '' } })

    if ($lastRelationshipLine) {
        $boxRows.Add([pscustomobject]@{ Label = 'Warnung'; Text = ($lastRelationshipLine -replace '^Warnung:\s*', ''); Color = 'Red' })
    }

    if ($carrierLine) {
        $boxRows.Add([pscustomobject]@{ Label = 'Hinweis'; Text = ($carrierLine -replace '^Hinweis:\s*', ''); Color = 'Cyan' })
    }

    $prompt = (
        "Beenden $Position von ${Total}: Zum Beenden der Beziehung $id die ersten $prefixLength Zeichen der " +
        "Beziehungs-ID eingeben ('$expectedInput'); jede andere Eingabe oder Leerzeile bedeutet Nein (Vorgabe: Nein):"
    )

    return [pscustomobject]@{
        ExpectedInput      = $expectedInput
        Prompt             = $prompt
        Detail             = $detail.ToArray()
        BoxRows            = $boxRows.ToArray()
        IsLastRelationship = $isLastRelationship
        IsCarrier          = $isCarrier
        SharedRoles        = $sharedRoles.ToArray()
    }
}

# ---------------------------------------------------------------------------
# Voraussetzungsprüfung, verzögerte Rollenaktivierung, Selbstaussperrung und PATCH
# ---------------------------------------------------------------------------

function Resolve-TerminationPrerequisite {
    <#
    .SYNOPSIS
    Prüft im Member vor der ersten Frage den optionalen Beendigungs-Scope und die Verfügbarkeit der Beendigungsrolle.

    .DESCRIPTION
    Diese lesende Vorprüfung läuft in Invoke-TerminationPhase innerhalb der Member-Sitzung vor der ersten Rückfrage. Sie
    prüft TenantGovernance-Relationship.ReadWrite.All im Token sowie die Rolle Tenant Governance Relationship
    Administrator (ersatzweise Global Administrator): bei GDAP über Initialize-DelegatedTerminationRole im Speicher, bei
    Member-Konten lesend über PIM. Eine nötige PIM-Aktivierung, Erneuerung oder Zweitanmeldung wird noch nicht
    ausgeführt, sondern in Pending zurückgegeben, damit erst nach einer echten Bestätigung aktiviert wird.

    .PARAMETER Session
    Die aktive Member-Sitzung.

    .PARAMETER RenewExpiringRole
    Erlaubt das Vormerken einer Erneuerung für eine bald ablaufende PIM-Beendigungsrolle.

    .OUTPUTS
    PSCustomObject mit Ready (bool), Missing (string[]) und Pending (aufgeschobener PIM-/Anmeldeschritt oder $null).

    .NOTES
    Fehlt eine Voraussetzung, werden alle Kandidaten gesammelt als TerminationSkipped protokolliert, ohne den Member auf Failed zu setzen.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [switch] $RenewExpiringRole
    )

    Assert-ActiveSession -Session $Session
    Assert-SessionKind -Kind Member -Operation 'Resolve-TerminationPrerequisite'

    $fqdn = [string] $Session.TenantFqdn
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $missing = [System.Collections.Generic.List[string]]::new()
    $scopes = @(Get-SafeArray -InputObject $Session.Claims -Name 'Scopes')
    $hasScope = ($scopes -contains $script:TerminationScope)

    if (-not $hasScope) {
        $missing.Add(
            "Berechtigung $($script:TerminationScope) im Token (Voraussetzung; die Administratoreinwilligung wird " +
            'vorab durch Atruvia bereitgestellt)'
        )
    }

    if ([bool] (Get-SafeProperty -InputObject $Session -Name 'TerminationRoleReady' -Default $false)) {
        if (-not $hasScope) {
            return [pscustomobject]@{ Ready = $false; Missing = $missing.ToArray(); Pending = $null }
        }

        return [pscustomobject]@{ Ready = $true; Missing = @(); Pending = $null }
    }

    # Delegationsweg: ausschließlich im gehaltenen Token ohne PIM-Aufruf prüfen.
    if ([bool] (Get-SafeProperty -InputObject $Session -Name 'RoleDelegated' -Default $false)) {
        $delegated = Initialize-DelegatedTerminationRole -Session $Session -ScopePresent $hasScope

        if ($delegated.MissingRole) {
            $missing.Add([string] $delegated.MissingRole)
        }

        return [pscustomobject]@{ Ready = [bool] ($hasScope -and $delegated.Ready); Missing = $missing.ToArray(); Pending = $null }
    }

    # Lokales Member-Konto: PIM-Zuweisungen inkl. Beendigungsrolle rein lesend abfragen.
    try {
        $principal = Get-SignedInPrincipalId
        $activeAssignments = @(Get-GovernanceRoleInstance -Kind Active -IncludeTerminationRole)
        $activeRoles = @($activeAssignments | Where-Object { $null -ne $_ })
        $eligibleRoles = @()
        $terminationActive = @(
            $activeRoles | Where-Object { [string]::Equals([string] $_.RoleName, $script:TerminationRoleName, $comparison) }
        )

        if ($terminationActive.Count -eq 0) {
            $eligibleAssignments = @(Get-GovernanceRoleInstance -Kind Eligible -IncludeTerminationRole)
            $eligibleRoles = @($eligibleAssignments | Where-Object { $null -ne $_ })
        }
    }
    catch {
        $failure = Get-PimFailureMessage -ErrorRecord $_
        $problem = "PIM-Prüfung der Rolle zum Beenden fehlgeschlagen ($failure)"
        $Session.TerminationRoleProblem = $problem
        $missing.Add($problem)

        return [pscustomobject]@{ Ready = $false; Missing = $missing.ToArray(); Pending = $null }
    }

    $primaryRole = [pscustomobject]@{
        RoleName         = [string] $Session.RoleName
        RoleDefinitionId = [string] $Session.RoleDefinitionId
    }
    $plan = Resolve-TerminationRolePlan -ActiveRoles $activeRoles -EligibleRoles $eligibleRoles -PrimaryRole $primaryRole
    $planActiveEntries = @($plan.ActiveEntries | Where-Object { $null -ne $_ })

    if ($plan.Decision -eq 'None') {
        $problem = (
            "aktive oder in PIM aktivierbare Rolle '$($script:TerminationRoleName)' (ersatzweise " +
            "'$($script:FallbackGovernanceRoleName)'; '$($script:PrimaryGovernanceRoleName)' genügt nicht)"
        )
        $Session.TerminationRoleProblem = $problem
        $missing.Add($problem)

        return [pscustomobject]@{ Ready = $false; Missing = $missing.ToArray(); Pending = $null }
    }

    if (-not $hasScope) {
        $Session.TerminationRoleProblem = ($missing -join '; ')

        return [pscustomobject]@{ Ready = $false; Missing = $missing.ToArray(); Pending = $null }
    }

    $heldWids = @(Get-SafeArray -InputObject $Session.Claims -Name 'Wids')

    if ($plan.Same) {
        Write-Log -Detail -Message "Die Rolle '$($plan.RoleName)' dient in '$fqdn' auch zum Beenden von Beziehungen."

        if ($plan.IsFallback) {
            Write-TerminationFallbackWarning -Session $Session -Plan $plan
        }

        $sameActivated = [bool] (Get-SafeProperty -InputObject $Session -Name 'RoleActivated' -Default $false)
        Set-TerminationRoleState -Session $Session -Plan $plan -Entries $planActiveEntries -Activated $sameActivated

        return [pscustomobject]@{ Ready = $true; Missing = @(); Pending = $null }
    }

    # Entscheiden, ob die Rolle sofort bereit ist oder erst nach bestätigtem Ja aktiviert/erneuert/angemeldet wird.
    $action = 'Activate'
    $terminationLifetime = $null

    if ($plan.Decision -eq 'UseActive') {
        $terminationLifetime = Get-RoleLifetime -Entries $planActiveEntries
        $terminationRemaining = if ($null -eq $terminationLifetime.Minutes) { 'unbefristet' } else { "$($terminationLifetime.Minutes) Minuten" }

        if ($terminationLifetime.TooShort) {
            try {
                Assert-RoleRenewable -Entries $planActiveEntries -Lifetime $terminationLifetime -TenantFqdn $fqdn
            }
            catch {
                $renewText = (([string] $_.Exception.Message).Trim() -replace '\s*Es wurde nichts deaktiviert; der Tenant wird nicht weiterverarbeitet\.$', '')
                $problem = "erneuerbare Rolle zum Beenden '$($plan.RoleName)': $renewText"
                $Session.TerminationRoleProblem = $problem
                $missing.Add($problem)

                return [pscustomobject]@{ Ready = $false; Missing = $missing.ToArray(); Pending = $null }
            }

            if (-not $RenewExpiringRole) {
                $problem = (
                    "aktive Rolle '$($plan.RoleName)' mit mindestens $($script:MinimumRemainingMinutes) Minuten " +
                    "Restlaufzeit (aktuell $($terminationLifetime.Minutes) Minuten). Das Skript deaktiviert eine aktive " +
                    'Rolle nur mit -RenewExpiringRole; bitte die Rolle im Entra Admin Center deaktivieren und das Skript ' +
                    'erneut starten oder es mit -RenewExpiringRole starten'
                )
                $Session.TerminationRoleProblem = $problem
                $missing.Add($problem)

                return [pscustomobject]@{ Ready = $false; Missing = $missing.ToArray(); Pending = $null }
            }

            $action = 'Renew'
        }
        elseif ($heldWids -contains [string] $plan.RoleDefinitionId) {
            Write-Log -Detail -Message (
                "Rolle zum Beenden '$($plan.RoleName)' ist in '$fqdn' bereits aktiv, Restlaufzeit $terminationRemaining; " +
                'das Token enthält sie (Claim wids).'
            )

            if ($plan.IsFallback) {
                Write-TerminationFallbackWarning -Session $Session -Plan $plan
            }

            Set-TerminationRoleState -Session $Session -Plan $plan -Entries $planActiveEntries -Activated $false

            return [pscustomobject]@{ Ready = $true; Missing = @(); Pending = $null }
        }
        else {
            $action = 'SignIn'
        }
    }

    $stepText = switch ($action) {
        'Renew' { "ist aktiv, hat aber nur noch $($terminationLifetime.Minutes) Minuten Restlaufzeit und wird erneuert (deaktivieren, danach aktivieren) und mit einer zweiten Anmeldung ins Token übernommen" }
        'SignIn' { "ist aktiv (Restlaufzeit $terminationRemaining), fehlt aber im Token und wird mit einer zweiten Anmeldung übernommen" }
        default { 'ist in PIM berechtigt und wird aktiviert und mit einer zweiten Anmeldung ins Token übernommen' }
    }
    Write-Log -Symbol Info -Indent 2 -Message (
        "${fqdn}: Rolle zum Beenden '$($plan.RoleName)' $stepText, erst nach der ersten richtig getippten " +
        'Bestätigung. Vorher wird nichts aktiviert.'
    )

    $pending = [pscustomobject]@{
        Action      = $action
        Plan        = $plan
        PrincipalId = [string] $principal.Id
        Lifetime    = $terminationLifetime
    }

    return [pscustomobject]@{ Ready = $true; Missing = @(); Pending = $pending }
}

function Set-TerminationRoleState {
    <#
    .SYNOPSIS
    Speichert die bereitgestellte PIM-Beendigungsrolle samt ihrem Ablaufdatum auf dem Member-Sitzungsobjekt.

    .DESCRIPTION
    Diese Hilfsfunktion trägt nach erfolgreicher Prüfung oder Aktivierung in Resolve-TerminationPrerequisite bzw.
    Complete-TerminationRole die Beendigungsrollendaten in das Member-Sitzungsobjekt ein. Sie arbeitet rein im Speicher
    ohne Microsoft-Graph-Aufruf.

    .PARAMETER Session
    Die zu aktualisierende Member-Sitzung.

    .PARAMETER Plan
    Der gewählte Rollenplan aus Resolve-TerminationRolePlan.

    .PARAMETER Entries
    Die aktiven PIM-Einträge der Beendigungsrolle.

    .PARAMETER Activated
    Gibt an, ob dieser Lauf die Beendigungsrolle aktiv über PIM aktiviert hat.

    .OUTPUTS
    Kein Rückgabewert. Aktualisiert die TerminationRole*-Felder auf Session.

    .NOTES
    Bei Same = $true übernimmt TerminationRoleEndUtc direkt das RoleEndUtc der primären Member-Rolle.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Plan,

        [object[]] $Entries = @(),

        [bool] $Activated = $false
    )

    $Entries = @($Entries | Where-Object { $null -ne $_ })
    $Session.TerminationRoleName = [string] $Plan.RoleName
    $Session.TerminationRoleDefinitionId = [string] $Plan.RoleDefinitionId
    $Session.TerminationRoleActivated = $Activated
    $Session.TerminationRoleDelegated = $false
    $Session.TerminationRoleEndUtc = if ($Plan.Same) { $Session.RoleEndUtc } else { Get-RoleEndUtc -Entries $Entries }
    $Session.TerminationRoleProblem = ''
    $Session.TerminationRoleReady = $true
    Save-GovernanceAuthenticationContext -Session $Session
}

function Complete-TerminationRole {
    <#
    .SYNOPSIS
    Führt nach der ersten gültigen 8-Zeichen-Bestätigung die aufgeschobene PIM-Aktivierung und Zweitanmeldung im Member aus.

    .DESCRIPTION
    Diese zustandsändernde Rollenfunktion wird in Invoke-TerminationPhase genau einmal erst dann aufgerufen, wenn der
    Operator tatsächlich mindestens eine Beziehung bestätigt hat. Sie aktiviert oder erneuert die Beendigungsrolle im
    Member über PIM und holt über Update-GovernanceSessionToken ein neues Token, das sowohl die Member-Rolle als auch
    die Beendigungsrolle im Claim wids trägt. Scheitert eine Neuaktivierung nach selfDeactivate, meldet sie Fatal = $true.

    .PARAMETER Session
    Die aktive Member-Sitzung.

    .PARAMETER Pending
    Das aufgeschobene Vorbereitungsobjekt aus Resolve-TerminationPrerequisite.

    .PARAMETER DurationMinutes
    Optionale PIM-Aktivierungsdauer (1 bis 1440 Minuten); ohne Angabe legt der Tenant die Dauer fest.

    .PARAMETER Justification
    Begründungstext für die PIM-Aktivierung.

    .PARAMETER TicketNumber
    Optionale Ticketnummer für PIM.

    .PARAMETER TicketSystem
    Optionales Ticketsystem für PIM.

    .PARAMETER ActivationTimeoutSeconds
    Zeitlimit in Sekunden für PIM-Wartezeiten (Standard: 60).

    .OUTPUTS
    PSCustomObject mit Ready (bool), Missing (string) und Fatal (bool).

    .NOTES
    Verhindert unnötige PIM-Aktivierungen und Browser-Anmeldungen, wenn der Operator alle Kandidaten ablehnt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Pending,

        [ValidateRange(1, 1440)]
        [int] $DurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $Justification = $script:DefaultActivationJustification,

        [string] $TicketNumber = '',

        [string] $TicketSystem = '',

        [int] $ActivationTimeoutSeconds = 60
    )

    Assert-ActiveSession -Session $Session
    Assert-SessionKind -Kind Member -Operation 'Complete-TerminationRole'

    $fqdn = [string] $Session.TenantFqdn
    $plan = $Pending.Plan
    $action = [string] $Pending.Action
    $roleText = [string] $plan.RoleName
    $entries = @($plan.ActiveEntries | Where-Object { $null -ne $_ })
    $activated = $false
    $problem = ''
    $fatal = $false

    # PIM-Aktivierung oder -Erneuerung im Member ausführen, sofern nicht lediglich eine Zweitanmeldung (SignIn) aussteht.
    if ($action -ne 'SignIn') {
        $operatorMinutes = if ($PSBoundParameters.ContainsKey('DurationMinutes')) { $DurationMinutes } else { $null }

        try {
            $duration = Resolve-ActivationDuration -RoleEntry $plan.Entry -TenantFqdn $fqdn -OperatorMinutes $operatorMinutes
            $durationText = if ($null -ne $duration.Minutes) { "für $($duration.Minutes) Minuten" } else { 'ohne eigene Dauer (der Tenant legt sie fest)' }

            if ($action -eq 'Renew') {
                $renewalParameters = @{
                    PrincipalId    = [string] $Pending.PrincipalId
                    RoleEntry      = $plan.Entry
                    TenantFqdn     = $fqdn
                    Justification  = $Justification
                    TicketNumber   = $TicketNumber
                    TicketSystem   = $TicketSystem
                    TimeoutSeconds = $ActivationTimeoutSeconds
                }

                if ($null -ne $duration.Minutes) {
                    $renewalParameters.DurationMinutes = $duration.Minutes
                }

                $renewedAssignments = @(Invoke-GovernanceRoleRenewal @renewalParameters)
                $entries = @($renewedAssignments | Where-Object { $null -ne $_ })
                $activated = $true
                $Session.TerminationRoleActivated = $true
                $grantedMinutes = Get-RoleActivatedMinutes -Entries $entries
                $grantedText = if ($null -ne $grantedMinutes) { "für $grantedMinutes Minuten" } else { 'ohne Ende' }
                Write-Log -Symbol Done -Indent 2 -Message (
                    "Rolle erneuert: Restlaufzeit vorher $($Pending.Lifetime.Minutes) Minuten, aktiviert $grantedText " +
                    "(Rolle zum Beenden '$roleText' in $fqdn)"
                )
            }
            else {
                Write-Log -Symbol Action -Indent 2 -Message (
                    "Die Rolle zum Beenden '$roleText' ist in $fqdn noch nicht aktiv. Aktiviere sie über PIM $durationText..."
                )
                $enableParameters = @{
                    PrincipalId   = [string] $Pending.PrincipalId
                    RoleEntry     = $plan.Entry
                    Justification = $Justification
                    TicketNumber  = $TicketNumber
                    TicketSystem  = $TicketSystem
                }

                if ($null -ne $duration.Minutes) {
                    $enableParameters.DurationMinutes = $duration.Minutes
                }

                $activation = Enable-GovernancePimRole @enableParameters
                $activatedAssignments = @(Wait-GovernanceRoleActivation -RoleEntry $plan.Entry -TimeoutSeconds $ActivationTimeoutSeconds)
                $entries = @($activatedAssignments | Where-Object { $null -ne $_ })
                $activated = -not $activation.AlreadyActive
                $Session.TerminationRoleActivated = $activated
                $untilUtc = Get-RoleEndUtc -Entries $entries
                $untilText = if ($null -ne $untilUtc) { ", gültig bis $(Format-UtcAndLocalTime -Utc $untilUtc)" } else { '' }
                Write-Log -Symbol Done -Indent 2 -Message "PIM-Rolle zum Beenden '$roleText' in $fqdn aktiviert (Status: $($activation.Status)$untilText)."
            }
        }
        catch {
            $failureText = ([string] $_.Exception.Message).Trim()
            $fatal = $failureText.StartsWith('Rolle deaktiviert, Neuaktivierung fehlgeschlagen', [System.StringComparison]::Ordinal)
            $problem = if ($fatal) {
                $failureText
            }
            else {
                "Rolle '$roleText' konnte über PIM nicht aktiviert werden ($failureText)"
            }
        }

        if (-not $problem) {
            $activatedLifetime = Get-RoleLifetime -Entries $entries

            if ($activatedLifetime.TooShort) {
                $problem = (
                    "aktivierte Rolle '$roleText' gilt nur noch $($activatedLifetime.Minutes) Minuten " +
                    "(erforderlich sind mindestens $($script:MinimumRemainingMinutes) Minuten)"
                )
            }
        }
    }

    # Mit genau einer zweiten Anmeldung sowohl Primärrolle als auch Beendigungsrolle ins Token übernehmen.
    if (-not $problem) {
        if ($plan.IsFallback) {
            Write-TerminationFallbackWarning -Session $Session -Plan $plan
        }

        $updateParameters = @{
            Session             = $Session
            RoleEntry           = [pscustomobject]@{
                RoleName         = [string] $Session.RoleName
                RoleDefinitionId = [string] $Session.RoleDefinitionId
            }
            AdditionalRoleEntry = @($plan.Entry)
        }

        if ($action -eq 'Renew') {
            $updateParameters.AfterRenewal = $true
            $updateParameters.RenewedRoleName = $roleText
        }

        try {
            $tokenUpdate = Update-GovernanceSessionToken @updateParameters

            if (@($tokenUpdate.MissingAdditional).Count -gt 0) {
                $problem = "Rolle '$roleText' fehlt auch nach der zweiten Anmeldung im Claim wids des Tokens"
            }
            elseif (@(Get-SafeArray -InputObject $Session.Claims -Name 'Scopes') -notcontains $script:TerminationScope) {
                $problem = "Berechtigung $($script:TerminationScope) fehlt im neuen Token"
            }
        }
        catch {
            $problem = (
                "zweite Anmeldung für die Rolle zum Beenden '$roleText' fehlgeschlagen; das gehaltene Token " +
                "bleibt in Gebrauch ($(Protect-SensitiveText -Value ([string] $_.Exception.Message).Trim()))"
            )
        }
    }

    if ($problem) {
        $Session.TerminationRoleProblem = $problem

        return [pscustomobject]@{ Ready = $false; Missing = $problem; Fatal = $fatal }
    }

    Set-TerminationRoleState -Session $Session -Plan $plan -Entries $entries -Activated $activated

    return [pscustomobject]@{ Ready = $true; Missing = ''; Fatal = $false }
}

function Get-DelegatedRoleInUse {
    <#
    .SYNOPSIS
    Ermittelt alle Verzeichnisrollen, die die aktuelle Member-Sitzung über GDAP-Delegation aus Beziehungen bezieht.

    .DESCRIPTION
    Diese reine Hilfsfunktion liest aus dem Member-Sitzungsobjekt ohne Microsoft-Graph-Aufruf die per Delegation
    genutzte reguläre Rolle sowie die Beendigungsrolle aus. Damit erkennt die Beendigungslogik Trägerbeziehungen, reiht
    sie ans Ende und schützt vor einer Selbstaussperrung während des Laufs.

    .PARAMETER Session
    Die aktive Member-Sitzung.

    .OUTPUTS
    System.Object[]. Eindeutige Rollenobjekte mit Name und Id; leer bei lokaler PIM-Sitzung.

    .NOTES
    Lokale Member-Konten mit eigenem Benutzerobjekt hängen nicht von einer Governance-Beziehung ab und ergeben ein leeres Array.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $roles = [System.Collections.Generic.List[object]]::new()
    $pairs = @(
        , @('RoleDelegated', 'RoleName', 'RoleDefinitionId')
        , @('TerminationRoleDelegated', 'TerminationRoleName', 'TerminationRoleDefinitionId')
    )

    foreach ($pair in $pairs) {
        $name = [string] (Get-SafeProperty -InputObject $Session -Name $pair[1])
        $id = [string] (Get-SafeProperty -InputObject $Session -Name $pair[2])

        if (-not [bool] (Get-SafeProperty -InputObject $Session -Name $pair[0] -Default $false) -or -not $name) {
            continue
        }

        if (@($roles | Where-Object { [string]::Equals([string] $_.Id, $id, [System.StringComparison]::OrdinalIgnoreCase) }).Count -eq 0) {
            $roles.Add([pscustomobject]@{ Name = $name; Id = $id })
        }
    }

    return $roles.ToArray()
}

function Get-TerminationLockout {
    <#
    .SYNOPSIS
    Prüft vor einem Beendigungs-PATCH, welche delegierten Sitzungsrollen durch keine verbleibende aktive Beziehung mehr gedeckt wären.

    .DESCRIPTION
    Diese Schutzfunktion verhindert auf dem GDAP-Delegationsweg, dass sich das angemeldete Master001-Konto durch das
    Beenden einer Beziehung selbst seine eigene Sitzungsrolle im Member-Tenant entzieht. Sie prüft rein rechnerisch die
    Snapshots aller verbleibenden aktiven Beziehungen ohne Microsoft-Graph-Aufruf.

    .PARAMETER Remaining
    Die nach dem geplanten Beenden verbleibenden aktiven Beziehungen des Members.

    .PARAMETER RoleInUse
    Die delegierten Rollen der aktuellen Sitzung aus Get-DelegatedRoleInUse.

    .OUTPUTS
    System.String. Die Namen der wegfallenden Sitzungsrollen über die Pipeline; leer, wenn kein Aussperrrisiko besteht.

    .NOTES
    Ergibt die Prüfung mindestens eine Rolle, überspringt Invoke-RelationshipTermination diese Beziehung mit Warnung.
    #>
    param(
        [object[]] $Remaining = @(),

        [object[]] $RoleInUse = @()
    )

    foreach ($role in @($RoleInUse)) {
        $granted = $false

        foreach ($relationship in @($Remaining)) {
            if (Test-RelationshipGrantsRole -Relationship $relationship -RoleDisplayName ([string] $role.Name) -RoleDefinitionId ([string] $role.Id)) {
                $granted = $true
                break
            }
        }

        if (-not $granted) {
            [string] $role.Name
        }
    }
}

function Stop-GovernanceRelationship {
    <#
    .SYNOPSIS
    Beendet im Member-Tenant genau eine bestätigte Governance-Beziehung über PATCH in Microsoft Graph v1.0.

    .DESCRIPTION
    Stop-GovernanceRelationship ist die einzige Funktion im gesamten Toolkit, die den Schreibaufruf zum Beenden einer
    Governance-Beziehung im Member-Tenant sendet (PATCH /v1.0/directory/tenantGovernance/governanceRelationships/{id}
    mit Status terminated). Sie wird ausschließlich von Invoke-RelationshipTermination nach gültiger 8-Zeichen-Eingabe,
    frischer Master001-Gegenprüfung und bestandenem Selbstaussperrungsschutz aufgerufen und besitzt bewusst kein
    ShouldProcess.

    .PARAMETER RelationshipId
    Die eindeutige ID der zu beendenden Governance-Beziehung.

    .OUTPUTS
    Kein Rückgabewert. Löst bei HTTP-Ablehnung den Graph-ErrorRecord an den Aufrufer aus.

    .NOTES
    Eine der sechs autorisierten Schreibfunktionen über Invoke-Graph; es gibt für Beendigungen niemals einen Rückfall.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RelationshipId
    )

    Assert-SessionKind -Kind Member -Operation 'Stop-GovernanceRelationship'

    if ($RelationshipId -notmatch $script:SafeIdPattern) {
        throw "Ungültige Beziehungs-ID: $RelationshipId"
    }

    # Einzelnen PATCH-Aufruf an den v1.0-Endpunkt im Member-Tenant absenden.
    $uri = '{0}/{1}' -f $script:RelationshipsEndpoint, $RelationshipId
    $body = [ordered]@{ status = 'terminated' }
    $null = Invoke-Graph -Method PATCH -Uri $uri -Body $body
}

function Confirm-RelationshipTerminated {
    <#
    .SYNOPSIS
    Prüft in Master001 mit Backoff, dass eine im Member beendete Beziehung nicht mehr den Status active besitzt.

    .DESCRIPTION
    Diese lesende Verifikationsfunktion wird unmittelbar nach jedem erfolgreichen Stop-GovernanceRelationship-Aufruf
    innerhalb der Master001-Sitzung ausgeführt. Sie liest über Get-GovernanceRelationship mit Backoff die Beziehungen
    des Members, bis die beendete Beziehung verschwunden ist oder einen anderen Status als active aufweist.

    .PARAMETER RelationshipId
    Die ID der soeben beendeten Beziehung.

    .PARAMETER MasterTenantId
    Die Tenant-GUID von Master001.

    .PARAMETER MemberTenantId
    Die Tenant-GUID des Member-Tenants.

    .PARAMETER TimeoutSeconds
    Maximale Wartezeit in Sekunden für die Propagation nach Master001.

    .OUTPUTS
    PSCustomObject mit Terminated (bool), Status (string) und Found (bool).

    .NOTES
    Bleibt die Beziehung nach TimeoutSeconds weiterhin active, zählt der Beendigungsversuch als Failed.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RelationshipId,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-SessionKind -Kind Master -Operation 'Confirm-RelationshipTerminated'

    $seen = @{ Status = ''; Found = $false }
    $waitParameters = @{
        Description    = 'Die Beziehung ist im Master noch aktiv (Propagation)'
        TimeoutSeconds = $TimeoutSeconds
        Condition      = {
            $relationships = @(Get-GovernanceRelationship -GovernedTenantId $MemberTenantId -GoverningTenantId $MasterTenantId)
            $entry = $relationships |
                Where-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'id') -eq $RelationshipId } |
                Select-Object -First 1
            $seen.Found = ($null -ne $entry)
            $seen.Status = if ($null -ne $entry) { [string] (Get-SafeProperty -InputObject $entry -Name 'status') } else { '' }

            return ($null -eq $entry) -or ($seen.Status -ne 'active')
        }
    }
    $outcome = Wait-GovernanceCondition @waitParameters

    return [pscustomobject]@{
        Terminated = [bool] $outcome.Met
        Status     = [string] $seen.Status
        Found      = [bool] $seen.Found
    }
}

function Select-CurrentTermination {
    <#
    .SYNOPSIS
    Prüft bestätigte Kandidaten unmittelbar vor dem PATCH erneut gegen frisch aus Master001 gelesene Templates und Beziehungen.

    .DESCRIPTION
    Zwischen Kandidatenermittlung, Benutzereingabe und PATCH könnten in Master001 Templates ergänzt oder mit Rollen
    versehen worden sein. Diese Sicherheitsfunktion liest nach jeder Ja-Antwort in der Master001-Sitzung Templates und
    Beziehungen frisch ein und wiederholt Get-ReconciliationPlan sowie Get-TerminationCandidate. Ist ein Kandidat nicht
    mehr derselbe Fall (gleiches Kind Orphan/Empty und gleiche policyId) oder lieferte Master001 keine Templates, wird
    er sicher übersprungen, ohne einen PATCH zu senden.

    .PARAMETER Confirmed
    Die bestätigten Kandidateneinträge (Candidate und Answer).

    .PARAMETER MasterSession
    Die aktive Master001-Sitzung für das erneute Lesen.

    .PARAMETER Prefix
    Das Gruppenpräfix des Members (Bnk, Atr oder Rss).

    .PARAMETER MasterTenantId
    Die Tenant-GUID von Master001.

    .PARAMETER MemberTenantId
    Die Tenant-GUID des Member-Tenants.

    .PARAMETER MemberFqdn
    Der FQDN des Member-Tenants für Protokollmeldungen.

    .OUTPUTS
    PSCustomObject mit Proceed (weitergehende Einträge), Skipped (übersprungene Einträge mit Reason) und Relationship (frische Beziehungen).

    .NOTES
    Schützt zuverlässig vor Time-of-Check/Time-of-Use-Rennen bei parallel bearbeiteten Governance-Templates.
    #>
    param(
        [Parameter(Mandatory)]
        [object[]] $Confirmed,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [string] $Prefix = '',

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [string] $MemberFqdn
    )

    $proceed = [System.Collections.Generic.List[object]]::new()
    $skipped = [System.Collections.Generic.List[object]]::new()
    $entries = [System.Collections.Generic.List[object]]::new()

    foreach ($item in @($Confirmed)) {
        $nestedCandidate = Get-SafeProperty -InputObject $item -Name 'Candidate'
        $candidate = if ($null -ne $nestedCandidate) { $nestedCandidate } else { $item }
        $candidateId = [string] $candidate.Id
        $answerText = if ($null -ne $nestedCandidate) { [string] (Get-SafeProperty -InputObject $item -Name 'Answer' -Default '') } else { '' }

        if (-not $answerText) {
            $answerText = "'$($candidateId.Substring(0, [Math]::Min(8, $candidateId.Length)))'"
        }

        $entries.Add([pscustomobject]@{ Item = $item; Candidate = $candidate; Answer = $answerText })
    }

    $skipEntry = {
        param(
            [Parameter(Mandatory)]
            [object] $Entry,

            [Parameter(Mandatory)]
            [string] $Reason
        )

        $skipped.Add([pscustomobject]@{ Candidate = $Entry.Candidate; Reason = $Reason })
        Write-Log -Level WARN -Indent 2 -Message (
            "${MemberFqdn}: $(Get-TerminationLabel -Candidate $Entry.Candidate): Antwort $($Entry.Answer), " +
            "Ergebnis: übersprungen ($Reason)."
        )
    }

    # Templates und Beziehungen frisch aus Master001 lesen.
    $read = $null
    $failure = ''

    if (-not $Prefix) {
        $failure = 'das Template-Präfix der Tenant-Gruppe ist nicht bekannt'
    }
    else {
        try {
            $read = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                $known = [System.Collections.Generic.List[object]]::new()
                $managedTemplates = @(Get-ManagedTemplate -Prefix $Prefix -AllTemplate $known)

                [pscustomobject]@{
                    Template      = $managedTemplates
                    KnownTemplate = $known.ToArray()
                    Relationship  = @(Get-GovernanceRelationship -GovernedTenantId $MemberTenantId -GoverningTenantId $MasterTenantId)
                }
            }
        }
        catch {
            $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
        }
    }

    if ($null -eq $read) {
        $reason = (
            'Die Templates und Beziehungen konnten nach der Bestätigung im Master nicht erneut gelesen werden ' +
            "($failure); es wird nichts beendet"
        )

        foreach ($entry in $entries) {
            & $skipEntry $entry $reason
        }

        return [pscustomobject]@{ Proceed = @(); Skipped = $skipped.ToArray(); Relationship = @() }
    }

    $freshRelationships = @($read.Relationship)

    if (@($read.KnownTemplate).Count -eq 0) {
        $reason = (
            'Der Master liefert beim erneuten Lesen kein einziges Template; eine leere Liste ist keine Grundlage zum ' +
            'Beenden, die Beziehung wird nicht beendet'
        )

        foreach ($entry in $entries) {
            & $skipEntry $entry $reason
        }

        return [pscustomobject]@{ Proceed = @(); Skipped = $skipped.ToArray(); Relationship = $freshRelationships }
    }

    # Frische Klassifikation gegen den ursprünglich bestätigten Fall (Id, Kind, PolicyId) abgleichen.
    $reconciliationParameters = @{
        Template      = @($read.Template)
        KnownTemplate = @($read.KnownTemplate)
        Relationship  = $freshRelationships
    }
    $reconciliation = Get-ReconciliationPlan @reconciliationParameters
    $offered = @(Get-TerminationCandidate -Reconciliation $reconciliation -TemplatesLoaded $true)
    $activeIds = @(
        $freshRelationships |
            Where-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'status') -eq 'active' } |
            ForEach-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'id') }
    )

    foreach ($entry in $entries) {
        $candidate = $entry.Candidate
        $id = [string] $candidate.Id
        $stillTheSame = @(
            $offered | Where-Object {
                [string] $_.Id -eq $id -and [string] $_.Kind -eq [string] $candidate.Kind -and
                [string] $_.PolicyId -eq [string] $candidate.PolicyId
            }
        ).Count -gt 0

        if ($stillTheSame -or $activeIds -notcontains $id) {
            $proceed.Add($entry.Item)
            continue
        }

        $reason = (
            "Nach dem erneuten Lesen der Templates im Master ist die Beziehung kein Fall '$($candidate.Kind)' mehr (ein " +
            'Template oder die Beziehung hat sich seit der Rückfrage geändert); sie wird nicht beendet'
        )
        & $skipEntry $entry $reason
    }

    return [pscustomobject]@{ Proceed = $proceed.ToArray(); Skipped = $skipped.ToArray(); Relationship = $freshRelationships }
}

function Invoke-RelationshipTermination {
    <#
    .SYNOPSIS
    Führt die bestätigten Beendigungen im Member einzeln unter Selbstaussperrungsschutz aus und prüft jede in Master001.

    .DESCRIPTION
    Diese zustandsändernde Ausführungsfunktion wird ausschließlich aus Invoke-TerminationPhase innerhalb der aktiven
    Member-Sitzung aufgerufen. Sie ordnet Trägerbeziehungen ans Ende, prüft vor jedem einzelnen Aufruf
    Get-TerminationLockout, ruft Stop-GovernanceRelationship auf und bestätigt die Beendigung anschließend über
    Confirm-RelationshipTerminated in Master001. Besitzt kein ShouldProcess.

    .PARAMETER MemberSession
    Die aktive Member-Sitzung mit bereitgestellter Beendigungsrolle.

    .PARAMETER MasterSession
    Die aktive Master001-Sitzung zur Propagationsprüfung.

    .PARAMETER Confirmed
    Die bestätigten Kandidaten nach bestandener Vorprüfung durch Select-CurrentTermination.

    .PARAMETER MasterTenantId
    Die Tenant-GUID von Master001.

    .PARAMETER MemberTenantId
    Die Tenant-GUID des Member-Tenants.

    .PARAMETER MemberFqdn
    Der FQDN des Member-Tenants.

    .PARAMETER TimeoutSeconds
    Maximale Wartezeit in Sekunden für die Bestätigung in Master001.

    .PARAMETER FreshRelationship
    Optionale bereits frisch aus Master001 gelesene Beziehungsliste.

    .PARAMETER PositionOffset
    Positionsversatz für den Konsolenzähler bei Einzelausführung.

    .PARAMETER TotalCount
    Gesamtzahl angebotener Kandidaten für den Konsolenzähler.

    .OUTPUTS
    PSCustomObject mit Terminated, Failed, Skipped und Gone.

    .NOTES
    Einzige Funktion im Toolkit, die Stop-GovernanceRelationship aufruft.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MemberSession,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object[]] $Confirmed,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds,

        [AllowNull()]
        [object[]] $FreshRelationship = $null,

        [int] $PositionOffset = 0,

        [int] $TotalCount = 0
    )

    Assert-ActiveSession -Session $MemberSession
    Assert-SessionKind -Kind Member -Operation 'Invoke-RelationshipTermination'

    $terminated = [System.Collections.Generic.List[object]]::new()
    $failed = [System.Collections.Generic.List[object]]::new()
    $skipped = [System.Collections.Generic.List[object]]::new()
    $gone = [System.Collections.Generic.List[object]]::new()
    $terminatedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    $normalized = @(
        foreach ($item in @($Confirmed)) {
            $nestedCandidate = Get-SafeProperty -InputObject $item -Name 'Candidate'

            if ($null -ne $nestedCandidate) {
                $ans = [string] (Get-SafeProperty -InputObject $item -Name 'Answer' -Default '')
                [pscustomobject]@{
                    Candidate = $nestedCandidate
                    Answer    = if ($ans) { $ans } else { "'$(([string] $nestedCandidate.Id).Substring(0, [Math]::Min(8, ([string] $nestedCandidate.Id).Length)))'" }
                }
            }
            else {
                $cid = [string] $item.Id
                [pscustomobject]@{
                    Candidate = $item
                    Answer    = "'$($cid.Substring(0, [Math]::Min(8, $cid.Length)))'"
                }
            }
        }
    )

    # Frische Beziehungen aus Master001 übernehmen oder unmittelbar vor dem Beenden abrufen.
    if ($null -ne $FreshRelationship) {
        $fresh = @($FreshRelationship)
    }
    else {
        try {
            $fresh = @(
                Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                    @(Get-GovernanceRelationship -GovernedTenantId $MemberTenantId -GoverningTenantId $MasterTenantId)
                }
            )
        }
        catch {
            $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
            $reason = "Die Beziehungen konnten vor dem Beenden im Master nicht gelesen werden: $failure"
            Write-Log -Level WARN -Indent 2 -Message "${MemberFqdn}: $reason"

            foreach ($entry in $normalized) {
                $skipped.Add([pscustomobject]@{ Candidate = $entry.Candidate; Reason = $reason })
                Write-Log -Level WARN -Indent 2 -Message (
                    "${MemberFqdn}: $(Get-TerminationLabel -Candidate $entry.Candidate): Antwort $($entry.Answer), " +
                    "Ergebnis: übersprungen ($reason)."
                )
            }

            return [pscustomobject]@{
                Terminated = @()
                Failed     = @()
                Skipped    = $skipped.ToArray()
                Gone       = @()
            }
        }
    }

    # Beziehungen, die eine delegierte Sitzungsrolle tragen, hinter alle übrigen Kandidaten sortieren.
    $roleInUse = @(Get-DelegatedRoleInUse -Session $MemberSession)
    $freshById = @{}

    foreach ($relationship in $fresh) {
        $freshById[[string] (Get-SafeProperty -InputObject $relationship -Name 'id')] = $relationship
    }

    $others = [System.Collections.Generic.List[object]]::new()
    $carriers = [System.Collections.Generic.List[object]]::new()

    foreach ($entry in $normalized) {
        $candidate = $entry.Candidate
        $isCarrier = $false
        $relationshipObj = if ($freshById.ContainsKey([string] $candidate.Id)) { $freshById[[string] $candidate.Id] } else { $candidate.Relationship }

        foreach ($role in $roleInUse) {
            $grantParameters = @{
                Relationship     = $relationshipObj
                RoleDisplayName  = [string] $role.Name
                RoleDefinitionId = [string] $role.Id
            }

            if (Test-RelationshipGrantsRole @grantParameters) {
                $isCarrier = $true
            }
        }

        if ($isCarrier) { $carriers.Add($entry) } else { $others.Add($entry) }
    }

    $ordered = @($others) + @($carriers)
    $totalOrdered = $ordered.Count
    $position = 0
    $abortReason = ''

    if ([bool] (Get-SafeProperty -InputObject $MemberSession -Name 'TerminationRoleActivated' -Default $false)) {
        $MemberSession.ForbiddenRetryRemaining = 1
    }

    # Jede bestätigte Beziehung einzeln prüfen, beenden und in Master001 verifizieren.
    try {
        foreach ($entry in $ordered) {
            $position++
            $candidate = $entry.Candidate
            $answerText = [string] $entry.Answer
            $id = [string] $candidate.Id
            $label = Get-TerminationLabel -Candidate $candidate
            $displayPosition = $PositionOffset + $position
            $displayTotal = if ($TotalCount -gt 0) { $TotalCount } else { $totalOrdered }
            $stepCounter = "Beenden $displayPosition von $displayTotal"

            if ($abortReason) {
                $reason = "nicht versucht: $abortReason"
                $skipped.Add([pscustomobject]@{ Candidate = $candidate; Reason = $reason })
                Write-Log -Level WARN -Indent 2 -Counter $stepCounter -Message (
                    "${MemberFqdn}: ${label}: Antwort $answerText, Ergebnis: übersprungen ($reason)."
                )
                continue
            }

            $current = if ($freshById.ContainsKey($id)) { $freshById[$id] } else { $null }
            $currentStatus = [string] (Get-SafeProperty -InputObject $current -Name 'status')

            if ($null -eq $current -or $currentStatus -ne 'active') {
                $gone.Add($candidate)
                Write-Log -Symbol Info -Indent 2 -Counter $stepCounter -Message (
                    "${MemberFqdn}: ${label}: Antwort $answerText, Ergebnis: bereits nicht mehr aktiv; es wird nichts gesendet."
                )
                continue
            }

            $currentPolicy = Get-RelationshipPolicy -Relationship $current

            if (-not (Test-TerminationEligible -Relationship $current) -or $currentPolicy.PolicyId -ne $candidate.PolicyId) {
                $reason = 'Die Beziehung hat sich seit der Rückfrage geändert (createdType oder policyId); sie wird nicht beendet.'
                $skipped.Add([pscustomobject]@{ Candidate = $candidate; Reason = $reason })
                Write-Log -Level WARN -Indent 2 -Counter $stepCounter -Message (
                    "${MemberFqdn}: ${label}: Antwort $answerText, Ergebnis: übersprungen ($reason)"
                )
                continue
            }

            if ($roleInUse.Count -gt 0) {
                $remaining = @(
                    $fresh | Where-Object {
                        $otherId = [string] (Get-SafeProperty -InputObject $_ -Name 'id')

                        [string] (Get-SafeProperty -InputObject $_ -Name 'status') -eq 'active' -and
                        $otherId -ne $id -and -not $terminatedIds.Contains($otherId)
                    }
                )
                $lost = @(Get-TerminationLockout -Remaining $remaining -RoleInUse $roleInUse)

                if ($lost.Count -gt 0) {
                    $lostText = (@($lost | ForEach-Object { "'$_'" }) -join ', ')
                    $reason = (
                        'Selbstaussperrung: Nach dem Beenden gewährt keine verbleibende aktive Beziehung (Snapshot) mehr die ' +
                        "Rolle $lostText, die dieses Konto über Delegation trägt; $($remaining.Count) aktive Beziehung(en) " +
                        'bleiben. Die Beziehung wird übersprungen.'
                    )
                    $skipped.Add([pscustomobject]@{ Candidate = $candidate; Reason = $reason })
                    Write-Log -Level WARN -Indent 2 -Counter $stepCounter -Message (
                        "${MemberFqdn}: ${label}: Antwort $answerText, Ergebnis: übersprungen ($reason)"
                    )
                    continue
                }
            }

            Write-Log -Symbol Action -Indent 2 -Counter $stepCounter -Message (
                "${MemberFqdn}: Beende ${label}: PATCH $($script:RelationshipsEndpoint)/$id mit status = " +
                "terminated (Rolle: $($MemberSession.TerminationRoleName), Antwort: $answerText)."
            )

            try {
                Stop-GovernanceRelationship -RelationshipId $id
            }
            catch {
                $statusCode = Get-GraphStatusCode -ErrorRecord $_
                $errorInfo = Get-GraphErrorInfo -Value $_ -FallbackMessage ([string] $_.Exception.Message)
                $reason = if ($statusCode -gt 0) {
                    "PATCH abgelehnt: HTTP $statusCode, error.code='$($errorInfo.Code)', error.message='$($errorInfo.Message)'"
                }
                else {
                    "PATCH nicht abgeschlossen: $(Protect-SensitiveText -Value $_.Exception.Message)"
                }
                $failed.Add([pscustomobject]@{ Candidate = $candidate; Reason = $reason })
                Write-Log -Level WARN -Indent 2 -Counter $stepCounter -Message (
                    "${MemberFqdn}: ${label}: Antwort $answerText, Ergebnis: fehlgeschlagen (kein Rückfall auf beta: $reason)"
                )

                if ($statusCode -eq 0) {
                    $abortReason = 'Der Aufruf hatte keine HTTP-Antwort (Schutzschalter oder Übertragungsfehler); weitere Aufrufe würden ebenfalls scheitern.'
                }

                continue
            }

            [void] $terminatedIds.Add($id)
            Write-Log -Symbol Action -Indent 2 -Counter $stepCounter -Message (
                "${MemberFqdn}: PATCH für $label gesendet; prüfe im Master, dass die Beziehung nicht mehr aktiv ist."
            )
            $verifyParameters = @{
                RelationshipId = $id
                MasterTenantId = $MasterTenantId
                MemberTenantId = $MemberTenantId
                TimeoutSeconds = $TimeoutSeconds
            }

            try {
                $verification = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                    Confirm-RelationshipTerminated @verifyParameters
                }
            }
            catch {
                $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
                $reason = "PATCH gesendet, aber die Prüfung im Master schlug fehl: $failure"
                $failed.Add([pscustomobject]@{ Candidate = $candidate; Reason = $reason })
                Write-Log -Level WARN -Indent 2 -Counter $stepCounter -Message (
                    "${MemberFqdn}: ${label}: Antwort $answerText, Ergebnis: fehlgeschlagen ($reason)"
                )
                continue
            }

            if ($verification.Terminated) {
                $terminated.Add($candidate)
                $statusText = if ($verification.Found) { "Status im Master: $($verification.Status)" } else { 'im Master nicht mehr gelistet' }
                Write-Log -Symbol Done -Indent 2 -Counter $stepCounter -Message (
                    "${MemberFqdn}: ${label}: Antwort $answerText, Ergebnis: beendet ($statusText)."
                )
            }
            else {
                $reason = (
                    "PATCH gesendet, aber die Beziehung ist nach $TimeoutSeconds Sekunden im Master noch aktiv " +
                    '(Propagation-Timeout); ob sie beendet wird, ist im Master zu prüfen.'
                )
                $failed.Add([pscustomobject]@{ Candidate = $candidate; Reason = $reason })
                Write-Log -Level WARN -Indent 2 -Counter $stepCounter -Message (
                    "${MemberFqdn}: ${label}: Antwort $answerText, Ergebnis: fehlgeschlagen ($reason)"
                )
            }
        }
    }
    finally {
        $MemberSession.ForbiddenRetryRemaining = 0
    }

    return [pscustomobject]@{
        Terminated = $terminated.ToArray()
        Failed     = @($failed.ToArray())
        Skipped    = $skipped.ToArray()
        Gone       = $gone.ToArray()
    }
}

function Invoke-TerminationPhase {
    <#
    .SYNOPSIS
    Steuert die gesamte Phase BEENDEN (Frischlesen, Voraussetzungsprüfung, Einzelabfrage, Rollenaktivierung, PATCH und Nachbericht).

    .DESCRIPTION
    Diese zentrale Orchestrierungsfunktion wird am Ende von Invoke-MemberPhase2 sowie direkt in
    Remove-GovernanceRelationshipCandidate.ps1 (Menüpunkt [9]) innerhalb der aktiven Member-Sitzung aufgerufen. Sie liest aktive
    Beziehungen in Master001 frisch ein, klassifiziert Orphan und Empty erneut, grenzt optional über
    -SelectedRelationshipId auf vom Operator gewählte Beziehungen ein, prüft Voraussetzungen, verlangt je Beziehung
    einzeln die Eingabe der ersten acht Zeichen der ID, aktiviert erst nach dem ersten Ja die Beendigungsrolle, prüft
    vor jedem PATCH erneut in Master001 nach und dokumentiert anschließend die verbleibende Rollenabdeckung.

    .PARAMETER MemberSession
    Die aktive Member-Sitzung.

    .PARAMETER MasterSession
    Die aktive Master001-Sitzung.

    .PARAMETER Plan
    Der Member-Plan mit Templates, KnownTemplates, TemplatesLoaded und Prefix.

    .PARAMETER InitialCandidates
    Vorab entdeckte Kandidaten für Übersprung-Meldungen bei vorangegangenen Fehlern.

    .PARAMETER ExcludeRelationshipId
    Im selben Lauf erneuerte Beziehungs-IDs, die niemals beendet werden dürfen.

    .PARAMETER ExcludePolicyId
    Im selben Lauf angelegte oder erneuerte Template-IDs.

    .PARAMETER SelectedRelationshipId
    Optionale Eingrenzung auf ermittelte Orphan-/Empty-Kandidaten-IDs
    (für Remove-GovernanceRelationshipCandidate.ps1); unzulässige IDs werden abgewiesen.

    .PARAMETER PlannedNewCount
    Anzahl geplanter neuer Beziehungen für die -WhatIf-Vorschau.

    .PARAMETER HasPriorProblem
    Bricht das Beenden ab, falls vorangegangene Request-/Annahme-/Prüfschritte Fehler meldeten.

    .PARAMETER RoleActivationDurationMinutes
    Optionale PIM-Aktivierungsdauer (1 bis 1440 Minuten) für die Beendigungsrolle.

    .PARAMETER RoleActivationJustification
    Begründungstext für eine PIM-Aktivierung der Beendigungsrolle.

    .PARAMETER RoleActivationTicketNumber
    Optionale Ticketnummer für PIM.

    .PARAMETER RoleActivationTicketSystem
    Optionales Ticketsystem für PIM.

    .PARAMETER RenewExpiringRole
    Erlaubt die Erneuerung einer bald ablaufenden PIM-Beendigungsrolle.

    .PARAMETER TimeoutSeconds
    Maximale Wartezeit in Sekunden für Propagations- und Aktivierungsschritte.

    .OUTPUTS
    PSCustomObject mit Terminated (int), Failed (Array), Skipped (int), Declined (int) und RoleFailure (string).

    .NOTES
    Besitzt bewusst kein ShouldProcess; jede Beziehung erfordert zwingend ihre individuelle 8-Zeichen-Bestätigung.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MemberSession,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object] $Plan,

        [object[]] $InitialCandidates = @(),

        [string[]] $ExcludeRelationshipId = @(),

        [string[]] $ExcludePolicyId = @(),

        [string[]] $SelectedRelationshipId = @(),

        [int] $PlannedNewCount = 0,

        [switch] $HasPriorProblem,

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
    Assert-SessionKind -Kind Member -Operation 'Invoke-TerminationPhase'

    $memberFqdn = [string] $MemberSession.TenantFqdn
    $memberId = [string] $MemberSession.TenantId
    $masterId = [string] $MasterSession.TenantId
    $managed = @(Get-SafeArray -InputObject $Plan -Name 'Templates')
    $knownTemplates = @(Get-SafeArray -InputObject $Plan -Name 'KnownTemplates')
    $templatesLoaded = [bool] (
        Get-SafeProperty -InputObject $Plan -Name 'TemplatesLoaded' -Default ($managed.Count -gt 0 -or $knownTemplates.Count -gt 0)
    )

    Write-Phase -Title 'BEENDEN' -Kind Step

    $formatCandidateList = {
        param([object[]] $Items)

        @(
            foreach ($item in @($Items)) {
                "$($item.Id) ($($item.Kind), policyId '$($item.PolicyId)', Template $(Get-TerminationTemplateText -Candidate $item))"
            }
        ) -join '; '
    }

    # Bei vorangegangenen Fehlern in Phase 2 nichts fragen und nichts beenden.
    if ($HasPriorProblem -and -not $WhatIfPreference) {
        $initialCount = @($InitialCandidates).Count
        $initialList = & $formatCandidateList $InitialCandidates
        Write-Log -Level WARN -Indent 2 -Message (
            "${memberFqdn}: Phase 2 meldet Probleme beim Anlegen, bei der Annahme oder bei der Prüfung der Requests; " +
            "es wird nichts gefragt und nichts beendet (TerminationSkipped = $initialCount): $initialList."
        )

        return [pscustomobject]@{ Terminated = 0; Failed = @(); Skipped = $initialCount; Declined = 0; RoleFailure = '' }
    }

    # Aktive Beziehungen frisch in Master001 lesen und Kandidaten neu klassifizieren.
    try {
        $freshRelationships = @(
            Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                @(Get-GovernanceRelationship -GovernedTenantId $memberId -GoverningTenantId $masterId)
            }
        )
    }
    catch {
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
        $initialCount = @($InitialCandidates).Count
        $initialList = & $formatCandidateList $InitialCandidates
        Write-Log -Level WARN -Indent 2 -Message (
            "${memberFqdn}: Die aktiven Beziehungen konnten in der Phase BEENDEN im Master nicht erneut gelesen werden " +
            "($failure); es wird nichts gefragt und nichts beendet (TerminationSkipped = $initialCount): $initialList."
        )

        return [pscustomobject]@{ Terminated = 0; Failed = @(); Skipped = $initialCount; Declined = 0; RoleFailure = '' }
    }

    $reconciliationParameters = @{
        Template      = $managed
        KnownTemplate = $knownTemplates
        Relationship  = $freshRelationships
    }
    $freshReconciliation = Get-ReconciliationPlan @reconciliationParameters
    $candidateParameters = @{
        Reconciliation        = $freshReconciliation
        TemplatesLoaded       = $templatesLoaded
        ExcludeRelationshipId = $ExcludeRelationshipId
        ExcludePolicyId       = $ExcludePolicyId
    }
    $candidates = @(Get-TerminationCandidate @candidateParameters)
    $preSkippedCount = 0

    # Falls der Operator gezielte Beziehungs-IDs ausgewählt hat (Menüpunkt [9]), gegen die zulässigen Kandidaten prüfen.
    $requestedIds = @(
        foreach ($selId in @($SelectedRelationshipId)) {
            if (-not [string]::IsNullOrWhiteSpace($selId)) {
                $selId.Trim()
            }
        }
    )

    if ($requestedIds.Count -gt 0) {
        $filteredCandidates = [System.Collections.Generic.List[object]]::new()

        foreach ($reqId in $requestedIds) {
            $matched = $candidates |
                Where-Object { [string]::Equals([string] $_.Id, $reqId, [System.StringComparison]::OrdinalIgnoreCase) } |
                Select-Object -First 1

            if ($null -ne $matched) {
                $filteredCandidates.Add($matched)
            }
            else {
                $preSkippedCount++
                Write-Log -Level WARN -Indent 2 -Message (
                    "${memberFqdn}: Die ausgewählte Beziehung '$reqId' ist keine aktive verwaiste (Orphan) oder leere " +
                    '(Empty) Beziehung und darf nicht beendet werden; sie wird übersprungen.'
                )
            }
        }

        $candidates = $filteredCandidates.ToArray()
    }

    if ($candidates.Count -eq 0) {
        Write-Log -Symbol Info -Indent 2 -Message (
            "${memberFqdn}: Nach dem erneuten Lesen der aktiven Beziehungen liegt keine zu beendende Beziehung (Orphan oder Empty) mehr vor."
        )

        return [pscustomobject]@{ Terminated = 0; Failed = @(); Skipped = $preSkippedCount; Declined = 0; RoleFailure = '' }
    }

    # Sicherheitsmodus (WhatIf, ConfirmOff, NonInteractive, Ask) vor jeder Frage auswerten.
    $candidateListText = & $formatCandidateList $candidates
    $mode = Get-TerminationPromptMode

    if ($mode -eq 'WhatIf') {
        $roleInUse = @(Get-DelegatedRoleInUse -Session $MemberSession)
        $totalCandidates = $candidates.Count
        $position = 0

        foreach ($candidate in $candidates) {
            $position++
            $contextParameters = @{
                Candidate           = $candidate
                Position            = $position
                Total               = $totalCandidates
                MemberFqdn          = $memberFqdn
                MemberTenantId      = $memberId
                ActiveRelationships = $freshRelationships
                ExcludedIds         = @()
                RoleInUse           = $roleInUse
                PlannedNewCount     = $PlannedNewCount
            }
            $promptContext = Get-TerminationPromptContext @contextParameters

            foreach ($detailLine in @($promptContext.Detail)) {
                Write-Log -Indent 2 -Message "WhatIf: ${memberFqdn}: $detailLine"
            }

            Write-Log -Indent 2 -Message "WhatIf: ${memberFqdn}: $($promptContext.Prompt)"
        }

        Write-Log -Symbol Info -Indent 2 -Message (
            "WhatIf: ${memberFqdn}: $($candidates.Count) Frage(n) zum Beenden aufgelistet; es wird nichts gefragt, " +
            'nichts gesendet und nichts beendet.'
        )

        return [pscustomobject]@{ Terminated = 0; Failed = @(); Skipped = $preSkippedCount; Declined = 0; RoleFailure = '' }
    }

    if ($mode -eq 'ConfirmOff' -or $mode -eq 'NonInteractive') {
        $reason = if ($mode -eq 'ConfirmOff') {
            'Mit -Confirm:$false wird nicht nachgefragt'
        }
        else {
            'Die Sitzung ist nicht interaktiv; es wird nicht nachgefragt'
        }
        Write-Log -Level WARN -Indent 2 -Message (
            "${memberFqdn}: Es wurden $($candidates.Count) verwaiste oder leere Beziehung(en) zum Beenden festgestellt: " +
            "$candidateListText. $reason, und nichts wird beendet."
        )

        return [pscustomobject]@{ Terminated = 0; Failed = @(); Skipped = $preSkippedCount; Declined = 0; RoleFailure = '' }
    }

    # Scope, Beendigungsrolle und Sitzungslaufzeiten vor der ersten Rückfrage prüfen.
    $prerequisite = Resolve-TerminationPrerequisite -Session $MemberSession -RenewExpiringRole:$RenewExpiringRole
    $pendingRole = Get-SafeProperty -InputObject $prerequisite -Name 'Pending'
    $missingReasons = [System.Collections.Generic.List[string]]::new()

    foreach ($missingItem in @($prerequisite.Missing)) {
        $missingReasons.Add([string] $missingItem)
    }

    if ($prerequisite.Ready) {
        try {
            $memberLifetimeParameters = @{
                Session        = $MemberSession
                MinimumMinutes = $script:Phase2MinimumMinutes
            }

            if ($null -eq $pendingRole) {
                $memberLifetimeParameters.IncludeTerminationRole = $true
            }

            $null = Assert-SessionLifetime @memberLifetimeParameters
            $null = Assert-SessionLifetime -Session $MasterSession -MinimumMinutes $script:Phase2MinimumMinutes
        }
        catch {
            $missingReasons.Add(([string] $_.Exception.Message).Trim())
        }
    }

    $accountText = if ([string]::IsNullOrWhiteSpace([string] $MemberSession.Account)) {
        '(unbekannt)'
    }
    else {
        [string] $MemberSession.Account
    }

    if ($missingReasons.Count -gt 0) {
        Write-Log -Level WARN -Indent 2 -Message (
            "Voraussetzung zum Beenden nicht erfüllt im Tenant '$memberFqdn' ($memberId) für das Konto '$accountText': " +
            "Es fehlt: $($missingReasons -join '; '). Es wird nichts gefragt und nichts beendet " +
            "(Ergebnis: TerminationSkipped = $($candidates.Count)). Angeboten worden wären: $candidateListText."
        )

        return [pscustomobject]@{ Terminated = 0; Failed = @(); Skipped = $preSkippedCount + $candidates.Count; Declined = 0; RoleFailure = '' }
    }

    $completionParameters = @{
        Session                  = $MemberSession
        Justification            = $RoleActivationJustification
        TicketNumber             = $RoleActivationTicketNumber
        TicketSystem             = $RoleActivationTicketSystem
        ActivationTimeoutSeconds = [Math]::Min(120, $TimeoutSeconds)
    }

    if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
        $completionParameters.DurationMinutes = $RoleActivationDurationMinutes
    }

    $roleInUse = @(Get-DelegatedRoleInUse -Session $MemberSession)
    $confirmedCarriers = [System.Collections.Generic.List[object]]::new()
    $terminatedResults = [System.Collections.Generic.List[object]]::new()
    $failedResults = [System.Collections.Generic.List[object]]::new()
    $skippedResults = [System.Collections.Generic.List[object]]::new()
    $declinedResults = [System.Collections.Generic.List[string]]::new()
    $roleSkipped = 0
    $roleFailure = ''
    $style = Get-ConsoleStyle
    $totalCandidates = $candidates.Count
    $position = 0
    $executeConfirmed = {
        param(
            [Parameter(Mandatory)]
            [object] $Entry,

            [Parameter(Mandatory)]
            [int] $CandidatePosition
        )

        $selectionParameters = @{
            Confirmed      = @($Entry)
            MasterSession  = $MasterSession
            Prefix         = [string] (Get-SafeProperty -InputObject $Plan -Name 'Prefix' -Default '')
            MasterTenantId = $masterId
            MemberTenantId = $memberId
            MemberFqdn     = $memberFqdn
        }
        $selection = Select-CurrentTermination @selectionParameters

        foreach ($skippedSelection in @($selection.Skipped)) {
            $skippedResults.Add($skippedSelection)
        }

        if (@($selection.Proceed).Count -eq 0) {
            return
        }

        $currentRelationships = @($selection.Relationship)

        foreach ($currentRelationship in $currentRelationships) {
            $currentId = [string] (Get-SafeProperty -InputObject $currentRelationship -Name 'id')

            if (@($terminatedResults | Where-Object { [string] $_.Id -eq $currentId }).Count -gt 0) {
                Set-PlanValue -Plan $currentRelationship -Name 'status' -Value 'terminated'
            }
        }

        $executionParameters = @{
            MemberSession     = $MemberSession
            MasterSession     = $MasterSession
            Confirmed         = @($selection.Proceed)
            MasterTenantId    = $masterId
            MemberTenantId    = $memberId
            MemberFqdn        = $memberFqdn
            TimeoutSeconds    = $TimeoutSeconds
            FreshRelationship = $currentRelationships
            PositionOffset    = $CandidatePosition - 1
            TotalCount        = $totalCandidates
        }
        $execution = Invoke-RelationshipTermination @executionParameters

        foreach ($terminatedCandidate in @($execution.Terminated)) {
            $terminatedResults.Add($terminatedCandidate)
            $terminatedRelationship = $freshRelationships |
                Where-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'id') -eq [string] $terminatedCandidate.Id } |
                Select-Object -First 1

            if ($null -ne $terminatedRelationship) {
                Set-PlanValue -Plan $terminatedRelationship -Name 'status' -Value 'terminated'
            }
        }

        foreach ($failedCandidate in @($execution.Failed)) {
            $failedResults.Add($failedCandidate)
        }

        foreach ($skippedCandidate in @($execution.Skipped)) {
            $skippedResults.Add($skippedCandidate)
        }
    }

    # Jeden Kandidaten einzeln mit Rahmen anzeigen, 8-Zeichen-Eingabe prüfen und einzeln ausführen.
    foreach ($candidate in $candidates) {
        $position++
        $contextParameters = @{
            Candidate           = $candidate
            Position            = $position
            Total               = $totalCandidates
            MemberFqdn          = $memberFqdn
            MemberTenantId      = $memberId
            ActiveRelationships = $freshRelationships
            ExcludedIds         = @()
            RoleInUse           = $roleInUse
            PlannedNewCount     = 0
        }
        $promptContext = Get-TerminationPromptContext @contextParameters
        $detailLines = @($promptContext.Detail)
        $boxParameters = @{
            Title   = "Beenden $position von $totalCandidates"
            Row     = @($promptContext.BoxRows)
            Style   = $style
            Padding = 2 + 2 * 2
        }
        $box = Get-ConsoleBox @boxParameters

        Write-Log -ConsoleLine $box.Segment -Message "${memberFqdn}: $($detailLines[0])"

        for ($detailIndex = 1; $detailIndex -lt $detailLines.Count; $detailIndex++) {
            Write-Log -Detail -Message "${memberFqdn}: $($detailLines[$detailIndex])"
        }

        Write-Log -Symbol Wait -Indent 2 -Message "${memberFqdn}: $($promptContext.Prompt)"
        $answerParameters = @{
            RelationshipId = [string] $candidate.Id
            ExpectedInput  = [string] $promptContext.ExpectedInput
            Prompt         = [string] $promptContext.Prompt
            Detail         = $detailLines
        }
        $rawTyped = Read-TerminationAnswer @answerParameters
        $safeTyped = Protect-SensitiveText -Value $rawTyped
        $shownTyped = if ([string]::IsNullOrEmpty($safeTyped)) { '(leer)' } else { "'$safeTyped'" }

        if (Test-TerminationConfirmation -TypedInput $rawTyped -ExpectedInput $promptContext.ExpectedInput) {
            $candidate.Decision = 'Confirmed'
            $confirmedEntry = [pscustomobject]@{
                Candidate = $candidate
                Answer    = $shownTyped
            }
            Write-Log -Symbol Info -Indent 2 -Message (
                "${memberFqdn}: $(Get-TerminationLabel -Candidate $candidate): Eingabe $shownTyped stimmt mit " +
                "'$($promptContext.ExpectedInput)' überein — Antwort: Ja, Ergebnis: zum Beenden bestätigt."
            )

            if ($null -ne $pendingRole) {
                $completion = Complete-TerminationRole -Pending $pendingRole @completionParameters
                $pendingRole = $null
                $completionProblem = if ($completion.Ready) { '' } else { [string] $completion.Missing }

                if ($completion.Ready) {
                    try {
                        $null = Assert-SessionLifetime -Session $MemberSession -MinimumMinutes $script:Phase2MinimumMinutes -IncludeTerminationRole
                    }
                    catch {
                        $completionProblem = ([string] $_.Exception.Message).Trim()
                    }
                }

                if ($completionProblem) {
                    $candidate.Decision = 'Skipped'
                    $notTerminated = @($candidates | Select-Object -Skip ($position - 1))
                    $roleSkipped = $notTerminated.Count
                    $notTerminatedText = & $formatCandidateList $notTerminated

                    if ($completion.Fatal) {
                        $roleFailure = $completionProblem
                        Write-Log -Level ERROR -Indent 2 -Message (
                            "${memberFqdn}: $completionProblem. Es wird nichts mehr gefragt und nichts beendet " +
                            "(Ergebnis: TerminationSkipped = $roleSkipped). Nicht beendet: $notTerminatedText."
                        )
                    }
                    else {
                        Write-Log -Level WARN -Indent 2 -Message (
                            "Voraussetzung zum Beenden nicht erfüllt im Tenant '$memberFqdn' ($memberId) für das Konto " +
                            "'$accountText': Es fehlt: $completionProblem. Es wird nichts mehr gefragt und nichts beendet " +
                            "(Ergebnis: TerminationSkipped = $roleSkipped). Nicht beendet: $notTerminatedText."
                        )
                    }

                    break
                }
            }

            if ($promptContext.IsCarrier) {
                $confirmedCarriers.Add([pscustomobject]@{
                        Entry    = $confirmedEntry
                        Position = $position
                    })
            }
            else {
                & $executeConfirmed $confirmedEntry $position
            }
        }
        else {
            $candidate.Decision = 'Declined'
            $declinedLabel = Get-TerminationLabel -Candidate $candidate
            $declinedResults.Add($declinedLabel)

            if (-not $script:DeclinedTerminations.ContainsKey($memberFqdn)) {
                $script:DeclinedTerminations[$memberFqdn] = [System.Collections.Generic.List[string]]::new()
            }

            $script:DeclinedTerminations[$memberFqdn].Add($declinedLabel)
            Write-Log -Symbol Info -Indent 2 -Message (
                "${memberFqdn}: ${declinedLabel}: Eingabe $shownTyped (erwartet: " +
                "'$($promptContext.ExpectedInput)') — Antwort: Nein, Ergebnis: nicht beendet; die Beziehung bleibt aktiv."
            )
        }
    }

    # Zurückgestellte Trägerbeziehungen zuletzt ausführen und abschließend verbleibende Rollenabdeckung protokollieren.
    foreach ($carrier in $confirmedCarriers) {
        & $executeConfirmed $carrier.Entry $carrier.Position
    }

    if ($terminatedResults.Count -gt 0) {
        $coverageParameters = @{
            MasterSession  = $MasterSession
            MemberFqdn     = $memberFqdn
            MemberTenantId = $memberId
            MasterTenantId = $masterId
            Terminated     = $terminatedResults.ToArray()
        }
        Write-TerminationRoleCoverage @coverageParameters
    }

    return [pscustomobject]@{
        Terminated  = $terminatedResults.Count
        Failed      = $failedResults.ToArray()
        Skipped     = $preSkippedCount + $skippedResults.Count + $roleSkipped
        Declined    = $declinedResults.Count
        RoleFailure = $roleFailure
    }
}

function Write-TerminationRoleCoverage {
    <#
    .SYNOPSIS
    Liest nach abgeschlossenen Beendigungen die aktiven Beziehungen in Master001 erneut und berichtet die Rollenabdeckung.

    .DESCRIPTION
    Diese abschließende Prüffunktion wird am Ende von Invoke-TerminationPhase aufgerufen, wenn mindestens eine Beziehung
    beendet wurde. Sie ruft in Master001 über Get-GovernanceRelationship die verbleibenden aktiven Beziehungen ab,
    berechnet je beendeter Beziehung mit Get-SnapshotRoleCoverage die weiterhin gewährten und die entfallenen Rollen und
    protokolliert beides. Ein Lesefehler erzeugt lediglich eine Warnung, ohne das Member-Ergebnis nachträglich auf
    Failed zu setzen.

    .PARAMETER MasterSession
    Die aktive Master001-Sitzung.

    .PARAMETER MemberFqdn
    Der FQDN des Member-Tenants.

    .PARAMETER MemberTenantId
    Die Tenant-GUID des Member-Tenants.

    .PARAMETER MasterTenantId
    Die Tenant-GUID von Master001.

    .PARAMETER Terminated
    Die erfolgreich beendeten Kandidatenobjekte.

    .OUTPUTS
    Kein Rückgabewert. Protokolliert die Rollenabdeckung je beendeter Beziehung über Write-Log.

    .NOTES
    Bewertet ausschließlich die Snapshots verbleibender aktiver Beziehungen, keine lokalen Rollenzuweisungen im Member.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [object[]] $Terminated = @()
    )

    try {
        $relationships = @(
            Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                @(Get-GovernanceRelationship -GovernedTenantId $MemberTenantId -GoverningTenantId $MasterTenantId)
            }
        )
    }
    catch {
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
        Write-Log -Level WARN -Indent 2 -Message (
            "${MemberFqdn}: Prüfung nach dem Beenden: Die aktiven Beziehungen konnten im Master nicht erneut gelesen " +
            "werden ($failure); welche Rollen weiterhin gewährt werden, ist nicht ermittelt."
        )

        return
    }

    $terminatedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($candidate in @($Terminated)) {
        [void] $terminatedIds.Add([string] $candidate.Id)
    }

    $remainingActive = @(
        $relationships | Where-Object {
            $null -ne $_ -and
            [string] (Get-SafeProperty -InputObject $_ -Name 'status') -eq 'active' -and
            -not $terminatedIds.Contains([string] (Get-SafeProperty -InputObject $_ -Name 'id'))
        }
    )

    foreach ($candidate in @($Terminated)) {
        $coverageParameters = @{
            Relationship     = $candidate.Relationship
            RemainingActive  = $remainingActive
            FallbackRoleName = @(Get-SafeArray -InputObject $candidate -Name 'RoleNames')
        }
        $coverage = Get-SnapshotRoleCoverage @coverageParameters
        $keptText = if ($coverage.Kept.Count -gt 0) { $coverage.Kept -join ', ' } else { 'keine' }
        $droppedText = if ($coverage.Dropped.Count -gt 0) { $coverage.Dropped -join ', ' } else { 'keine' }
        Write-Log -Symbol Info -Indent 2 -Message (
            "${MemberFqdn}: Nach dem Beenden von $(Get-TerminationLabel -Candidate $candidate) (Prüfung anhand der " +
            'Snapshots der verbleibenden aktiven Beziehungen, keine Abfrage der Rollenzuweisungen im Member): Rollen, ' +
            "die weiterhin über aktive Beziehungen gewährt werden: $keptText. Rollen, die entfallen sind: $droppedText."
        )
    }
}
