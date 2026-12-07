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

    Die sichtbare Option [6] (Remove-GovernanceRelationshipCandidate.ps1) nutzt einen eigenen Abschnitt am Ende dieses
    Moduls: Bereinigungsplan aus dem frischen Option-[4]-Assessment, exakte ID-Revalidierung, Einzelbestätigung über
    übergebene Entscheidungsanbieter, PATCH mit client-request-id und strenge Verifikation, die ausschließlich den
    Status terminated der exakt gleichen Beziehung als Erfolg wertet. Die historischen Pfade bleiben unverändert.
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
    Diese reine Auswahlfunktion wird in Find-GovernanceRelationshipCandidate.ps1 (historische Direktaktion 8),
    Invoke-MemberPhase2, Invoke-TerminationPhase und Select-CurrentTermination aufgerufen. Die sichtbare Option [6]
    verwendet sie nicht als Kandidatenquelle. Sie liefert ausschließlich Kandidaten, wenn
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
    Beziehungen anderer Gruppen (OtherGroup) werden hier grundsätzlich niemals aufgenommen. Empty-Einträge werden nur
    angeboten, wenn Get-GovernanceEmptyTemplateEvidence gelieferte, gültige und leere Rollen- und Anwendungszuweisungen
    nachweist; nicht verfügbare oder fehlerhafte Zuweisungsdaten werden nie als leeres Template behandelt.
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
        # Ein leeres Template gilt nur mit nachweislich gelieferten, gültigen und leeren Zuweisungssammlungen als
        # Empty. Nicht gelieferte, fehlerhafte oder teilweise gelieferte Daten werden niemals als null Zuweisungen gewertet.
        if (-not (Get-GovernanceEmptyTemplateEvidence -Template $entry.Template).Proven) {
            continue
        }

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
    Diese lesende Discovery-Funktion bedient Find-GovernanceRelationshipCandidate.ps1 (historische Direktaktion 8)
    innerhalb einer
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
    Verhindert unnötige PIM-Aktivierungen und Browser-Anmeldungen, wenn der Operator alle Kandidaten ablehnt. Besitzt die
    Sitzung keine primäre Member-Rolle (sichtbare Option [6], AccessCapability RelationshipManagement), ist die
    Beendigungsrolle die einzige Pflichtrolle des neuen Tokens; nach erfolgreicher PIM-Aktivierung werden ihre sicheren
    Aktivierungsmetadaten wie bei der Primärrolle gespeichert, damit dieselbe begrenzte Token-Propagation gilt.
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
    $relationshipManagementOnly = [string]::IsNullOrWhiteSpace([string] (Get-SafeProperty -InputObject $Session -Name 'RoleDefinitionId'))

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

                # Ohne Primärrolle trägt die Beendigungsrolle die sicheren Aktivierungsmetadaten für den begrenzten
                # Token-Propagationsretry; eine bestehende Primärrolle der regulären Abläufe bleibt unberührt.
                if (
                    $relationshipManagementOnly -and
                    [string]::Equals([string] $activation.Status, 'Provisioned', [System.StringComparison]::OrdinalIgnoreCase)
                ) {
                    $activationMetadata = Get-GovernanceRoleAssignmentMetadata -Entries $entries
                    $Session.RoleActivationId = [string] $activation.RequestId
                    $Session.RoleActivationStatus = [string] $activation.Status
                    $Session.RoleActivationRoleDefinitionId = [string] $plan.Entry.RoleDefinitionId
                    $Session.RoleActivationStartUtc = $activationMetadata.StartUtc
                    $Session.RoleActivationEndUtc = $activationMetadata.EndUtc
                    Save-GovernanceAuthenticationContext -Session $Session
                }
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

        $updateParameters = if ($relationshipManagementOnly) {
            @{
                Session   = $Session
                RoleEntry = [pscustomobject]@{
                    RoleName         = $roleText
                    RoleDefinitionId = [string] $plan.RoleDefinitionId
                }
            }
        }
        else {
            @{
                Session             = $Session
                RoleEntry           = [pscustomobject]@{
                    RoleName         = [string] $Session.RoleName
                    RoleDefinitionId = [string] $Session.RoleDefinitionId
                }
                AdditionalRoleEntry = @($plan.Entry)
            }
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
    mit Status terminated). Sie wird ausschließlich von Invoke-RelationshipTermination (historische Pfade) und von
    Invoke-GovernanceRelationshipCleanupTermination (sichtbare Option [6]) nach gültiger 8-Zeichen-Eingabe, frischer
    Master001-Gegenprüfung und bestandenem Selbstaussperrungsschutz aufgerufen und besitzt bewusst kein ShouldProcess.

    .PARAMETER RelationshipId
    Die eindeutige ID der zu beendenden Governance-Beziehung.

    .PARAMETER ClientRequestId
    Optionale, vom Aufrufer erzeugte GUID für den HTTP-Header client-request-id. Sie korreliert die Beendigung ohne
    Tokens oder Autorisierungsheader mit den Diagnosedaten von Microsoft Graph. Ohne Angabe wird kein Zusatzheader gesendet.

    .PARAMETER ResponseMetadata
    Optionale Hashtable, in die Invoke-MgGraphRequest sichere Korrelationswerte (StatusCode, RequestId,
    ClientRequestId) der Antwort einträgt.

    .OUTPUTS
    Kein Rückgabewert. Löst bei HTTP-Ablehnung den Graph-ErrorRecord an den Aufrufer aus.

    .NOTES
    Eine der sechs autorisierten Schreibfunktionen über Invoke-Graph; es gibt für Beendigungen niemals einen Rückfall.
    Historische Aufrufer ohne ClientRequestId senden unverändert genau denselben PATCH ohne Zusatzheader.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RelationshipId,

        [string] $ClientRequestId = '',

        [AllowNull()]
        [hashtable] $ResponseMetadata = $null
    )

    Assert-SessionKind -Kind Member -Operation 'Stop-GovernanceRelationship'

    if ($RelationshipId -notmatch $script:SafeIdPattern) {
        throw "Ungültige Beziehungs-ID: $RelationshipId"
    }

    if ($ClientRequestId -and $ClientRequestId -notmatch $script:GuidPattern) {
        throw "Ungültige client-request-id: $ClientRequestId"
    }

    # Einzelnen PATCH-Aufruf an den v1.0-Endpunkt im Member-Tenant absenden; der Zusatzheader ist nur optional.
    $uri = '{0}/{1}' -f $script:RelationshipsEndpoint, $RelationshipId
    $body = [ordered]@{ status = 'terminated' }
    $headers = if ($ClientRequestId) { @{ 'client-request-id' = $ClientRequestId } } else { $null }
    $null = Invoke-Graph -Method PATCH -Uri $uri -Body $body -Headers $headers -ResponseMetadata $ResponseMetadata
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
    Für die historischen Pfade die einzige Aufruferin von Stop-GovernanceRelationship; die sichtbare Option [6] nutzt
    stattdessen Invoke-GovernanceRelationshipCleanupTermination.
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
    Diese zentrale Orchestrierungsfunktion wird am Ende von Invoke-MemberPhase2 sowie über den historischen Pfad von
    Remove-GovernanceRelationshipCandidate.ps1 (historische Direktaktion 9, Schalter -LegacyCandidateTermination)
    innerhalb der aktiven Member-Sitzung aufgerufen. Die sichtbare Option [6] verwendet sie nicht. Sie liest aktive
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

    # Falls der Operator gezielte Beziehungs-IDs ausgewählt hat (historische Direktaktion 9), gegen die zulässigen Kandidaten prüfen.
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

# ---------------------------------------------------------------------------
# Sichtbare Option [6]: Bereinigungsplan für bestätigte Orphan- und Empty-Beziehungen
# ---------------------------------------------------------------------------

function Get-GovernanceEmptyTemplateEvidence {
    <#
    .SYNOPSIS
    Prüft, ob ein verwaltetes Template nachweislich leer ist: gültige ID, gelieferte, gültige und leere Zuweisungen.

    .DESCRIPTION
    Diese reine Sicherheitsfunktion ist die gemeinsame Empty-Schutzregel für den historischen Kandidatenpfad
    (Get-TerminationCandidate) und die sichtbare Option [6]. Ein Template gilt nur dann als leer, wenn seine Template-ID
    gültig ist, beide Zuweisungssammlungen von Microsoft Graph geliefert und strukturell gültig sind
    (RoleAssignmentsAvailable und ApplicationAssignmentsAvailable = $true, Zustand Available oder Empty), beide Zähler
    nachweislich null sind und die vorhandenen Sammlungen keine Einträge enthalten. Nicht gelieferte, fehlerhafte,
    teilweise gelieferte oder unbekannte Zuweisungsdaten werden niemals als null Zuweisungen gewertet. Die Funktion ruft
    Microsoft Graph nicht auf und verändert das Template nicht.

    .PARAMETER Template
    Verwaltetes Template aus Get-ManagedTemplate oder ein gleich aufgebautes Objekt. Darf $null sein.

    .OUTPUTS
    PSCustomObject mit Proven (bool), ReasonCode, Reason, TemplateId, RoleCount, ApplicationCount,
    RoleAssignmentsState und ApplicationAssignmentsState.

    .NOTES
    Objekte ohne die Verfügbarkeitsfelder gelten bewusst als nicht nachgewiesen; so kann kein älteres oder
    unvollständiges Templateobjekt versehentlich als leeres Template beendet werden.
    #>
    param(
        [AllowNull()]
        [object] $Template
    )

    $evidence = [ordered]@{
        Proven                      = $false
        ReasonCode                  = ''
        Reason                      = ''
        TemplateId                  = ''
        RoleCount                   = $null
        ApplicationCount            = $null
        RoleAssignmentsState        = ''
        ApplicationAssignmentsState = ''
    }

    if ($null -eq $Template) {
        $evidence.ReasonCode = 'TemplateUnavailable'
        $evidence.Reason = 'Für die Beziehung liegt kein aktuelles Template vor.'

        return [pscustomobject] $evidence
    }

    $evidence.TemplateId = ([string] (Get-SafeProperty -InputObject $Template -Name 'Id')).Trim()
    $evidence.RoleAssignmentsState = [string] (Get-SafeProperty -InputObject $Template -Name 'RoleAssignmentsState')
    $evidence.ApplicationAssignmentsState = [string] (
        Get-SafeProperty -InputObject $Template -Name 'ApplicationAssignmentsState'
    )

    if ($evidence.TemplateId -notmatch $script:SafeIdPattern) {
        $evidence.ReasonCode = 'InvalidTemplateIdentity'
        $evidence.Reason = 'Das Template besitzt keine gültige Template-ID.'

        return [pscustomobject] $evidence
    }

    $collections = @(
        [pscustomobject]@{
            Kind            = 'Role'
            AvailableField  = 'RoleAssignmentsAvailable'
            StateField      = 'RoleAssignmentsState'
            CountField      = 'RoleCount'
            CollectionField = 'delegatedAdministrationRoleAssignments'
            Label           = 'Rollenzuweisungen'
        }
        [pscustomobject]@{
            Kind            = 'Application'
            AvailableField  = 'ApplicationAssignmentsAvailable'
            StateField      = 'ApplicationAssignmentsState'
            CountField      = 'ApplicationCount'
            CollectionField = 'multiTenantApplicationsToProvision'
            Label           = 'Anwendungszuweisungen'
        }
    )

    foreach ($collection in $collections) {
        $available = Get-SafeProperty -InputObject $Template -Name $collection.AvailableField
        $state = [string] (Get-SafeProperty -InputObject $Template -Name $collection.StateField)
        $stateText = if ([string]::IsNullOrWhiteSpace($state)) { 'nicht geliefert' } else { $state }

        if ($available -isnot [bool] -or -not $available -or $state -notin @('Available', 'Empty')) {
            $evidence.ReasonCode = "$($collection.Kind)AssignmentsUnavailable"
            $evidence.Reason = (
                "$($collection.Label) des Templates wurden nicht vollständig und gültig geliefert (Zustand: $stateText)."
            )

            return [pscustomobject] $evidence
        }

        $countValue = 0
        $countRaw = Get-SafeProperty -InputObject $Template -Name $collection.CountField

        if ($null -eq $countRaw -or -not [int]::TryParse([string] $countRaw, [ref] $countValue)) {
            $evidence.ReasonCode = "$($collection.Kind)AssignmentsUnavailable"
            $evidence.Reason = "Die Anzahl der $($collection.Label) des Templates ist nicht lesbar."

            return [pscustomobject] $evidence
        }

        $entryCount = @(Get-SafeArray -InputObject $Template -Name $collection.CollectionField).Count

        if ($countValue -ne 0 -or $entryCount -ne 0) {
            $evidence.ReasonCode = "$($collection.Kind)AssignmentsPresent"
            $evidence.Reason = (
                "Das Template enthält $([Math]::Max($countValue, $entryCount)) $($collection.Label) und ist nicht leer."
            )

            return [pscustomobject] $evidence
        }

        $evidence["$($collection.Kind)Count"] = 0
    }

    $evidence.Proven = $true
    $evidence.Reason = 'Rollen- und Anwendungszuweisungen wurden gültig und leer geliefert.'

    return [pscustomobject] $evidence
}

function Get-GovernanceRelationshipFact {
    <#
    .SYNOPSIS
    Normalisiert die stabilen Identitäts- und Snapshot-Fakten einer rohen Governance-Beziehung für Option [6].

    .DESCRIPTION
    Diese reine Hilfsfunktion liest ausschließlich die dokumentierten Eigenschaften einer Microsoft-Graph-Beziehung
    (id, governingTenantId, governedTenantId, status, createdType, creationDateTime und policySnapshot mit policyId,
    version, governedTenantCanTerminate sowie beiden Zuweisungssammlungen). Sie unterscheidet geliefert, nicht
    geliefert und fehlerhaft, ohne fehlende Werte zu erraten. Anzeigenamen, Rollen, Anwendungen oder Zeitstempel werden
    nie zur Identifikation verwendet. Die Funktion ruft Microsoft Graph nicht auf und verändert die Beziehung nicht.

    .PARAMETER Relationship
    Rohes Beziehungsobjekt aus Microsoft Graph. Darf $null sein.

    .OUTPUTS
    PSCustomObject mit RelationshipId, RelationshipIdValid, GoverningTenantId, GovernedTenantId, TenantIdsValid,
    Status, CreatedType, SnapshotAvailable, PolicyTemplateId, PolicyTemplateIdValid, PolicyTemplateVersion,
    GovernedTenantCanTerminate, GovernedTenantCanTerminateState (True, False, NotDelivered oder Malformed),
    RoleAssignments, ApplicationAssignments, SnapshotAssignmentsAvailable und CreatedDateTime.

    .NOTES
    Eine gültige Beziehungs-ID muss mindestens acht Zeichen besitzen, weil die Einzelbestätigung genau dieses Präfix
    verlangt. GUID-Vergleiche erfolgen bei den Aufrufern immer ohne Beachtung der Groß-/Kleinschreibung.
    #>
    param(
        [AllowNull()]
        [object] $Relationship
    )

    $relationshipId = ([string] (Get-SafeProperty -InputObject $Relationship -Name 'id')).Trim()
    $governingTenantId = ([string] (Get-SafeProperty -InputObject $Relationship -Name 'governingTenantId')).Trim()
    $governedTenantId = ([string] (Get-SafeProperty -InputObject $Relationship -Name 'governedTenantId')).Trim()
    $status = ([string] (Get-SafeProperty -InputObject $Relationship -Name 'status')).Trim()
    $createdType = ([string] (Get-SafeProperty -InputObject $Relationship -Name 'createdType')).Trim()
    $snapshot = Get-SafeProperty -InputObject $Relationship -Name 'policySnapshot'
    $snapshotAvailable = (
        $null -ne $snapshot -and
        $snapshot -isnot [string] -and
        $snapshot -isnot [System.ValueType] -and
        ($snapshot -is [System.Collections.IDictionary] -or $snapshot -isnot [System.Collections.IEnumerable])
    )
    $policyTemplateId = ''
    $rawVersion = $null
    $canTerminate = $null
    $canTerminateState = 'NotDelivered'

    if ($snapshotAvailable) {
        $policyTemplateId = ([string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId')).Trim()
        $rawVersion = Get-SafeProperty -InputObject $snapshot -Name 'version'
        $canTerminateValue = Get-SafeProperty -InputObject $snapshot -Name 'governedTenantCanTerminate'

        # Ein gelieferter Wahrheitswert wird übernommen; jeder andere gelieferte Typ gilt als fehlerhaft und nie als true.
        if ($null -ne $canTerminateValue) {
            if ($canTerminateValue -is [bool]) {
                $canTerminate = [bool] $canTerminateValue
                $canTerminateState = if ($canTerminate) { 'True' } else { 'False' }
            }
            else {
                $canTerminateState = 'Malformed'
            }
        }
    }
    else {
        $snapshot = $null
    }

    $roleCollection = Get-GovernanceTemplateAssignmentCollection -InputObject $snapshot -Name 'delegatedAdministrationRoleAssignments'
    $applicationCollection = Get-GovernanceTemplateAssignmentCollection -InputObject $snapshot -Name 'multiTenantApplicationsToProvision'
    $createdValue = Get-SafeProperty -InputObject $Relationship -Name 'creationDateTime' -Default (
        Get-SafeProperty -InputObject $Relationship -Name 'createdDateTime'
    )

    return [pscustomobject]@{
        RelationshipId                  = $relationshipId
        RelationshipIdValid             = ($relationshipId -match $script:SafeIdPattern) -and $relationshipId.Length -ge 8
        GoverningTenantId               = $governingTenantId
        GovernedTenantId                = $governedTenantId
        TenantIdsValid                  = ($governingTenantId -match $script:GuidPattern) -and ($governedTenantId -match $script:GuidPattern)
        Status                          = $status
        CreatedType                     = $createdType
        SnapshotAvailable               = [bool] $snapshotAvailable
        PolicyTemplateId                = $policyTemplateId
        PolicyTemplateIdValid           = $policyTemplateId -match $script:SafeIdPattern
        PolicyTemplateVersion           = ConvertTo-TemplateVersionNumber -Value $rawVersion
        GovernedTenantCanTerminate      = $canTerminate
        GovernedTenantCanTerminateState = $canTerminateState
        RoleAssignments                 = $roleCollection
        ApplicationAssignments          = $applicationCollection
        SnapshotAssignmentsAvailable    = [bool] $roleCollection.Available -and [bool] $applicationCollection.Available
        CreatedDateTime                 = ConvertTo-UtcDateTime -Value $createdValue
    }
}

function Get-GovernanceRelationshipImpact {
    <#
    .SYNOPSIS
    Erzeugt den strukturierten Auswirkungs-Snapshot einer Bereinigungsbeziehung aus ihrem gespeicherten policySnapshot.

    .DESCRIPTION
    Diese reine Berechnungsfunktion der sichtbaren Option [6] beschreibt vor jeder Planfreigabe und vor jeder
    Einzelbestätigung exakt, was eine Beziehung im Member-Tenant bereitstellt: Rollenzuweisungen mit Rollen-IDs,
    Gruppennamen und Gruppen-IDs, Anwendungen mit App-IDs, Service-Principal-Objekt-IDs und Berechtigungen
    (resourceAppId, Berechtigungs-ID, Name und Typ). Zusätzlich ermittelt sie mit Get-SnapshotRoleCoverage, welche
    Rollen weitere aktive Beziehungen weiterhin gewähren, ob die Beziehung eine delegierte Sitzungsrolle trägt
    (Test-RelationshipGrantsRole) und ob sie die letzte aktive Beziehung außer default ist. Nicht gelieferte oder
    fehlerhafte Snapshot-Daten werden als nicht lesbar ausgewiesen und niemals als "keine Zuweisungen" beschrieben. Die
    Funktion ruft Microsoft Graph nicht auf.

    .PARAMETER Relationship
    Rohe Beziehung, deren policySnapshot ausgewertet wird.

    .PARAMETER Member
    Objekt mit MemberName, MemberTenantFqdn und MemberTenantId der konfigurierten Member-Identität.

    .PARAMETER CandidateType
    Orphan, Empty oder leer bei Nicht-Kandidaten.

    .PARAMETER TemplateDisplayName
    Anzeigetext des Templates; für Orphan stets "Nicht mehr vorhandenes Template".

    .PARAMETER OtherActiveRelationship
    Übrige Beziehungen desselben Members; nur aktive mit abweichender ID werden für die Rollenabdeckung gezählt.

    .PARAMETER RoleInUse
    Delegierte Sitzungsrollen aus Get-DelegatedRoleInUse; leer vor der Member-Anmeldung oder bei lokalen Konten.

    .PARAMETER EligibilityReason
    Fachliche Begründung der Eignung.

    .PARAMETER EligibilityDiagnostics
    Sichere Diagnosezeilen der Eignungsprüfung.

    .OUTPUTS
    PSCustomObject mit Member-Identität, Beziehungsidentität, Status, CreatedType, GovernedTenantCanTerminate,
    SnapshotReadable, Rollen-, Gruppen-, Anwendungs- und Berechtigungsdaten, Rollenabdeckung und Trägerkennzeichen.

    .NOTES
    Für Orphan wird niemals ein gelöschter Templatename erfunden; die exakte Template-ID bleibt erhalten.
    #>
    param(
        [AllowNull()]
        [object] $Relationship,

        [AllowNull()]
        [object] $Member = $null,

        [string] $CandidateType = '',

        [string] $TemplateDisplayName = '',

        [AllowEmptyCollection()]
        [object[]] $OtherActiveRelationship = @(),

        [AllowEmptyCollection()]
        [object[]] $RoleInUse = @(),

        [string] $EligibilityReason = '',

        [AllowEmptyCollection()]
        [string[]] $EligibilityDiagnostics = @()
    )

    $facts = Get-GovernanceRelationshipFact -Relationship $Relationship
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $roleAssignments = [System.Collections.Generic.List[object]]::new()
    $roleIds = [System.Collections.Generic.List[string]]::new()
    $roleNames = [System.Collections.Generic.List[string]]::new()
    $groupIds = [System.Collections.Generic.List[string]]::new()
    $groupNames = [System.Collections.Generic.List[string]]::new()

    foreach ($assignment in @($facts.RoleAssignments.Items)) {
        $group = Get-SafeProperty -InputObject $assignment -Name 'group'
        $groupId = ([string] (Get-SafeProperty -InputObject $group -Name 'id')).Trim()
        $groupName = ([string] (Get-SafeProperty -InputObject $assignment -Name 'groupDisplayName')).Trim()

        if (-not $groupName) {
            $groupName = ([string] (Get-SafeProperty -InputObject $group -Name 'displayName')).Trim()
        }

        $roleTemplates = [System.Collections.Generic.List[object]]::new()

        foreach ($roleTemplate in @(Get-SafeArray -InputObject $assignment -Name 'roleTemplates')) {
            $roleId = ([string] (Get-SafeProperty -InputObject $roleTemplate -Name 'id')).Trim()
            $roleName = ([string] (Get-SafeProperty -InputObject $roleTemplate -Name 'name')).Trim()
            $roleLabel = if ($roleName) { $roleName } else { $roleId }
            $roleTemplates.Add([pscustomobject]@{ Id = $roleId; Name = $roleName })

            if ($roleId -and -not $roleIds.Contains($roleId)) {
                $roleIds.Add($roleId)
            }

            if ($roleLabel -and -not $roleNames.Contains($roleLabel)) {
                $roleNames.Add($roleLabel)
            }
        }

        if ($groupId -and -not $groupIds.Contains($groupId)) {
            $groupIds.Add($groupId)
        }

        if ($groupName -and -not $groupNames.Contains($groupName)) {
            $groupNames.Add($groupName)
        }

        $roleAssignments.Add([pscustomobject]@{
                RoleTemplates = [object[]] $roleTemplates.ToArray()
                GroupId       = $groupId
                GroupName     = $groupName
            })
    }

    $applications = [System.Collections.Generic.List[object]]::new()
    $appIds = [System.Collections.Generic.List[string]]::new()
    $objectIds = [System.Collections.Generic.List[string]]::new()
    $permissions = [System.Collections.Generic.List[object]]::new()

    foreach ($application in @($facts.ApplicationAssignments.Items)) {
        $appId = ([string] (Get-SafeProperty -InputObject $application -Name 'appId')).Trim()
        $objectId = ([string] (Get-SafeProperty -InputObject $application -Name 'objectId')).Trim()
        $applicationPermissions = [System.Collections.Generic.List[object]]::new()

        foreach ($resourceAccess in @(Get-SafeArray -InputObject $application -Name 'requiredResourceAccesses')) {
            $resourceAppId = ([string] (Get-SafeProperty -InputObject $resourceAccess -Name 'resourceAppId')).Trim()

            foreach ($permission in @(Get-SafeArray -InputObject $resourceAccess -Name 'permissions')) {
                $permissionEntry = [pscustomobject]@{
                    AppId          = $appId
                    ResourceAppId  = $resourceAppId
                    PermissionId   = ([string] (Get-SafeProperty -InputObject $permission -Name 'id')).Trim()
                    PermissionName = ([string] (Get-SafeProperty -InputObject $permission -Name 'name')).Trim()
                    PermissionType = ([string] (Get-SafeProperty -InputObject $permission -Name 'type')).Trim()
                }
                $applicationPermissions.Add($permissionEntry)
                $permissions.Add($permissionEntry)
            }
        }

        if ($appId -and -not $appIds.Contains($appId)) {
            $appIds.Add($appId)
        }

        if ($objectId -and -not $objectIds.Contains($objectId)) {
            $objectIds.Add($objectId)
        }

        $applications.Add([pscustomobject]@{
                AppId       = $appId
                ObjectId    = $objectId
                DisplayName = ([string] (Get-SafeProperty -InputObject $application -Name 'displayName')).Trim()
                Permissions = [object[]] $applicationPermissions.ToArray()
            })
    }

    # Rollenabdeckung nur gegen weitere aktive Beziehungen mit anderer ID berechnen.
    $remainingActive = @(
        $OtherActiveRelationship |
            Where-Object {
                $null -ne $_ -and
                [string]::Equals(([string] (Get-SafeProperty -InputObject $_ -Name 'status')).Trim(), 'active', $comparison) -and
                -not [string]::Equals(
                    ([string] (Get-SafeProperty -InputObject $_ -Name 'id')).Trim(),
                    $facts.RelationshipId,
                    $comparison
                )
            }
    )
    $coverage = Get-SnapshotRoleCoverage -Relationship $Relationship -RemainingActive $remainingActive
    $carrierRoles = [System.Collections.Generic.List[string]]::new()

    foreach ($sessionRole in @($RoleInUse | Where-Object { $null -ne $_ })) {
        $grantParameters = @{
            Relationship     = $Relationship
            RoleDisplayName  = [string] (Get-SafeProperty -InputObject $sessionRole -Name 'Name')
            RoleDefinitionId = [string] (Get-SafeProperty -InputObject $sessionRole -Name 'Id')
        }

        if ((Test-RelationshipGrantsRole @grantParameters) -and -not $carrierRoles.Contains($grantParameters.RoleDisplayName)) {
            $carrierRoles.Add($grantParameters.RoleDisplayName)
        }
    }

    $remainingNonDefault = @(
        $remainingActive |
            Where-Object {
                -not [string]::Equals(
                    [string] (Get-RelationshipPolicy -Relationship $_).PolicyId,
                    $script:DefaultTemplateId,
                    $comparison
                )
            }
    ).Count
    $snapshotReadable = $facts.SnapshotAvailable -and $null -ne $facts.PolicyTemplateVersion -and $facts.SnapshotAssignmentsAvailable
    $snapshotIssue = if ($snapshotReadable) {
        ''
    }
    elseif (-not $facts.SnapshotAvailable) {
        'Der policySnapshot der Beziehung wurde nicht geliefert.'
    }
    elseif ($null -eq $facts.PolicyTemplateVersion) {
        'Die Version im policySnapshot ist nicht lesbar.'
    }
    else {
        (
            "Die Zuweisungen im policySnapshot sind nicht vollständig geliefert (Rollen: $($facts.RoleAssignments.State), " +
            "Anwendungen: $($facts.ApplicationAssignments.State))."
        )
    }

    return [pscustomobject]@{
        MemberName                        = Get-SafeProperty -InputObject $Member -Name 'MemberName'
        MemberTenantFqdn                  = [string] (Get-SafeProperty -InputObject $Member -Name 'MemberTenantFqdn')
        MemberTenantId                    = [string] (Get-SafeProperty -InputObject $Member -Name 'MemberTenantId')
        RelationshipId                    = $facts.RelationshipId
        CandidateType                     = $CandidateType
        PolicyTemplateId                  = $facts.PolicyTemplateId
        PolicyTemplateVersion             = $facts.PolicyTemplateVersion
        TemplateDisplayName               = $TemplateDisplayName
        RelationshipCreatedDateTime       = $facts.CreatedDateTime
        RelationshipStatus                = $facts.Status
        CreatedType                       = $facts.CreatedType
        GovernedTenantCanTerminate        = $facts.GovernedTenantCanTerminate
        GovernedTenantCanTerminateState   = $facts.GovernedTenantCanTerminateState
        SnapshotReadable                  = [bool] $snapshotReadable
        SnapshotIssue                     = $snapshotIssue
        RoleAssignmentsState              = [string] $facts.RoleAssignments.State
        ApplicationAssignmentsState       = [string] $facts.ApplicationAssignments.State
        RoleAssignments                   = [object[]] $roleAssignments.ToArray()
        RoleIds                           = [string[]] $roleIds.ToArray()
        RoleNames                         = [string[]] $roleNames.ToArray()
        GroupIds                          = [string[]] $groupIds.ToArray()
        GroupNames                        = [string[]] $groupNames.ToArray()
        ApplicationAssignments            = [object[]] $applications.ToArray()
        AppIds                            = [string[]] $appIds.ToArray()
        ServicePrincipalObjectIds         = [string[]] $objectIds.ToArray()
        Permissions                       = [object[]] $permissions.ToArray()
        RolesRetainedByOtherRelationships = [string[]] $coverage.Kept.ToArray()
        RolesRemoved                      = [string[]] $coverage.Dropped.ToArray()
        IsCarrier                         = $carrierRoles.Count -gt 0
        CarrierRoles                      = [string[]] $carrierRoles.ToArray()
        RemainingActiveRelationships      = $remainingActive.Count
        IsLastNonDefaultRelationship      = $remainingNonDefault -le 0
        EligibilityReason                 = $EligibilityReason
        EligibilityDiagnostics            = [string[]] @($EligibilityDiagnostics)
    }
}

function Get-GovernanceRelationshipCleanupClassification {
    <#
    .SYNOPSIS
    Ordnet eine bewertete Beziehung deterministisch genau einer Bereinigungskategorie der sichtbaren Option [6] zu.

    .DESCRIPTION
    Diese reine Klassifizierungsfunktion wendet die feste Sicherheitsrangfolge an: 1. Assessment- oder Inventarfehler,
    2. ungültige oder nicht verfügbare Kandidatendaten, 3. nicht aktive Beziehung, 4. default oder addOnTenant,
    5. Tenant- oder Konfigurationsabweichung, 6. OtherGroup, 7. doppelte aktive Beziehungen, 8. unsicherer
    Requestzustand, 9. createdType- oder Beendigungsrichtlinie, 10. Orphan, 11. Empty, 12. kein Kandidat. Kategorien
    sind Candidate, Excluded, Blocked, NotApplicable und Failed; Kandidatentypen ausschließlich Orphan und Empty. Eine
    Beziehung kann dadurch nie gleichzeitig OtherGroup und Orphan, DataUnavailable und Empty, Duplikat und sicher
    beendbar, Current und Empty, beendet und aktiv oder default/addOnTenant und Kandidat sein. Die Funktion ruft
    Microsoft Graph nicht auf und verändert keine Eingabe.

    .PARAMETER RelationshipState
    Beziehungszustand aus dem Option-[4]-Assessment (Orphan, Empty, OtherGroup, Current, Missing, Stale oder
    DataUnavailable).

    .PARAMETER Relationship
    Rohe Beziehung oder $null bei Template-Items ohne Beziehung.

    .PARAMETER Template
    Verwaltetes Template des Assessments (für Empty) oder $null.

    .PARAMETER RequestState
    Requestzustand aus dem Assessment (None, Pending, DuplicatePending, Unknown oder ähnliche Werte).

    .PARAMETER DuplicateActiveRelationships
    Kennzeichen mehrerer aktiver Beziehungen derselben Template-ID.

    .PARAMETER TemplateEmpty
    Kennzeichen eines nachweislich leeren Templates aus dem Assessment.

    .PARAMETER TemplateInventoryComplete
    Nachweis, dass das vollständige Template-Inventar des Masters gültig gelesen wurde.

    .PARAMETER TemplateInventoryIndex
    HashSet der gültigen Template-IDs des vollständigen Inventars.

    .PARAMETER MasterTenantId
    Tenant-ID von Master001.

    .PARAMETER MemberTenantId
    Konfigurierte und aufgelöste Tenant-ID des Members.

    .PARAMETER MemberIdentityResolved
    Kennzeichnet eine eindeutig aufgelöste konfigurierte Member-Identität.

    .OUTPUTS
    PSCustomObject mit Category, CandidateType, BlockReasonCode, ExcludeReasonCode, ReasonCode, Reason,
    Recommendation, Diagnostics und Facts.

    .NOTES
    Ein fehlender governedTenantCanTerminate-Wert blockiert nicht, wird aber als Diagnose ausgewiesen; Microsoft Graph
    bleibt für das tatsächliche Beendigungsrecht maßgeblich und lehnt einen unzulässigen PATCH ab. Ein gelieferter
    Wert false oder ein fehlerhafter Typ blockiert immer.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RelationshipState,

        [AllowNull()]
        [object] $Relationship = $null,

        [AllowNull()]
        [object] $Template = $null,

        [string] $RequestState = 'None',

        [bool] $DuplicateActiveRelationships = $false,

        [bool] $TemplateEmpty = $false,

        [bool] $TemplateInventoryComplete = $false,

        [AllowNull()]
        [object] $TemplateInventoryIndex = $null,

        [string] $MasterTenantId = '',

        [string] $MemberTenantId = '',

        [bool] $MemberIdentityResolved = $true
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $state = $RelationshipState.Trim()
    $cleanupState = $state -in $script:CleanupCandidateTypes
    $facts = if ($null -ne $Relationship) { Get-GovernanceRelationshipFact -Relationship $Relationship } else { $null }
    $diagnostics = [System.Collections.Generic.List[string]]::new()
    $inventoryProven = $TemplateInventoryComplete -and $null -ne $TemplateInventoryIndex
    $newResult = {
        param(
            [string] $Category,
            [string] $Code,
            [string] $Reason,
            [string] $Recommendation,
            [string] $Type = ''
        )

        [pscustomobject]@{
            Category          = $Category
            CandidateType     = $Type
            BlockReasonCode   = if ($Category -eq 'Blocked') { $Code } else { '' }
            ExcludeReasonCode = if ($Category -eq 'Excluded') { $Code } else { '' }
            ReasonCode        = $Code
            Reason            = $Reason
            Recommendation    = $Recommendation
            Diagnostics       = [string[]] $diagnostics.ToArray()
            Facts             = $facts
        }
    }
    $reviewText = 'Daten prüfen und Option [4] erneut ausführen.'
    $noChangeText = 'Keine Änderung durch Option [6].'

    # 1. Ohne vollständig nachgewiesenes Template-Inventar ist weder Orphan noch Empty sicher bestimmbar.
    if ($cleanupState -and -not $inventoryProven) {
        return & $newResult 'Blocked' 'TemplateInventoryIncomplete' (
            'Das vollständige Template-Inventar des Masters ist nicht nachgewiesen; Orphan und Empty sind nicht sicher bestimmbar.'
        ) 'Option [4] erneut ausführen, sobald das Template-Inventar vollständig gelesen werden kann.'
    }

    # 2. Ungültige, nicht verfügbare oder widersprüchliche Daten.
    if ($state -eq 'DataUnavailable') {
        return & $newResult 'Blocked' 'DataUnavailable' (
            'Beziehungs- oder Template-Daten sind für eine verlässliche Bewertung nicht vollständig verfügbar.'
        ) $reviewText
    }

    if ($null -ne $facts) {
        if (-not $facts.RelationshipIdValid) {
            return & $newResult 'Blocked' 'InvalidRelationshipId' 'Die Beziehung besitzt keine gültige Beziehungs-ID.' $reviewText
        }

        if ($cleanupState) {
            if (-not $facts.TenantIdsValid) {
                return & $newResult 'Blocked' 'InvalidTenantIdentity' (
                    'Governing- oder Governed-Tenant-ID der Beziehung ist ungültig.'
                ) $reviewText
            }

            if (-not $facts.PolicyTemplateIdValid) {
                return & $newResult 'Blocked' 'MissingPolicyTemplateId' (
                    'Der policySnapshot der Beziehung enthält keine gültige Template-ID.'
                ) $reviewText
            }

            if (-not $facts.SnapshotAvailable -or $null -eq $facts.PolicyTemplateVersion) {
                return & $newResult 'Blocked' 'SnapshotUnavailable' (
                    'Der policySnapshot oder seine Version ist nicht lesbar; die Auswirkung der Beendigung ist nicht nachweisbar.'
                ) $reviewText
            }

            if (-not $facts.SnapshotAssignmentsAvailable) {
                return & $newResult 'Blocked' 'SnapshotAssignmentsUnavailable' (
                    "Die Zuweisungen im policySnapshot sind nicht vollständig geliefert (Rollen: $($facts.RoleAssignments.State), " +
                    "Anwendungen: $($facts.ApplicationAssignments.State)); die Auswirkung der Beendigung ist nicht nachweisbar."
                ) $reviewText
            }

            if ($facts.GovernedTenantCanTerminateState -eq 'Malformed') {
                return & $newResult 'Blocked' 'MalformedTerminationPolicy' (
                    'governedTenantCanTerminate besitzt im policySnapshot ein ungültiges Format.'
                ) $reviewText
            }
        }
    }
    elseif ($cleanupState) {
        return & $newResult 'Blocked' 'RelationshipUnavailable' 'Für den Befund liegt keine lesbare Beziehung vor.' $reviewText
    }

    if ($state -eq 'Empty') {
        $emptyEvidence = Get-GovernanceEmptyTemplateEvidence -Template $Template

        if (-not $emptyEvidence.Proven) {
            $diagnostics.Add("EmptyEvidence=$($emptyEvidence.ReasonCode)")

            return & $newResult 'Blocked' 'AssignmentDataUnavailable' (
                "Das Template ist nicht nachweislich leer: $($emptyEvidence.Reason)"
            ) $reviewText
        }
    }

    if ($state -eq 'Orphan' -and $TemplateInventoryIndex.Contains($facts.PolicyTemplateId)) {
        return & $newResult 'Blocked' 'InventoryContradiction' (
            'Die Template-ID ist im vollständigen Master-Inventar enthalten; der Orphan-Befund widerspricht dem Inventar.'
        ) $reviewText
    }

    # 3. Nicht aktive Beziehungen werden nie beendet.
    if ($null -ne $facts -and -not [string]::Equals($facts.Status, 'active', $comparison)) {
        if ([string]::Equals($facts.Status, $script:CleanupTerminatedState, $comparison)) {
            return & $newResult 'NotApplicable' 'RelationshipTerminated' 'Die Beziehung ist bereits beendet.' ''
        }

        if ([string]::Equals($facts.Status, 'terminationRequestedByGoverningTenant', $comparison)) {
            return & $newResult 'Excluded' 'TerminationRequestedByGoverningTenant' (
                'Der Master hat die Beendigung dieser Beziehung bereits angefordert.'
            ) $noChangeText
        }

        return & $newResult 'Blocked' 'UnknownRelationshipStatus' (
            "Der Beziehungsstatus '$($facts.Status)' ist kein bekannter aktiver Zustand."
        ) 'Beziehung im Master prüfen.'
    }

    # 4. Systembeziehungen.
    if ($null -ne $facts) {
        if ([string]::Equals($facts.CreatedType, 'addOnTenant', $comparison)) {
            return & $newResult 'Excluded' 'AddOnTenant' 'Automatisch erzeugte addOnTenant-Beziehung.' $noChangeText
        }

        if ([string]::Equals($facts.PolicyTemplateId, $script:DefaultTemplateId, $comparison)) {
            return & $newResult 'Excluded' 'DefaultRelationship' "Systembeziehung zum Template '$($script:DefaultTemplateId)'." $noChangeText
        }
    }

    # 5. Tenant- oder Konfigurationsabweichung.
    if ($cleanupState) {
        if (-not $MemberIdentityResolved -or $MemberTenantId -notmatch $script:GuidPattern) {
            return & $newResult 'Blocked' 'MemberIdentityUnresolved' (
                'Die konfigurierte Member-Identität ist nicht eindeutig aufgelöst.'
            ) 'Konfiguration prüfen.'
        }

        if (
            -not [string]::Equals($facts.GovernedTenantId, $MemberTenantId, $comparison) -or
            -not [string]::Equals($facts.GoverningTenantId, $MasterTenantId, $comparison)
        ) {
            return & $newResult 'Blocked' 'TenantMismatch' (
                'Governing- oder Governed-Tenant der Beziehung passt nicht zu Master und konfiguriertem Member.'
            ) 'Beziehung im Master prüfen.'
        }
    }

    # 6. Bekannte Templates anderer Gruppen bleiben unverändert.
    if ($state -eq 'OtherGroup') {
        return & $newResult 'Excluded' 'OtherGroup' (
            'Die Beziehung verweist auf ein bekanntes Template einer anderen Tenant-Gruppe.'
        ) $noChangeText
    }

    # 7. Mehrdeutige aktive Beziehungen derselben Template-ID.
    if ($DuplicateActiveRelationships) {
        return & $newResult 'Blocked' 'DuplicateActiveRelationships' (
            'Für dieselbe Template-ID bestehen mehrere aktive Beziehungen.'
        ) 'Doppelte Beziehungen prüfen; Option [6] beendet sie nicht automatisch.'
    }

    $pendingUnsafe = $RequestState -in @('Pending', 'DuplicatePending', 'Unknown')

    # 8. Ein relevanter Request könnte die Template-Beziehung noch verändern.
    if ($cleanupState -and $pendingUnsafe) {
        return & $newResult 'Blocked' 'PendingRequestUnsafe' (
            "Für die Template-ID besteht ein Request im Zustand '$RequestState'; eine Bereinigung wäre nicht sicher."
        ) 'Request klären und Option [6] erneut ausführen.'
    }

    # 9. Nur von Administratoren genehmigte Beziehungen, deren Beendigung nicht ausgeschlossen ist.
    if ($cleanupState) {
        if (-not [string]::Equals($facts.CreatedType, $script:TerminationCreatedType, $comparison)) {
            return & $newResult 'Blocked' 'CreatedTypeNotApprovedByAdmin' (
                "createdType '$($facts.CreatedType)' ist nicht $($script:TerminationCreatedType)."
            ) 'Beziehung im Master prüfen.'
        }

        if ($facts.GovernedTenantCanTerminateState -eq 'False') {
            return & $newResult 'Blocked' 'GovernedTenantCannotTerminate' (
                'Der policySnapshot erlaubt dem Member keine Beendigung (governedTenantCanTerminate ist false).'
            ) 'Beendigung nur durch den Master möglich.'
        }

        if ($facts.GovernedTenantCanTerminateState -eq 'NotDelivered') {
            $diagnostics.Add('GovernedTenantCanTerminate=NotDelivered')
        }
    }

    # 10. und 11. Sicher beendbare Kandidaten.
    if ($state -eq 'Orphan') {
        return & $newResult 'Candidate' 'OrphanCandidate' (
            'Template existiert im vollständigen Master-Inventar nicht mehr'
        ) 'Nach Einzelbestätigung mit Option [6] beenden.' 'Orphan'
    }

    if ($state -eq 'Empty') {
        return & $newResult 'Candidate' 'EmptyCandidate' (
            'Das aktuelle Template enthält nachweislich weder Rollen- noch Anwendungszuweisungen'
        ) 'Nach Einzelbestätigung mit Option [6] beenden.' 'Empty'
    }

    # 12. Kein Bereinigungskandidat.
    $maintenanceText = 'Option [5] Update-GovernanceRelationship verwenden.'

    switch ($state) {
        'Current' {
            return & $newResult 'NotApplicable' 'Current' 'Die Beziehung verwendet die aktuelle Template-Version.' ''
        }
        'Missing' {
            if ($TemplateEmpty) {
                return & $newResult 'NotApplicable' 'EmptyTemplateWithoutRelationship' (
                    'Das leere Template besitzt keine aktive Beziehung; es gibt nichts zu bereinigen.'
                ) ''
            }

            if ($pendingUnsafe) {
                return & $newResult 'Excluded' 'PendingRequest' (
                    "Für das fehlende Template besteht ein Request im Zustand '$RequestState'."
                ) $maintenanceText
            }

            return & $newResult 'Excluded' 'MissingRelationship' 'Für das Template fehlt eine aktive Beziehung.' $maintenanceText
        }
        'Stale' {
            if ($pendingUnsafe) {
                return & $newResult 'Excluded' 'PendingRequest' (
                    "Für die veraltete Beziehung besteht ein Request im Zustand '$RequestState'."
                ) $maintenanceText
            }

            return & $newResult 'Excluded' 'StaleRelationship' (
                'Die aktive Beziehung verwendet eine ältere Template-Version.'
            ) $maintenanceText
        }
    }

    return & $newResult 'Blocked' 'UnknownAssessmentState' "Der Bewertungszustand '$state' ist unbekannt." $reviewText
}

function New-GovernanceRelationshipCleanupItem {
    <#
    .SYNOPSIS
    Erzeugt ein vollständig initialisiertes Bereinigungs-Item der sichtbaren Option [6] im stabilen Ergebnisvertrag.

    .DESCRIPTION
    Diese reine Fabrikfunktion legt je bewerteter Beziehung (oder je Template- bzw. Member-Befund ohne Beziehung) genau
    ein Item mit allen Identitäts-, Eignungs-, Bestätigungs-, PATCH- und Verifikationsfeldern an. Kandidaten erhalten
    ein leeres Outcome, das die Ausführung später durch genau ein Endergebnis aus $script:CleanupItemOutcomes ersetzt.
    Die Funktion ruft Microsoft Graph nicht auf.

    .PARAMETER CleanupRunId
    GUID des Bereinigungslaufs.

    .PARAMETER Member
    Objekt mit MemberName, MemberTenantFqdn und MemberTenantId.

    .PARAMETER Classification
    Ergebnis aus Get-GovernanceRelationshipCleanupClassification oder ein gleich aufgebautes Member-Befundobjekt.

    .PARAMETER RelationshipState
    Ursprünglicher Beziehungszustand aus dem Option-[4]-Assessment.

    .PARAMETER Relationship
    Rohe Beziehung oder $null.

    .PARAMETER Template
    Verwaltetes Template oder $null.

    .PARAMETER TemplateId
    Template-ID des Assessments für Items ohne Beziehung.

    .PARAMETER TemplateDisplayName
    Anzeigetext des Templates.

    .PARAMETER Impact
    Strukturierter Auswirkungs-Snapshot aus Get-GovernanceRelationshipImpact oder $null.

    .PARAMETER InventoryEvidence
    Inventarnachweis für Orphan-Befunde oder $null.

    .PARAMETER AssessmentCapturedAt
    Zeitpunkt des zugrunde liegenden Option-[4]-Assessments.

    .PARAMETER RequestState
    Requestzustand aus dem Assessment.

    .OUTPUTS
    PSCustomObject im Item-Vertrag der Option [6].

    .NOTES
    Die eindeutige Identität eines Items ist die Beziehungs-ID; CleanupItemId korreliert das Item innerhalb des Laufs.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $CleanupRunId,

        [Parameter(Mandatory)]
        [object] $Member,

        [Parameter(Mandatory)]
        [object] $Classification,

        [string] $RelationshipState = '',

        [AllowNull()]
        [object] $Relationship = $null,

        [AllowNull()]
        [object] $Template = $null,

        [string] $TemplateId = '',

        [string] $TemplateDisplayName = '',

        [AllowNull()]
        [object] $Impact = $null,

        [AllowNull()]
        [object] $InventoryEvidence = $null,

        [AllowNull()]
        [object] $AssessmentCapturedAt = $null,

        [string] $RequestState = ''
    )

    $facts = Get-SafeProperty -InputObject $Classification -Name 'Facts'
    $policyTemplateId = if ($null -ne $facts) { [string] $facts.PolicyTemplateId } else { $TemplateId }

    return [pscustomobject]@{
        CleanupRunId                = $CleanupRunId
        CleanupItemId               = [guid]::NewGuid().ToString()
        MemberName                  = Get-SafeProperty -InputObject $Member -Name 'MemberName'
        MemberTenantFqdn            = [string] (Get-SafeProperty -InputObject $Member -Name 'MemberTenantFqdn')
        MemberTenantId              = [string] (Get-SafeProperty -InputObject $Member -Name 'MemberTenantId')
        GoverningTenantId           = if ($null -ne $facts) { [string] $facts.GoverningTenantId } else { '' }
        GovernedTenantId            = if ($null -ne $facts) { [string] $facts.GovernedTenantId } else { '' }
        RelationshipId              = if ($null -ne $facts) { [string] $facts.RelationshipId } else { '' }
        RelationshipState           = $RelationshipState
        Category                    = [string] $Classification.Category
        CandidateType               = [string] $Classification.CandidateType
        PolicyTemplateId            = $policyTemplateId
        PolicyTemplateVersion       = if ($null -ne $facts) { $facts.PolicyTemplateVersion } else { $null }
        TemplateDisplayName         = $TemplateDisplayName
        CreatedType                 = if ($null -ne $facts) { [string] $facts.CreatedType } else { '' }
        GovernedTenantCanTerminate  = if ($null -ne $facts) { $facts.GovernedTenantCanTerminate } else { $null }
        InitialRelationshipStatus   = if ($null -ne $facts) { [string] $facts.Status } else { '' }
        InitialRelationshipSnapshot = Get-SafeProperty -InputObject $Relationship -Name 'policySnapshot'
        RelationshipCreatedDateTime = if ($null -ne $facts) { $facts.CreatedDateTime } else { $null }
        RequestState                = $RequestState
        Impact                      = $Impact
        InventoryEvidence           = $InventoryEvidence
        EligibilityReason           = [string] $Classification.Reason
        EligibilityDiagnostics      = [string[]] @($Classification.Diagnostics)
        BlockReasonCode             = [string] $Classification.BlockReasonCode
        ExcludeReasonCode           = [string] $Classification.ExcludeReasonCode
        Recommendation              = [string] $Classification.Recommendation
        IsCarrier                   = [bool] (Get-SafeProperty -InputObject $Impact -Name 'IsCarrier' -Default $false)
        Outcome                     = ''
        OutcomeReasonCode           = ''
        OutcomeReason               = ''
        ConfirmationDecision        = 'None'
        ConfirmationValue           = ''
        ConfirmationAttempts        = 0
        ConfirmedAt                 = $null
        RevalidatedAt               = $null
        RevalidationStatus          = 'NotPerformed'
        RevalidationReason          = ''
        TerminationRequestStatus    = 'NotSubmitted'
        PatchSubmittedAt            = $null
        PatchClientRequestId        = ''
        PatchRequestId              = ''
        PatchStatusCode             = 0
        PatchError                  = $null
        PatchErrorDetail            = $null
        VerificationStatus          = 'NotPerformed'
        VerificationAttempts        = 0
        FinalRelationshipStatus     = ''
        FinalObservedAt             = $null
        VerificationDiagnostics     = [string[]] @()
        VerificationError           = $null
        AssessmentCapturedAt        = $AssessmentCapturedAt
        StartedAt                   = $null
        CompletedAt                 = $null
        Duration                    = $null
        AuthenticationIdentity      = ''
        Error                       = ''
        Diagnostics                 = [string[]] @($Classification.Diagnostics)
        Relationship                = $Relationship
        RevalidatedRelationship     = $null
        Template                    = $Template
        FinalRelationship           = $null
    }
}

function New-GovernanceRelationshipCleanupPlan {
    <#
    .SYNOPSIS
    Erzeugt aus dem frischen Option-[4]-Assessment den rein lesenden Bereinigungsplan der sichtbaren Option [6].

    .DESCRIPTION
    Diese lokale Planungsfunktion verwendet ausschließlich den normalisierten Assessment-Vertrag
    (Invoke-GovernanceMaintenanceAssessment): AssessmentState, MaintenanceEligible, den Inventarnachweis
    TemplateInventoryComplete und TemplateInventoryIds, die normalisierten Assessments sowie RelationshipInventory für
    Rollenabdeckung. Sie ruft weder Get-ReconciliationPlan noch Microsoft Graph auf und liest keine Konsolenausgabe.
    Je Member entsteht genau ein Planobjekt, je bewerteter Beziehung genau ein Item; Template- oder Member-Befunde ohne
    Beziehung (Missing, Onboarding, Konfiguration) erhalten ein Item ohne Beziehungs-ID. Die Member-Identität stammt aus
    dem Assessment und fällt feldweise auf die geladene Konfiguration zurück. Eine optionale RelationshipId-Liste grenzt
    nur ein: Nicht ausgewählte Kandidaten werden Excluded mit NotSelected.

    .PARAMETER Assessment
    Ergebnisse von Invoke-GovernanceMaintenanceAssessment.

    .PARAMETER ConfiguredMember
    Ausgewählte Member-Metadaten aus Get-GovernanceMaintenanceMemberMetadata mit aufgelöster Tenant-ID.

    .PARAMETER MasterTenantId
    Tenant-ID von Master001.

    .PARAMETER CleanupRunId
    GUID des Bereinigungslaufs.

    .PARAMETER RelationshipId
    Optionale, nur eingrenzende Liste von Beziehungs-IDs.

    .PARAMETER InitiatingAccount
    Konto der Master-Sitzung, das den Lauf gestartet hat.

    .OUTPUTS
    PSCustomObject je ausgewähltem Member im Member-Ergebnisvertrag der Option [6] mit Items und Zählern.

    .NOTES
    Der Plan enthält keine Schreiblogik. Jede spätere Mutation prüft Beziehung und Template unmittelbar vorher erneut
    per exakter ID.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $Assessment = @(),

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $ConfiguredMember,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $CleanupRunId,

        [AllowEmptyCollection()]
        [string[]] $RelationshipId = @(),

        [string] $InitiatingAccount = ''
    )

    $assessmentByTenantId = @{}
    $assessmentByFqdn = @{}

    foreach ($assessmentEntry in @($Assessment | Where-Object { $null -ne $_ })) {
        $assessedTenantId = ([string] (Get-SafeProperty -InputObject $assessmentEntry -Name 'MemberTenantId')).Trim()
        $assessedFqdn = ([string] (Get-SafeProperty -InputObject $assessmentEntry -Name 'MemberTenantFqdn')).Trim()

        if (-not [string]::IsNullOrWhiteSpace($assessedTenantId)) {
            $assessmentByTenantId[$assessedTenantId.ToLowerInvariant()] = $assessmentEntry
        }

        if (-not [string]::IsNullOrWhiteSpace($assessedFqdn)) {
            $assessmentByFqdn[$assessedFqdn.ToLowerInvariant()] = $assessmentEntry
        }
    }

    $selectedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($selectedId in @($RelationshipId)) {
        if (-not [string]::IsNullOrWhiteSpace($selectedId)) {
            $null = $selectedIds.Add($selectedId.Trim())
        }
    }

    $plans = [System.Collections.Generic.List[object]]::new()

    foreach ($configuredEntry in @($ConfiguredMember | Where-Object { $null -ne $_ })) {
        $memberFqdn = ([string] (Get-SafeProperty -InputObject $configuredEntry -Name 'MemberTenantFqdn')).Trim()
        $memberTenantId = ([string] (
                Get-SafeProperty -InputObject $configuredEntry -Name 'MemberTenantId' -Default (
                    Get-SafeProperty -InputObject $configuredEntry -Name 'TenantId'
                )
            )).Trim()
        $memberName = Get-SafeProperty -InputObject $configuredEntry -Name 'MemberName'
        $configurationResolved = [bool] (Get-SafeProperty -InputObject $configuredEntry -Name 'ConfigurationResolved' -Default $true)
        $configurationError = ([string] (Get-SafeProperty -InputObject $configuredEntry -Name 'ConfigurationError')).Trim()
        $memberAssessment = $null

        if ($memberTenantId -and $assessmentByTenantId.ContainsKey($memberTenantId.ToLowerInvariant())) {
            $memberAssessment = $assessmentByTenantId[$memberTenantId.ToLowerInvariant()]
        }
        elseif ($memberFqdn -and $assessmentByFqdn.ContainsKey($memberFqdn.ToLowerInvariant())) {
            $memberAssessment = $assessmentByFqdn[$memberFqdn.ToLowerInvariant()]
        }

        # Die von Option [4] aufgelöste Identität hat Vorrang; leere Felder fallen nur auf die Konfiguration zurück.
        if ($null -ne $memberAssessment) {
            $assessedName = Get-SafeProperty -InputObject $memberAssessment -Name 'MemberName'
            $assessedFqdn = ([string] (Get-SafeProperty -InputObject $memberAssessment -Name 'MemberTenantFqdn')).Trim()
            $assessedTenantId = ([string] (Get-SafeProperty -InputObject $memberAssessment -Name 'MemberTenantId')).Trim()

            if (-not [string]::IsNullOrWhiteSpace([string] $assessedName)) {
                $memberName = $assessedName
            }

            if ($assessedFqdn) {
                $memberFqdn = $assessedFqdn
            }

            if ($assessedTenantId) {
                $memberTenantId = $assessedTenantId
            }
        }

        $memberIdentity = [pscustomobject]@{
            MemberName       = $memberName
            MemberTenantFqdn = $memberFqdn
            MemberTenantId   = $memberTenantId
        }
        $items = [System.Collections.Generic.List[object]]::new()
        $memberDiagnostics = [System.Collections.Generic.List[string]]::new()
        $memberError = ''
        $assessmentState = ''
        $inventoryAvailable = $false
        $inventoryComplete = $false
        $capturedAt = $null
        $newMemberFinding = {
            param(
                [string] $Category,
                [string] $Code,
                [string] $Reason,
                [string] $Recommendation
            )

            [pscustomobject]@{
                Category          = $Category
                CandidateType     = ''
                BlockReasonCode   = if ($Category -eq 'Blocked') { $Code } else { '' }
                ExcludeReasonCode = if ($Category -eq 'Excluded') { $Code } else { '' }
                ReasonCode        = $Code
                Reason            = $Reason
                Recommendation    = $Recommendation
                Diagnostics       = [string[]] @()
                Facts             = $null
            }
        }

        if (-not $configurationResolved -or $configurationError) {
            $reasonText = if ($configurationError) { $configurationError } else { 'Die Konfiguration ist für diesen Member mehrdeutig.' }
            $finding = & $newMemberFinding 'Blocked' 'ConfigurationAmbiguous' $reasonText 'Konfiguration prüfen.'
            $items.Add((New-GovernanceRelationshipCleanupItem -CleanupRunId $CleanupRunId -Member $memberIdentity -Classification $finding))
        }
        elseif ($null -eq $memberAssessment) {
            $finding = & $newMemberFinding 'Blocked' 'AssessmentUnavailable' (
                'Für den Member liegt kein gültiges Option-[4]-Assessment vor.'
            ) 'Option [4] ausführen.'
            $items.Add((New-GovernanceRelationshipCleanupItem -CleanupRunId $CleanupRunId -Member $memberIdentity -Classification $finding))
        }
        else {
            $assessmentState = [string] (Get-SafeProperty -InputObject $memberAssessment -Name 'AssessmentState')
            $inventoryAvailable = [bool] (Get-SafeProperty -InputObject $memberAssessment -Name 'TemplateInventoryAvailable' -Default $false)
            $inventoryComplete = $inventoryAvailable -and [bool] (
                Get-SafeProperty -InputObject $memberAssessment -Name 'TemplateInventoryComplete' -Default $false
            )
            $capturedAt = Get-SafeProperty -InputObject $memberAssessment -Name 'CompletedAt' -Default (
                Get-SafeProperty -InputObject $memberAssessment -Name 'TemplateInventoryCapturedAt'
            )
            $inventoryIssue = [string] (Get-SafeProperty -InputObject $memberAssessment -Name 'TemplateInventoryIssue')

            if ($inventoryIssue) {
                $memberDiagnostics.Add("TemplateInventoryIssue=$inventoryIssue")
            }

            if ($assessmentState -eq 'Failed') {
                $memberError = [string] (Get-SafeProperty -InputObject $memberAssessment -Name 'Error')

                if ([string]::IsNullOrWhiteSpace($memberError)) {
                    $memberError = 'Das Option-[4]-Assessment des Members ist fehlgeschlagen.'
                }
            }
            elseif ($assessmentState -in @('InitialOnboardingRequired', 'PendingOnboarding')) {
                $onboardingCode = if ($assessmentState -eq 'PendingOnboarding') { 'PendingOnboarding' } else { 'OnboardingRequired' }
                $finding = & $newMemberFinding 'Excluded' $onboardingCode (
                    [string] (Get-SafeProperty -InputObject $memberAssessment -Name 'AssessmentReason')
                ) 'Option [1] Invoke-GovernanceTenantOnboarding verwenden.'
                $items.Add((New-GovernanceRelationshipCleanupItem -CleanupRunId $CleanupRunId -Member $memberIdentity -Classification $finding -AssessmentCapturedAt $capturedAt))
            }
            elseif ($assessmentState -ne 'Maintenance' -or -not [bool] (Get-SafeProperty -InputObject $memberAssessment -Name 'MaintenanceEligible' -Default $false)) {
                $finding = & $newMemberFinding 'Blocked' 'AssessmentStateUnknown' (
                    "Der Assessmentzustand '$assessmentState' erlaubt keine Bereinigung."
                ) 'Option [4] ausführen.'
                $items.Add((New-GovernanceRelationshipCleanupItem -CleanupRunId $CleanupRunId -Member $memberIdentity -Classification $finding -AssessmentCapturedAt $capturedAt))
            }
            else {
                $inventoryIndex = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

                foreach ($inventoryId in @(Get-SafeArray -InputObject $memberAssessment -Name 'TemplateInventoryIds')) {
                    $null = $inventoryIndex.Add([string] $inventoryId)
                }

                $relationshipInventory = @(Get-SafeArray -InputObject $memberAssessment -Name 'RelationshipInventory')
                $inventoryEvidenceBase = [ordered]@{
                    TemplateInventoryAvailable   = $inventoryAvailable
                    TemplateInventoryComplete    = $inventoryComplete
                    TemplatesRead                = [int] (Get-SafeProperty -InputObject $memberAssessment -Name 'TemplatesRead' -Default 0)
                    TemplatesWithValidIdentity   = [int] (Get-SafeProperty -InputObject $memberAssessment -Name 'TemplatesWithValidIdentity' -Default 0)
                    TemplatesWithInvalidIdentity = [int] (Get-SafeProperty -InputObject $memberAssessment -Name 'TemplatesWithInvalidIdentity' -Default 0)
                    TemplateInventoryCapturedAt  = Get-SafeProperty -InputObject $memberAssessment -Name 'TemplateInventoryCapturedAt'
                }

                foreach ($assessmentItem in @(Get-SafeArray -InputObject $memberAssessment -Name 'Assessments')) {
                    $assessedState = [string] (Get-SafeProperty -InputObject $assessmentItem -Name 'RelationshipState')
                    $assessedTemplate = Get-SafeProperty -InputObject $assessmentItem -Name 'Template'
                    $assessedTemplateId = [string] (Get-SafeProperty -InputObject $assessmentItem -Name 'TemplateId')
                    $assessedRequestState = [string] (Get-SafeProperty -InputObject $assessmentItem -Name 'RequestState' -Default 'None')
                    $displayName = if ($assessedState -eq 'Orphan') {
                        'Nicht mehr vorhandenes Template'
                    }
                    else {
                        [string] (Get-SafeProperty -InputObject $assessmentItem -Name 'TemplateDisplayName')
                    }
                    $classificationParameters = @{
                        RelationshipState            = $assessedState
                        Template                     = $assessedTemplate
                        RequestState                 = $assessedRequestState
                        DuplicateActiveRelationships = [bool] (
                            Get-SafeProperty -InputObject $assessmentItem -Name 'DuplicateActiveRelationships' -Default $false
                        )
                        TemplateEmpty                = [bool] (Get-SafeProperty -InputObject $assessmentItem -Name 'TemplateEmpty' -Default $false)
                        TemplateInventoryComplete    = $inventoryComplete
                        TemplateInventoryIndex       = $inventoryIndex
                        MasterTenantId               = $MasterTenantId
                        MemberTenantId               = $memberTenantId
                        MemberIdentityResolved       = ($memberTenantId -match $script:GuidPattern) -and -not [string]::IsNullOrWhiteSpace($memberFqdn)
                    }
                    $assessedRelationships = @(Get-SafeArray -InputObject $assessmentItem -Name 'Relationships')

                    if ($assessedRelationships.Count -eq 0) {
                        $classification = Get-GovernanceRelationshipCleanupClassification @classificationParameters
                        $itemParameters = @{
                            CleanupRunId         = $CleanupRunId
                            Member               = $memberIdentity
                            Classification       = $classification
                            RelationshipState    = $assessedState
                            Template             = $assessedTemplate
                            TemplateId           = $assessedTemplateId
                            TemplateDisplayName  = $displayName
                            AssessmentCapturedAt = $capturedAt
                            RequestState         = $assessedRequestState
                        }
                        $items.Add((New-GovernanceRelationshipCleanupItem @itemParameters))
                        continue
                    }

                    foreach ($assessedRelationship in $assessedRelationships) {
                        $classification = Get-GovernanceRelationshipCleanupClassification @classificationParameters -Relationship $assessedRelationship

                        # Die optionale ID-Liste grenzt nur ein; sie macht nie eine andere Beziehung beendbar.
                        if (
                            $classification.Category -eq 'Candidate' -and
                            $selectedIds.Count -gt 0 -and
                            -not $selectedIds.Contains([string] $classification.Facts.RelationshipId)
                        ) {
                            $classification = [pscustomobject]@{
                                Category          = 'Excluded'
                                CandidateType     = ''
                                BlockReasonCode   = ''
                                ExcludeReasonCode = 'NotSelected'
                                ReasonCode        = 'NotSelected'
                                Reason            = (
                                    "Sicherer $($classification.CandidateType)-Kandidat, in diesem Lauf aber nicht über " +
                                    '-RelationshipId ausgewählt.'
                                )
                                Recommendation    = 'Keine Änderung in diesem Lauf.'
                                Diagnostics       = [string[]] @($classification.Diagnostics)
                                Facts             = $classification.Facts
                            }
                        }

                        $impact = $null
                        $inventoryEvidence = $null

                        if ($assessedState -in $script:CleanupCandidateTypes) {
                            $impactParameters = @{
                                Relationship            = $assessedRelationship
                                Member                  = $memberIdentity
                                CandidateType           = [string] $classification.CandidateType
                                TemplateDisplayName     = $displayName
                                OtherActiveRelationship = $relationshipInventory
                                EligibilityReason       = [string] $classification.Reason
                                EligibilityDiagnostics  = @($classification.Diagnostics)
                            }
                            $impact = Get-GovernanceRelationshipImpact @impactParameters
                        }

                        if ($assessedState -eq 'Orphan') {
                            $evidenceValues = [ordered]@{}

                            foreach ($evidenceKey in $inventoryEvidenceBase.Keys) {
                                $evidenceValues[$evidenceKey] = $inventoryEvidenceBase[$evidenceKey]
                            }

                            $evidenceValues['PolicyTemplateId'] = [string] $classification.Facts.PolicyTemplateId
                            $evidenceValues['PolicyTemplateIdInInventory'] = $inventoryIndex.Contains(
                                [string] $classification.Facts.PolicyTemplateId
                            )
                            $inventoryEvidence = [pscustomobject] $evidenceValues
                        }

                        $itemParameters = @{
                            CleanupRunId         = $CleanupRunId
                            Member               = $memberIdentity
                            Classification       = $classification
                            RelationshipState    = $assessedState
                            Relationship         = $assessedRelationship
                            Template             = $assessedTemplate
                            TemplateId           = $assessedTemplateId
                            TemplateDisplayName  = $displayName
                            Impact               = $impact
                            InventoryEvidence    = $inventoryEvidence
                            AssessmentCapturedAt = $capturedAt
                            RequestState         = $assessedRequestState
                        }
                        $items.Add((New-GovernanceRelationshipCleanupItem @itemParameters))
                    }
                }
            }
        }

        $memberPlan = [pscustomobject]@{
            CleanupRunId                   = $CleanupRunId
            AssessmentCapturedAt           = $capturedAt
            InitiatingAccount              = $InitiatingAccount
            MemberName                     = $memberName
            MemberTenantFqdn               = $memberFqdn
            MemberTenantId                 = $memberTenantId
            Status                         = 'Planned'
            AssessmentState                = $assessmentState
            TemplateInventoryAvailable     = $inventoryAvailable
            TemplateInventoryComplete      = $inventoryComplete
            PlanConsistent                 = $null
            CandidatesFound                = 0
            OrphanCandidates               = 0
            EmptyCandidates                = 0
            CandidatesConfirmed            = 0
            CandidatesDeclined             = 0
            CandidatesTerminated           = 0
            CandidatesVerified             = 0
            CandidatesFailed               = 0
            CandidatesBlocked              = 0
            CandidatesSkippedStateChanged  = 0
            CandidatesAcceptedUnverified   = 0
            CandidatesOutcomeUnknown       = 0
            CandidatesWhatIf               = 0
            CandidatesNotAttempted         = 0
            CandidatesConfirmationRequired = 0
            ExcludedItems                  = 0
            BlockedItems                   = 0
            NotApplicableItems             = 0
            DataUnavailableItems           = 0
            CleanupRelevant                = $false
            StartedAt                      = [DateTime]::UtcNow
            CompletedAt                    = $null
            Duration                       = $null
            AuthenticationIdentity         = ''
            Error                          = $memberError
            Diagnostics                    = [string[]] $memberDiagnostics.ToArray()
            Items                          = [object[]] $items.ToArray()
            Member                         = $memberFqdn
            Terminated                     = 0
            Failed                         = [object[]] @()
            Skipped                        = 0
            Declined                       = 0
            Message                        = ''
            LegacyStatus                   = ''
        }
        $null = Complete-GovernanceRelationshipCleanupMember -MemberResult $memberPlan
        $plans.Add($memberPlan)
    }

    return $plans.ToArray()
}

function Complete-GovernanceRelationshipCleanupMember {
    <#
    .SYNOPSIS
    Berechnet Zähler, Status und historische Felder eines Member-Ergebnisses der Option [6] aus seinen Items.

    .DESCRIPTION
    Diese lokale Abschlussfunktion leitet sämtliche Kandidaten- und Elementzähler ausschließlich aus der Items-Sammlung
    ab, damit Planansicht, Konsistenzprüfung, Ergebnis und Abschlussblock dieselbe Quelle verwenden. Mit -Final erhält
    jeder noch unverarbeitete Kandidat das Endergebnis NotAttempted, sodass jeder Kandidat genau ein Endergebnis
    besitzt. Der Status folgt der dokumentierten Rangfolge (Failed, Clean/Blocked ohne Kandidaten, WhatIf,
    ConfirmationRequired, Terminated, PartiallyTerminated, Failed, Stopped, Declined, Blocked). Die historischen Felder
    Member, Terminated, Failed, Skipped, Declined, Message und LegacyStatus bleiben additiv erhalten. Kein Graph-Aufruf.

    .PARAMETER MemberResult
    Member-Plan- beziehungsweise Ergebnisobjekt aus New-GovernanceRelationshipCleanupPlan.

    .PARAMETER Final
    Schließt den Member ab: offene Kandidaten werden NotAttempted, CompletedAt und Duration werden gesetzt.

    .OUTPUTS
    Das aktualisierte Member-Ergebnisobjekt.

    .NOTES
    Terminated (historisch) zählt ausschließlich verifizierte Beendigungen; CandidatesTerminated umfasst zusätzlich
    angenommene, aber nicht verifizierte PATCH-Ergebnisse. Die Status Terminated und PartiallyTerminated eines Members
    beruhen ausschließlich auf verifizierten Beendigungen; ein Member, dessen PATCH-Ergebnisse nur unverifiziert,
    unbekannt oder fehlgeschlagen sind, erhält Failed.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MemberResult,

        [switch] $Final
    )

    $resultItems = @(Get-SafeArray -InputObject $MemberResult -Name 'Items')
    $candidates = @($resultItems | Where-Object { [string] $_.Category -eq 'Candidate' })

    if ($Final) {
        foreach ($openCandidate in @($candidates | Where-Object { [string]::IsNullOrWhiteSpace([string] $_.Outcome) })) {
            $outcomeParameters = @{
                Item       = $openCandidate
                Outcome    = 'NotAttempted'
                ReasonCode = 'NotProcessed'
                Reason     = 'Der Kandidat wurde in diesem Lauf nicht verarbeitet; es wurde nichts beendet.'
            }
            Set-GovernanceRelationshipCleanupItemOutcome @outcomeParameters
        }

        $MemberResult.CompletedAt = [DateTime]::UtcNow

        if ($null -ne $MemberResult.StartedAt) {
            $MemberResult.Duration = $MemberResult.CompletedAt - $MemberResult.StartedAt
        }
    }

    $countOutcome = {
        param([string[]] $Outcome)

        @($candidates | Where-Object { [string] $_.Outcome -in $Outcome }).Count
    }
    $dataCodes = @(
        'DataUnavailable'
        'AssignmentDataUnavailable'
        'SnapshotUnavailable'
        'SnapshotAssignmentsUnavailable'
        'TemplateInventoryIncomplete'
        'MalformedTerminationPolicy'
        'RelationshipUnavailable'
    )
    $blockedItems = @($resultItems | Where-Object { [string] $_.Category -eq 'Blocked' })
    $excludedItems = @($resultItems | Where-Object { [string] $_.Category -eq 'Excluded' })
    $relevantExcluded = @(
        $excludedItems | Where-Object { [string] $_.ExcludeReasonCode -in $script:CleanupRelevantExcludeReasonCodes }
    )
    $verified = & $countOutcome @('TerminatedVerified')
    $acceptedUnverified = & $countOutcome @('TerminationAcceptedUnverified')
    $outcomeUnknown = & $countOutcome @('TerminationOutcomeUnknown')
    $terminationFailed = & $countOutcome @('TerminationFailed')
    $declined = & $countOutcome @('SkippedByOperator')
    $stateChanged = & $countOutcome @('SkippedStateChanged')
    $blockedCandidates = & $countOutcome @('Blocked')
    $notAttempted = & $countOutcome @('NotAttempted')
    $whatIf = & $countOutcome @('WhatIf')
    $confirmationRequired = & $countOutcome @('ConfirmationRequired')
    $pending = @($candidates | Where-Object { [string]::IsNullOrWhiteSpace([string] $_.Outcome) }).Count
    $terminated = $verified + $acceptedUnverified
    $stopped = @(
        $candidates |
            Where-Object {
                [string] $_.Outcome -eq 'NotAttempted' -and
                [string] $_.OutcomeReasonCode -in @('StoppedByOperator', 'PlanAborted')
            }
    ).Count

    $MemberResult.CandidatesFound = $candidates.Count
    $MemberResult.OrphanCandidates = @($candidates | Where-Object { [string] $_.CandidateType -eq 'Orphan' }).Count
    $MemberResult.EmptyCandidates = @($candidates | Where-Object { [string] $_.CandidateType -eq 'Empty' }).Count
    $MemberResult.CandidatesConfirmed = @($candidates | Where-Object { [string] $_.ConfirmationDecision -eq 'Confirmed' }).Count
    $MemberResult.CandidatesDeclined = $declined
    $MemberResult.CandidatesTerminated = $terminated
    $MemberResult.CandidatesVerified = $verified
    $MemberResult.CandidatesFailed = $terminationFailed
    $MemberResult.CandidatesBlocked = $blockedCandidates
    $MemberResult.CandidatesSkippedStateChanged = $stateChanged
    $MemberResult.CandidatesAcceptedUnverified = $acceptedUnverified
    $MemberResult.CandidatesOutcomeUnknown = $outcomeUnknown
    $MemberResult.CandidatesWhatIf = $whatIf
    $MemberResult.CandidatesNotAttempted = $notAttempted
    $MemberResult.CandidatesConfirmationRequired = $confirmationRequired
    $MemberResult.ExcludedItems = $excludedItems.Count
    $MemberResult.BlockedItems = $blockedItems.Count
    $MemberResult.NotApplicableItems = @($resultItems | Where-Object { [string] $_.Category -eq 'NotApplicable' }).Count
    $MemberResult.DataUnavailableItems = @($blockedItems | Where-Object { [string] $_.BlockReasonCode -in $dataCodes }).Count
    $MemberResult.CleanupRelevant = ($candidates.Count + $blockedItems.Count + $relevantExcluded.Count) -gt 0

    $memberError = [string] $MemberResult.Error
    $status = if (-not [string]::IsNullOrWhiteSpace($memberError)) {
        'Failed'
    }
    elseif ($candidates.Count -eq 0) {
        if ($blockedItems.Count -gt 0) { 'Blocked' } else { 'Clean' }
    }
    elseif ($pending -gt 0) {
        'Planned'
    }
    elseif ($whatIf -eq $candidates.Count) {
        'WhatIf'
    }
    elseif ($confirmationRequired -eq $candidates.Count) {
        'ConfirmationRequired'
    }
    elseif ($verified -eq $candidates.Count) {
        'Terminated'
    }
    elseif ($verified -gt 0) {
        'PartiallyTerminated'
    }
    elseif (($terminationFailed + $outcomeUnknown + $acceptedUnverified) -gt 0) {
        'Failed'
    }
    elseif ($stopped -gt 0) {
        'Stopped'
    }
    elseif ($declined -gt 0) {
        'Declined'
    }
    else {
        'Blocked'
    }

    $MemberResult.Status = $status
    $MemberResult.Member = [string] $MemberResult.MemberTenantFqdn
    $MemberResult.Terminated = $verified
    $MemberResult.Failed = [object[]] @(
        $candidates |
            Where-Object {
                [string] $_.Outcome -in @('TerminationFailed', 'TerminationOutcomeUnknown', 'TerminationAcceptedUnverified')
            } |
            ForEach-Object { [pscustomobject]@{ Candidate = $_; Reason = [string] $_.OutcomeReason } }
    )
    $MemberResult.Skipped = $stateChanged + $blockedCandidates + $notAttempted
    $MemberResult.Declined = $declined
    $MemberResult.LegacyStatus = switch ($status) {
        'Failed' { 'Failed' }
        'Planned' { 'Planned' }
        'WhatIf' { 'Planned' }
        'ConfirmationRequired' { 'Planned' }
        default { 'Ready' }
    }
    $MemberResult.Message = if ($status -eq 'Failed' -and -not [string]::IsNullOrWhiteSpace($memberError)) {
        $memberError
    }
    elseif ($candidates.Count -eq 0) {
        'Es wurden keine sicher beendbaren verwaisten oder leeren Beziehungen gefunden.'
    }
    else {
        (
            "Bereinigung: Kandidaten $($candidates.Count), verifiziert $verified, unverifiziert " +
            "$($acceptedUnverified + $outcomeUnknown), abgelehnt $declined, Status geändert $stateChanged, " +
            "blockiert $blockedCandidates, fehlgeschlagen $terminationFailed, nicht versucht $notAttempted."
        )
    }

    return $MemberResult
}

function Set-GovernanceRelationshipCleanupItemOutcome {
    <#
    .SYNOPSIS
    Setzt das eine Endergebnis eines Bereinigungskandidaten samt Grund, Zeitstempel und Dauer.

    .DESCRIPTION
    Diese lokale Hilfsfunktion der Option [6] ist die einzige Stelle, an der Ausführung, Abbruch und Moduswahl
    (WhatIf, ConfirmationRequired) das Outcome eines Items festlegen. Sie überschreibt kein bereits gesetztes
    Endergebnis, damit jeder Kandidat genau ein Ergebnis besitzt. Für Blocked wird zusätzlich BlockReasonCode gesetzt.
    Die Funktion ruft Microsoft Graph nicht auf.

    .PARAMETER Item
    Das Bereinigungs-Item.

    .PARAMETER Outcome
    Ein Wert aus $script:CleanupItemOutcomes.

    .PARAMETER ReasonCode
    Stabiler Grundcode des Ergebnisses.

    .PARAMETER Reason
    Sichere deutsche Begründung.

    .OUTPUTS
    Kein Rückgabewert.

    .NOTES
    Ein zweiter Aufruf für dasselbe Item wird ignoriert und als Diagnose vermerkt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [ValidateSet(
            'TerminatedVerified',
            'TerminationAcceptedUnverified',
            'TerminationOutcomeUnknown',
            'TerminationFailed',
            'SkippedByOperator',
            'SkippedStateChanged',
            'Blocked',
            'WhatIf',
            'NotAttempted',
            'ConfirmationRequired'
        )]
        [string] $Outcome,

        [string] $ReasonCode = '',

        [string] $Reason = ''
    )

    if (-not [string]::IsNullOrWhiteSpace([string] $Item.Outcome)) {
        $Item.Diagnostics = [string[]] (@($Item.Diagnostics) + @("OutcomeAlreadySet=$($Item.Outcome); Ignored=$Outcome"))
        return
    }

    $Item.Outcome = $Outcome
    $Item.OutcomeReasonCode = $ReasonCode
    $Item.OutcomeReason = $Reason

    if ($Outcome -eq 'Blocked' -and $ReasonCode) {
        $Item.BlockReasonCode = $ReasonCode
    }

    $Item.CompletedAt = [DateTime]::UtcNow

    if ($null -eq $Item.StartedAt) {
        $Item.StartedAt = $Item.CompletedAt
    }

    $Item.Duration = $Item.CompletedAt - $Item.StartedAt
}

function Get-GovernanceRelationshipCleanupPlanOverview {
    <#
    .SYNOPSIS
    Aggregiert Bereinigungspläne zu Gesamtzählern und Member-Zeilen aus derselben Items-Sammlung.

    .DESCRIPTION
    Diese reine Aggregationsfunktion der Option [6] liefert die Kopfzähler des BEREINIGUNGSPLANS, die Member-Zeilen für
    die Auswahl "MEMBER MIT BEREINIGUNGSBEFUND AUSWÄHLEN" und die Grundlage der Konsistenzprüfung. Gezählt werden
    ausschließlich Items nach Kategorie; Member-Zähler werden nicht übernommen. Kein Graph-Aufruf.

    .PARAMETER MemberPlan
    Ergebnisse aus New-GovernanceRelationshipCleanupPlan.

    .OUTPUTS
    PSCustomObject mit SelectedMembers, MembersWithCandidates, CandidatesTotal, Orphan, Empty, BlockedItems,
    ExcludedItems, NotApplicableItems, DataUnavailableItems, FailedMembers und MemberRows.

    .NOTES
    CleanupRelevant kennzeichnet Member mit Kandidat, blockiertem Element oder bereinigungsrelevantem Ausschluss.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $MemberPlan = @()
    )

    $rows = [System.Collections.Generic.List[object]]::new()
    $totals = [ordered]@{
        SelectedMembers       = 0
        MembersWithCandidates = 0
        CandidatesTotal       = 0
        Orphan                = 0
        Empty                 = 0
        BlockedItems          = 0
        ExcludedItems         = 0
        NotApplicableItems    = 0
        DataUnavailableItems  = 0
        FailedMembers         = 0
    }

    foreach ($planEntry in @($MemberPlan | Where-Object { $null -ne $_ })) {
        $planItems = @(Get-SafeArray -InputObject $planEntry -Name 'Items')
        $candidates = @($planItems | Where-Object { [string] $_.Category -eq 'Candidate' })
        $orphanCount = @($candidates | Where-Object { [string] $_.CandidateType -eq 'Orphan' }).Count
        $emptyCount = @($candidates | Where-Object { [string] $_.CandidateType -eq 'Empty' }).Count
        $blocked = @($planItems | Where-Object { [string] $_.Category -eq 'Blocked' })
        $excluded = @($planItems | Where-Object { [string] $_.Category -eq 'Excluded' })
        $relevantExcluded = @(
            $excluded | Where-Object { [string] $_.ExcludeReasonCode -in $script:CleanupRelevantExcludeReasonCodes }
        )
        $memberFailed = -not [string]::IsNullOrWhiteSpace([string] (Get-SafeProperty -InputObject $planEntry -Name 'Error'))
        $totals.SelectedMembers++
        $totals.CandidatesTotal += $candidates.Count
        $totals.Orphan += $orphanCount
        $totals.Empty += $emptyCount
        $totals.BlockedItems += $blocked.Count
        $totals.ExcludedItems += $excluded.Count
        $totals.NotApplicableItems += @($planItems | Where-Object { [string] $_.Category -eq 'NotApplicable' }).Count
        $totals.DataUnavailableItems += [int] (Get-SafeProperty -InputObject $planEntry -Name 'DataUnavailableItems' -Default 0)

        if ($candidates.Count -gt 0) {
            $totals.MembersWithCandidates++
        }

        if ($memberFailed) {
            $totals.FailedMembers++
        }

        $rows.Add([pscustomobject]@{
                MemberName       = Get-SafeProperty -InputObject $planEntry -Name 'MemberName'
                MemberTenantFqdn = [string] (Get-SafeProperty -InputObject $planEntry -Name 'MemberTenantFqdn')
                MemberTenantId   = [string] (Get-SafeProperty -InputObject $planEntry -Name 'MemberTenantId')
                Status           = [string] (Get-SafeProperty -InputObject $planEntry -Name 'Status')
                Error            = [string] (Get-SafeProperty -InputObject $planEntry -Name 'Error')
                Orphan           = $orphanCount
                Empty            = $emptyCount
                CandidateCount   = $candidates.Count
                BlockedCount     = $blocked.Count
                ExcludedCount    = $excluded.Count
                Candidates       = [object[]] $candidates
                Blocked          = [object[]] $blocked
                Excluded         = [object[]] $excluded
                CleanupRelevant  = ($candidates.Count + $blocked.Count + $relevantExcluded.Count) -gt 0
                Failed           = $memberFailed
                Plan             = $planEntry
            })
    }

    $totals['MemberRows'] = [object[]] $rows.ToArray()

    return [pscustomobject] $totals
}

function Test-GovernanceRelationshipCleanupPlanConsistency {
    <#
    .SYNOPSIS
    Prüft vor jeder Planfreigabe die internen Invarianten des Bereinigungsplans der Option [6].

    .DESCRIPTION
    Diese lokale Sicherheitsprüfung vergleicht Member-Zähler mit den aus Items berechneten Gesamtzählern, verlangt
    eindeutige CleanupItemIds, gültige Beziehungs-IDs, zur übergeordneten Member-Identität passende Kandidaten, einen
    lesbaren Auswirkungs-Snapshot je Kandidat, einen vollständigen Inventarnachweis je Orphan, nachweislich gelieferte
    leere Zuweisungen je Empty und schließt aus, dass dieselbe Beziehung in mehreren Items oder Kategorien erscheint.
    Optional werden die tatsächlich angezeigten Zähler gegen den Plan geprüft. Diagnosen enthalten nur sichere IDs und
    Feldnamen. Die Funktion ruft Microsoft Graph nicht auf.

    .PARAMETER MemberPlan
    Ergebnisse aus New-GovernanceRelationshipCleanupPlan.

    .PARAMETER RenderedCount
    Optionale Zähler aus Write-GovernanceRelationshipCleanupPlan (Candidates, Orphan, Empty, Blocked, Excluded).

    .OUTPUTS
    PSCustomObject mit Consistent (bool), Diagnostics (string[]) und Overview.

    .NOTES
    Ein negatives Ergebnis unterdrückt [F], jede Member-Anmeldung und jeden PATCH.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $MemberPlan = @(),

        [AllowNull()]
        [object] $RenderedCount = $null
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $overview = Get-GovernanceRelationshipCleanupPlanOverview -MemberPlan $MemberPlan
    $issues = [System.Collections.Generic.List[string]]::new()
    $memberSums = [ordered]@{ CandidatesTotal = 0; Orphan = 0; Empty = 0; BlockedItems = 0; ExcludedItems = 0 }
    $itemIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $relationshipOwners = @{}

    foreach ($planEntry in @($MemberPlan | Where-Object { $null -ne $_ })) {
        $memberSums.CandidatesTotal += [int] (Get-SafeProperty -InputObject $planEntry -Name 'CandidatesFound' -Default 0)
        $memberSums.Orphan += [int] (Get-SafeProperty -InputObject $planEntry -Name 'OrphanCandidates' -Default 0)
        $memberSums.Empty += [int] (Get-SafeProperty -InputObject $planEntry -Name 'EmptyCandidates' -Default 0)
        $memberSums.BlockedItems += [int] (Get-SafeProperty -InputObject $planEntry -Name 'BlockedItems' -Default 0)
        $memberSums.ExcludedItems += [int] (Get-SafeProperty -InputObject $planEntry -Name 'ExcludedItems' -Default 0)
        $parentTenantId = [string] (Get-SafeProperty -InputObject $planEntry -Name 'MemberTenantId')
        $parentFqdn = [string] (Get-SafeProperty -InputObject $planEntry -Name 'MemberTenantFqdn')

        foreach ($planItem in @(Get-SafeArray -InputObject $planEntry -Name 'Items')) {
            $itemId = [string] (Get-SafeProperty -InputObject $planItem -Name 'CleanupItemId')
            $category = [string] (Get-SafeProperty -InputObject $planItem -Name 'Category')
            $relationshipKey = ([string] (Get-SafeProperty -InputObject $planItem -Name 'RelationshipId')).Trim()

            if ([string]::IsNullOrWhiteSpace($itemId) -or -not $itemIds.Add($itemId)) {
                $issues.Add("CleanupItemId leer oder doppelt: '$itemId'.")
            }

            if ($category -notin $script:CleanupCategories) {
                $issues.Add("Unbekannte Category '$category' für CleanupItemId $itemId.")
            }

            if ($relationshipKey) {
                if ($relationshipOwners.ContainsKey($relationshipKey.ToLowerInvariant())) {
                    $issues.Add("RelationshipId $relationshipKey erscheint in mehreren Items oder Kategorien.")
                }
                else {
                    $relationshipOwners[$relationshipKey.ToLowerInvariant()] = $category
                }
            }

            if ($category -ne 'Candidate') {
                continue
            }

            $candidateType = [string] (Get-SafeProperty -InputObject $planItem -Name 'CandidateType')

            if ($candidateType -notin $script:CleanupCandidateTypes) {
                $issues.Add("CandidateType '$candidateType' ist ungültig für CleanupItemId $itemId.")
            }

            if ($relationshipKey -notmatch $script:SafeIdPattern -or $relationshipKey.Length -lt 8) {
                $issues.Add("RelationshipId ungültig für CleanupItemId $itemId.")
            }

            if (
                -not [string]::Equals([string] $planItem.MemberTenantId, $parentTenantId, $comparison) -or
                -not [string]::Equals([string] $planItem.MemberTenantFqdn, $parentFqdn, $comparison) -or
                -not [string]::Equals([string] $planItem.GovernedTenantId, $parentTenantId, $comparison)
            ) {
                $issues.Add("MemberTenantId oder GovernedTenantId von RelationshipId $relationshipKey passt nicht zum Member.")
            }

            $impact = Get-SafeProperty -InputObject $planItem -Name 'Impact'

            if ($null -eq $impact -or -not [bool] (Get-SafeProperty -InputObject $impact -Name 'SnapshotReadable' -Default $false)) {
                $issues.Add("Impact nicht lesbar für RelationshipId $relationshipKey.")
            }

            if ($candidateType -eq 'Orphan') {
                $evidence = Get-SafeProperty -InputObject $planItem -Name 'InventoryEvidence'

                if (
                    $null -eq $evidence -or
                    -not [bool] (Get-SafeProperty -InputObject $evidence -Name 'TemplateInventoryComplete' -Default $false) -or
                    [bool] (Get-SafeProperty -InputObject $evidence -Name 'PolicyTemplateIdInInventory' -Default $true)
                ) {
                    $issues.Add("TemplateInventoryComplete fehlt für Orphan-RelationshipId $relationshipKey.")
                }
            }

            if ($candidateType -eq 'Empty' -and -not (Get-GovernanceEmptyTemplateEvidence -Template $planItem.Template).Proven) {
                $issues.Add("Zuweisungsverfügbarkeit nicht nachgewiesen für Empty-RelationshipId $relationshipKey.")
            }
        }
    }

    foreach ($pair in @(
            , @('CandidatesTotal', 'CandidatesTotal')
            , @('Orphan', 'Orphan')
            , @('Empty', 'Empty')
            , @('BlockedItems', 'BlockedItems')
            , @('ExcludedItems', 'ExcludedItems')
        )) {
        $memberValue = [int] $memberSums[$pair[0]]
        $itemValue = [int] $overview.($pair[1])

        if ($memberValue -ne $itemValue) {
            $issues.Add("$($pair[0]): Member-Zähler $memberValue, Items $itemValue.")
        }
    }

    if ($null -ne $RenderedCount) {
        foreach ($pair in @(
                , @('Candidates', 'CandidatesTotal')
                , @('Orphan', 'Orphan')
                , @('Empty', 'Empty')
                , @('Blocked', 'BlockedItems')
                , @('Excluded', 'ExcludedItems')
            )) {
            $renderedValue = [int] (Get-SafeProperty -InputObject $RenderedCount -Name $pair[0] -Default -1)
            $planValue = [int] $overview.($pair[1])

            if ($renderedValue -ne $planValue) {
                $issues.Add("Angezeigte Elemente $($pair[0]) $renderedValue, Plan $planValue.")
            }
        }
    }

    return [pscustomobject]@{
        Consistent  = $issues.Count -eq 0
        Diagnostics = [string[]] $issues.ToArray()
        Overview    = $overview
    }
}

# ---------------------------------------------------------------------------
# Sichtbare Option [6]: Assessment, exakte ID-Prüfung, Beendigung, strenge Verifikation und Orchestrierung
# ---------------------------------------------------------------------------

function Get-GovernanceRelationshipCleanupAssessment {
    <#
    .SYNOPSIS
    Lädt die Member-Konfiguration einmal und liefert das frische Option-[4]-Assessment für die Bereinigung.

    .DESCRIPTION
    Diese Master-only-Funktion der sichtbaren Option [6] liest governanceRelationships.json über
    Get-GovernanceMaintenanceMemberMetadata (mehrdeutige Gruppen oder Tenant-IDs werden nicht geraten), wählt alle oder
    genau einen konfigurierten Member, löst fehlende Tenant-IDs einmal auf und ruft danach genau einmal
    Invoke-GovernanceMaintenanceAssessment auf. Ein bereits in diesem Lauf vom Toolkit-Handler gelesenes Assessment kann
    als PrefetchedAssessment übergeben werden; dann erfolgt keine zweite Bewertung. Die Funktion sendet keine
    Schreibanforderung und meldet keinen Member an.

    .PARAMETER MasterSession
    Aktive Master001-Sitzung.

    .PARAMETER GoverningTenantFqdn
    Primärer FQDN des Masters.

    .PARAMETER ConfigurationPath
    Pfad oder Verzeichnis der governanceRelationships.json.

    .PARAMETER GovernedTenantFqdn
    Optional genau ein konfigurierter Member-FQDN; leer bedeutet alle konfigurierten Member.

    .PARAMETER PrefetchedAssessment
    Optional bereits in diesem Lauf erzeugte Ergebnisse von Invoke-GovernanceMaintenanceAssessment.

    .OUTPUTS
    PSCustomObject mit ConfiguredMember (aufgelöste Auswahl inklusive nicht aufgelöster Einträge), Assessment und
    CapturedAt.

    .NOTES
    Ein gemeinsamer Template- oder Beziehungslesefehler bricht vor jeder Planfreigabe und jeder Mutation ab.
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
        [object[]] $PrefetchedAssessment = @()
    )

    Assert-SessionKind -Kind Master -Operation 'Get-GovernanceRelationshipCleanupAssessment'

    $metadataParameters = @{
        ConfigurationPath   = $ConfigurationPath
        GoverningTenantFqdn = $GoverningTenantFqdn
    }
    $configured = @(Get-GovernanceMaintenanceMemberMetadata @metadataParameters)
    $requested = @(
        $GovernedTenantFqdn |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            ForEach-Object { $_.Trim() } |
            Select-Object -Unique
    )

    if ($requested.Count -gt 1) {
        throw 'Die Bereinigung unterstützt höchstens einen ausgewählten Member-FQDN.'
    }

    $selected = [System.Collections.Generic.List[object]]::new()

    if ($requested.Count -eq 0) {
        foreach ($configuredEntry in $configured) {
            $selected.Add($configuredEntry)
        }
    }
    else {
        $configuredMatches = @(
            $configured |
                Where-Object {
                    [string]::Equals(
                        [string] $_.MemberTenantFqdn,
                        [string] $requested[0],
                        [System.StringComparison]::OrdinalIgnoreCase
                    )
                }
        )

        if ($configuredMatches.Count -ne 1) {
            throw "Der Member '$($requested[0])' steht nicht eindeutig in der geladenen Konfiguration."
        }

        $selected.Add($configuredMatches[0])
    }

    if ($selected.Count -eq 0) {
        throw 'Es ist kein konfigurierter Member für die Bereinigung ausgewählt.'
    }

    $prefetchedSupplied = $PSBoundParameters.ContainsKey('PrefetchedAssessment')
    $prefetchedByFqdn = @{}

    foreach ($prefetchedEntry in @($PrefetchedAssessment | Where-Object { $null -ne $_ })) {
        $prefetchedFqdn = ([string] (Get-SafeProperty -InputObject $prefetchedEntry -Name 'MemberTenantFqdn')).Trim()

        if ($prefetchedFqdn) {
            $prefetchedByFqdn[$prefetchedFqdn.ToLowerInvariant()] = $prefetchedEntry
        }
    }

    $resolvedSelected = [System.Collections.Generic.List[object]]::new()
    $assessmentMembers = [System.Collections.Generic.List[object]]::new()
    $selectedFqdns = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($selectedEntry in $selected) {
        $memberCopy = $selectedEntry.PSObject.Copy()
        $memberFqdn = [string] $memberCopy.MemberTenantFqdn
        $tenantId = [string] $memberCopy.MemberTenantId
        $fqdnKey = $memberFqdn.ToLowerInvariant()
        $null = $selectedFqdns.Add($memberFqdn)

        if ($prefetchedSupplied -and $prefetchedByFqdn.ContainsKey($fqdnKey)) {
            if ([string]::IsNullOrWhiteSpace($tenantId)) {
                $tenantId = [string] (Get-SafeProperty -InputObject $prefetchedByFqdn[$fqdnKey] -Name 'MemberTenantId')
            }
        }
        elseif ([bool] $memberCopy.ConfigurationResolved -and [string]::IsNullOrWhiteSpace($tenantId)) {
            try {
                $tenantId = [string] (Resolve-GovernanceTenantId -Tenant $memberFqdn)
            }
            catch {
                Register-GovernanceOperationError -ErrorRecord $_ -Tenant $memberFqdn
                $memberCopy.ConfigurationResolved = $false
                $memberCopy.ConfigurationError = (
                    'Die Tenant-ID konnte nicht aufgelöst werden: ' + (Protect-SensitiveText -Value $_.Exception.Message)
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

    if ($prefetchedSupplied) {
        $assessmentResults = @(
            $PrefetchedAssessment |
                Where-Object {
                    $null -ne $_ -and
                    $selectedFqdns.Contains([string] (Get-SafeProperty -InputObject $_ -Name 'MemberTenantFqdn'))
                }
        )
    }
    elseif ($assessmentMembers.Count -gt 0) {
        $assessmentParameters = @{
            MasterSession       = $MasterSession
            GoverningTenantFqdn = $GoverningTenantFqdn
            ConfigurationPath   = $ConfigurationPath
            GovernedTenantFqdn  = @($assessmentMembers | ForEach-Object { [string] $_.MemberTenantFqdn })
            PrefetchedMember    = $assessmentMembers.ToArray()
        }
        $assessmentResults = @(Invoke-GovernanceMaintenanceAssessment @assessmentParameters)
    }

    return [pscustomobject]@{
        ConfiguredMember = [object[]] $resolvedSelected.ToArray()
        Assessment       = [object[]] $assessmentResults
        CapturedAt       = [DateTime]::UtcNow
    }
}

function Get-GovernanceRelationshipById {
    <#
    .SYNOPSIS
    Liest genau eine Governance-Beziehung per exakter ID im Master und unterscheidet Gefunden, 404 und Lesefehler.

    .DESCRIPTION
    Diese rein lesende Abfragefunktion der sichtbaren Option [6] ruft in der aktiven Master001-Sitzung
    GET /v1.0/directory/tenantGovernance/governanceRelationships/{id} auf. HTTP 404 wird als NotFound gemeldet, jeder
    andere Fehler oder eine Antwort ohne lesbare Beziehungs-ID als Failed. Ein NotFound ist nie ein Nachweis einer
    Beendigung. Die Funktion verändert keinen Tenant-Zustand und wiederholt keinen Aufruf über die zentrale
    Transportlogik hinaus.

    .PARAMETER RelationshipId
    Exakte Beziehungs-ID.

    .OUTPUTS
    PSCustomObject mit Outcome (Found, NotFound oder Failed), Relationship, StatusCode, ErrorRecord und Message.

    .NOTES
    Erfordert TenantGovernance-Relationship.Read.All in der Master-Sitzung.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RelationshipId
    )

    Assert-SessionKind -Kind Master -Operation 'Get-GovernanceRelationshipById'

    if ($RelationshipId -notmatch $script:SafeIdPattern) {
        throw "Ungültige Beziehungs-ID: $RelationshipId"
    }

    $uri = '{0}/{1}' -f $script:RelationshipsEndpoint, $RelationshipId

    try {
        $relationship = Invoke-Graph -Method GET -Uri $uri
    }
    catch [System.Management.Automation.PipelineStoppedException] {
        throw
    }
    catch {
        $statusCode = Get-GraphStatusCode -ErrorRecord $_
        $message = if ($statusCode -eq 404) {
            'Die Beziehung wurde im Master nicht gefunden (HTTP 404).'
        }
        else {
            Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
        }

        return [pscustomobject]@{
            Outcome      = if ($statusCode -eq 404) { 'NotFound' } else { 'Failed' }
            Relationship = $null
            StatusCode   = $statusCode
            ErrorRecord  = $_
            Message      = $message
        }
    }

    if ([string]::IsNullOrWhiteSpace([string] (Get-SafeProperty -InputObject $relationship -Name 'id'))) {
        return [pscustomobject]@{
            Outcome      = 'Failed'
            Relationship = $null
            StatusCode   = 200
            ErrorRecord  = $null
            Message      = 'Die Antwort enthält keine lesbare Beziehung (ungültiges Antwortformat).'
        }
    }

    return [pscustomobject]@{
        Outcome      = 'Found'
        Relationship = $relationship
        StatusCode   = 200
        ErrorRecord  = $null
        Message      = ''
    }
}

function Get-GovernancePolicyTemplateById {
    <#
    .SYNOPSIS
    Liest genau ein Governance Policy Template per exakter ID im Master und unterscheidet Gefunden, 404 und Lesefehler.

    .DESCRIPTION
    Diese rein lesende Abfragefunktion der sichtbaren Option [6] ruft in der aktiven Master001-Sitzung
    GET /v1.0/directory/tenantGovernance/governancePolicyTemplates/{id} auf. Nur HTTP 404 nach einem zuvor vollständig
    gelesenen Inventar bestätigt einen Orphan; Berechtigungs-, Transport- oder Formatfehler werden als Failed gemeldet
    und sind nie ein Löschnachweis. Für Empty liefert die Funktion das frische Template zur erneuten Prüfung beider
    Zuweisungssammlungen. Kein Schreibaufruf.

    .PARAMETER TemplateId
    Exakte Template-ID aus dem policySnapshot.

    .OUTPUTS
    PSCustomObject mit Outcome (Found, NotFound oder Failed), Template, StatusCode, ErrorRecord und Message.

    .NOTES
    Erfordert TenantGovernance-PolicyTemplate.Read.All in der Master-Sitzung.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $TemplateId
    )

    Assert-SessionKind -Kind Master -Operation 'Get-GovernancePolicyTemplateById'

    if ($TemplateId -notmatch $script:SafeIdPattern) {
        throw "Ungültige Template-ID: $TemplateId"
    }

    $uri = '{0}/{1}' -f $script:PolicyTemplatesEndpoint, $TemplateId

    try {
        $template = Invoke-Graph -Method GET -Uri $uri
    }
    catch [System.Management.Automation.PipelineStoppedException] {
        throw
    }
    catch {
        $statusCode = Get-GraphStatusCode -ErrorRecord $_
        $message = if ($statusCode -eq 404) {
            'Das Template wurde im Master nicht gefunden (HTTP 404).'
        }
        else {
            Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
        }

        return [pscustomobject]@{
            Outcome     = if ($statusCode -eq 404) { 'NotFound' } else { 'Failed' }
            Template    = $null
            StatusCode  = $statusCode
            ErrorRecord = $_
            Message     = $message
        }
    }

    if ([string]::IsNullOrWhiteSpace([string] (Get-SafeProperty -InputObject $template -Name 'id'))) {
        return [pscustomobject]@{
            Outcome     = 'Failed'
            Template    = $null
            StatusCode  = 200
            ErrorRecord = $null
            Message     = 'Die Antwort enthält kein lesbares Template (ungültiges Antwortformat).'
        }
    }

    return [pscustomobject]@{
        Outcome     = 'Found'
        Template    = $template
        StatusCode  = 200
        ErrorRecord = $null
        Message     = ''
    }
}

function Test-GovernanceRelationshipCleanupCandidate {
    <#
    .SYNOPSIS
    Prüft einen Bereinigungskandidaten unmittelbar vor der Rückfrage per exakter ID erneut im Master.

    .DESCRIPTION
    Diese lesende Revalidierungsfunktion der sichtbaren Option [6] liest die Beziehung per exakter ID im Master und
    vergleicht Beziehungs-ID, Governing- und Governed-Tenant, Member-Zugehörigkeit, Template-ID, Version, Status
    active, createdType und governedTenantCanTerminate mit dem Plan. Die einmal je Member frisch gelesene
    Beziehungsliste weist neue Duplikate nach. Für Orphan muss die direkte Template-Abfrage HTTP 404 liefern; für Empty
    muss das frisch gelesene Template beide Zuweisungssammlungen gültig und leer liefern. Jede fachliche Änderung ergibt
    StateChanged, jeder nicht nachweisbare Zustand Blocked. Es wird nichts geschrieben.

    .PARAMETER Item
    Kandidaten-Item aus New-GovernanceRelationshipCleanupPlan.

    .PARAMETER MasterSession
    Aktive Master001-Sitzung für die exakten Lesezugriffe.

    .PARAMETER MemberRelationship
    Einmal je Member frisch im Master gelesene Beziehungen dieses Members.

    .PARAMETER TerminatedRelationshipId
    In diesem Lauf bereits beendete Beziehungs-IDs, die in der Liste noch aktiv erscheinen können.

    .OUTPUTS
    PSCustomObject mit Status (Confirmed, StateChanged oder Blocked), ReasonCode, Reason, Relationship, Facts,
    Template, CheckedAt und Diagnostics.

    .NOTES
    Eine Berechtigungs-, Transport- oder Formatstörung ist nie ein Nachweis einer Löschung oder eines leeren Templates.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [AllowEmptyCollection()]
        [object[]] $MemberRelationship = @(),

        [AllowEmptyCollection()]
        [string[]] $TerminatedRelationshipId = @()
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $checkedAt = [DateTime]::UtcNow
    $diagnostics = [System.Collections.Generic.List[string]]::new()
    $relationshipId = [string] $Item.RelationshipId
    $policyTemplateId = [string] $Item.PolicyTemplateId
    $candidateType = [string] $Item.CandidateType
    $freshRelationship = $null
    $freshFacts = $null
    $freshTemplate = $null
    $newResult = {
        param(
            [string] $Status,
            [string] $Code,
            [string] $Reason
        )

        [pscustomobject]@{
            Status       = $Status
            ReasonCode   = $Code
            Reason       = $Reason
            Relationship = $freshRelationship
            Facts        = $freshFacts
            Template     = $freshTemplate
            CheckedAt    = $checkedAt
            Diagnostics  = [string[]] $diagnostics.ToArray()
        }
    }

    $read = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
        Get-GovernanceRelationshipById -RelationshipId $relationshipId
    }

    if ($read.Outcome -eq 'NotFound') {
        return & $newResult 'StateChanged' 'RelationshipNotFound' (
            'Die Beziehung ist im Master nicht mehr auffindbar (HTTP 404); sie wird nicht beendet.'
        )
    }

    if ($read.Outcome -ne 'Found') {
        return & $newResult 'Blocked' 'RevalidationReadFailed' (
            "Die Beziehung konnte im Master nicht erneut gelesen werden: $($read.Message)"
        )
    }

    $freshRelationship = $read.Relationship
    $freshFacts = Get-GovernanceRelationshipFact -Relationship $freshRelationship
    $changes = [System.Collections.Generic.List[string]]::new()

    if (-not [string]::Equals($freshFacts.RelationshipId, $relationshipId, $comparison)) {
        $changes.Add('RelationshipId')
    }

    if (-not [string]::Equals($freshFacts.Status, 'active', $comparison)) {
        $changes.Add("Status '$($freshFacts.Status)'")
    }

    if (
        -not [string]::Equals($freshFacts.GoverningTenantId, [string] $Item.GoverningTenantId, $comparison) -or
        -not [string]::Equals($freshFacts.GoverningTenantId, [string] $MasterSession.TenantId, $comparison)
    ) {
        $changes.Add('GoverningTenantId')
    }

    if (
        -not [string]::Equals($freshFacts.GovernedTenantId, [string] $Item.GovernedTenantId, $comparison) -or
        -not [string]::Equals($freshFacts.GovernedTenantId, [string] $Item.MemberTenantId, $comparison)
    ) {
        $changes.Add('GovernedTenantId')
    }

    if (-not [string]::Equals($freshFacts.PolicyTemplateId, $policyTemplateId, $comparison)) {
        $changes.Add('PolicyTemplateId')
    }

    if (-not (Test-VersionEqual -Left $freshFacts.PolicyTemplateVersion -Right $Item.PolicyTemplateVersion)) {
        $changes.Add('PolicyTemplateVersion')
    }

    if (
        -not [string]::Equals($freshFacts.CreatedType, $script:TerminationCreatedType, $comparison) -or
        -not [string]::Equals($freshFacts.CreatedType, [string] $Item.CreatedType, $comparison)
    ) {
        $changes.Add('CreatedType')
    }

    if ($freshFacts.GovernedTenantCanTerminateState -eq 'False') {
        $changes.Add('governedTenantCanTerminate false')
    }

    if ($changes.Count -gt 0) {
        return & $newResult 'StateChanged' 'RelationshipChanged' (
            "Die Beziehung hat sich seit dem Plan geändert ($($changes -join ', ')); sie wird nicht beendet."
        )
    }

    if ($freshFacts.GovernedTenantCanTerminateState -eq 'Malformed') {
        return & $newResult 'Blocked' 'MalformedTerminationPolicy' (
            'governedTenantCanTerminate besitzt im frisch gelesenen policySnapshot ein ungültiges Format.'
        )
    }

    if (-not $freshFacts.SnapshotAvailable -or -not $freshFacts.SnapshotAssignmentsAvailable) {
        return & $newResult 'Blocked' 'SnapshotUnavailable' (
            'Der frisch gelesene policySnapshot ist nicht vollständig lesbar; die Auswirkung ist nicht nachweisbar.'
        )
    }

    if ($freshFacts.GovernedTenantCanTerminateState -eq 'NotDelivered') {
        $diagnostics.Add('GovernedTenantCanTerminate=NotDelivered')
    }

    # Duplikate und Listenzugehörigkeit aus der einmal je Member frisch gelesenen Beziehungsliste prüfen.
    $terminatedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($terminatedId in @($TerminatedRelationshipId)) {
        if (-not [string]::IsNullOrWhiteSpace($terminatedId)) {
            $null = $terminatedSet.Add($terminatedId.Trim())
        }
    }

    $listedActive = @(
        $MemberRelationship |
            Where-Object {
                $null -ne $_ -and
                [string]::Equals(([string] (Get-SafeProperty -InputObject $_ -Name 'status')).Trim(), 'active', $comparison) -and
                -not $terminatedSet.Contains(([string] (Get-SafeProperty -InputObject $_ -Name 'id')).Trim())
            }
    )
    $listedSelf = @(
        $listedActive |
            Where-Object {
                [string]::Equals(([string] (Get-SafeProperty -InputObject $_ -Name 'id')).Trim(), $relationshipId, $comparison)
            }
    )

    if ($listedSelf.Count -ne 1) {
        return & $newResult 'StateChanged' 'RelationshipListMismatch' (
            'Die frisch gelesene Beziehungsliste des Members enthält die Beziehung nicht genau einmal als aktiv.'
        )
    }

    $sameTemplate = @(
        $listedActive |
            Where-Object {
                (Test-ManagedRelationship -Relationship $_) -and
                [string]::Equals([string] (Get-RelationshipPolicy -Relationship $_).PolicyId, $policyTemplateId, $comparison)
            }
    )

    if ($sameTemplate.Count -gt 1) {
        return & $newResult 'StateChanged' 'DuplicateActiveRelationships' (
            "Für die Template-ID bestehen jetzt $($sameTemplate.Count) aktive Beziehungen; die Bereinigung ist nicht mehr eindeutig."
        )
    }

    # Kandidatentyp mit einer direkten Template-Abfrage per exakter ID bestätigen.
    $templateRead = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
        Get-GovernancePolicyTemplateById -TemplateId $policyTemplateId
    }

    if ($candidateType -eq 'Orphan') {
        if ($templateRead.Outcome -eq 'Found') {
            $freshTemplate = $templateRead.Template

            return & $newResult 'StateChanged' 'TemplateExists' (
                'Das Template ist im Master vorhanden; die Beziehung ist kein Orphan mehr.'
            )
        }

        if ($templateRead.Outcome -ne 'NotFound') {
            return & $newResult 'Blocked' 'OrphanProofUnavailable' (
                "Die Abwesenheit des Templates ist nicht nachweisbar: $($templateRead.Message)"
            )
        }

        $diagnostics.Add('TemplateLookup=NotFound')

        return & $newResult 'Confirmed' 'Revalidated' (
            'Exakte Prüfung bestanden: Beziehung unverändert aktiv; das Template ist im Master nicht vorhanden (HTTP 404).'
        )
    }

    if ($templateRead.Outcome -eq 'NotFound') {
        return & $newResult 'StateChanged' 'TemplateDeleted' (
            'Das Template existiert nicht mehr; der Kandidatentyp hat sich gegenüber Empty geändert.'
        )
    }

    if ($templateRead.Outcome -ne 'Found') {
        return & $newResult 'Blocked' 'TemplateReadFailed' (
            "Das Template konnte nicht erneut gelesen werden: $($templateRead.Message)"
        )
    }

    $freshTemplate = $templateRead.Template
    $returnedTemplateId = ([string] (Get-SafeProperty -InputObject $freshTemplate -Name 'id')).Trim()
    $roleCollection = Get-GovernanceTemplateAssignmentCollection -InputObject $freshTemplate -Name 'delegatedAdministrationRoleAssignments'
    $applicationCollection = Get-GovernanceTemplateAssignmentCollection -InputObject $freshTemplate -Name 'multiTenantApplicationsToProvision'

    if (-not [string]::Equals($returnedTemplateId, $policyTemplateId, $comparison)) {
        return & $newResult 'Blocked' 'TemplateIdentityMismatch' 'Das gelesene Template besitzt eine abweichende ID.'
    }

    if (-not $roleCollection.Available -or -not $applicationCollection.Available) {
        return & $newResult 'Blocked' 'AssignmentDataUnavailable' (
            "Die Zuweisungen des Templates wurden nicht vollständig geliefert (Rollen: $($roleCollection.State), " +
            "Anwendungen: $($applicationCollection.State))."
        )
    }

    $roleEntries = @($roleCollection.Items).Count
    $applicationEntries = @($applicationCollection.Items).Count

    if ($roleEntries -gt 0 -or $applicationEntries -gt 0) {
        return & $newResult 'StateChanged' 'TemplateNoLongerEmpty' (
            "Das Template enthält jetzt Zuweisungen (Rollen: $roleEntries, Anwendungen: $applicationEntries); die Beziehung ist kein Empty mehr."
        )
    }

    return & $newResult 'Confirmed' 'Revalidated' (
        'Exakte Prüfung bestanden: Beziehung unverändert aktiv; das Template ist weiterhin nachweislich leer.'
    )
}

function Confirm-GovernanceRelationshipTermination {
    <#
    .SYNOPSIS
    Verifiziert eine Beendigung streng per exakter ID: Erfolg nur bei Status terminated und unveränderter Identität.

    .DESCRIPTION
    Diese lesende Verifikationsfunktion der sichtbaren Option [6] liest die Beziehung in der Master001-Sitzung mit dem
    begrenzten Backoff von Wait-GovernanceCondition per exakter ID. Verifiziert ist ausschließlich eine gefundene
    Beziehung mit derselben Beziehungs-ID, demselben Governing- und Governed-Tenant, derselben Template-ID und dem Status
    terminated. HTTP 404, eine fehlende Beziehung, terminationRequestedByGoverningTenant, unknownFutureValue und jeder
    andere nicht aktive Status sind keine Verifikation. Vorübergehende Lesefehler (HTTP 0, 408, 429, 5xx) werden bis
    zum Zeitlimit erneut geprüft, andere Lesefehler und Identitätsabweichungen beenden die Prüfung sofort.

    .PARAMETER RelationshipId
    Exakte Beziehungs-ID.

    .PARAMETER GoverningTenantId
    Erwartete Tenant-ID von Master001.

    .PARAMETER GovernedTenantId
    Erwartete Tenant-ID des Members.

    .PARAMETER PolicyTemplateId
    Erwartete Template-ID des policySnapshots.

    .PARAMETER TimeoutSeconds
    Maximale Wartezeit für die Propagation.

    .OUTPUTS
    PSCustomObject mit Status (Verified, StillActive, NotFound, UnexpectedStatus, IdentityMismatch oder ReadFailed),
    Verified, Attempts, WaitedSeconds, FinalRelationshipStatus, FinalObservedAt, FinalRelationship, ErrorRecord und
    Diagnostics.

    .NOTES
    Die historische Funktion Confirm-RelationshipTerminated bleibt für die Legacy-Pfade unverändert.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RelationshipId,

        [Parameter(Mandatory)]
        [string] $GoverningTenantId,

        [Parameter(Mandatory)]
        [string] $GovernedTenantId,

        [Parameter(Mandatory)]
        [string] $PolicyTemplateId,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-SessionKind -Kind Master -Operation 'Confirm-GovernanceRelationshipTermination'

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $observation = @{
        Attempts                = 0
        Status                  = 'NotPerformed'
        FinalRelationshipStatus = ''
        FinalObservedAt         = $null
        FinalRelationship       = $null
        ErrorRecord             = $null
        Notes                   = [System.Collections.Generic.List[string]]::new()
    }
    $waitParameters = @{
        Description    = "Die Beendigung der Beziehung $RelationshipId ist im Master noch nicht bestätigt (Propagation)"
        TimeoutSeconds = $TimeoutSeconds
        Condition      = {
            $observation.Attempts++
            $observation.FinalObservedAt = [DateTime]::UtcNow
            $verificationRead = Get-GovernanceRelationshipById -RelationshipId $RelationshipId

            if ($verificationRead.Outcome -eq 'NotFound') {
                $observation.Status = 'NotFound'
                $observation.FinalRelationshipStatus = ''
                $observation.FinalRelationship = $null
                $observation.Notes.Add("Versuch $($observation.Attempts): HTTP 404, keine Verifikation.")

                return $false
            }

            if ($verificationRead.Outcome -ne 'Found') {
                $observation.Status = 'ReadFailed'
                $observation.ErrorRecord = $verificationRead.ErrorRecord
                $observation.Notes.Add(
                    "Versuch $($observation.Attempts): Lesefehler (HTTP $($verificationRead.StatusCode)): $($verificationRead.Message)"
                )
                $transientFailure = $verificationRead.StatusCode -in @(0, 408, 429) -or $verificationRead.StatusCode -ge 500

                return -not $transientFailure
            }

            $verificationFacts = Get-GovernanceRelationshipFact -Relationship $verificationRead.Relationship
            $observation.FinalRelationship = $verificationRead.Relationship
            $observation.FinalRelationshipStatus = $verificationFacts.Status
            $identityMatches = (
                [string]::Equals($verificationFacts.RelationshipId, $RelationshipId, $comparison) -and
                [string]::Equals($verificationFacts.GoverningTenantId, $GoverningTenantId, $comparison) -and
                [string]::Equals($verificationFacts.GovernedTenantId, $GovernedTenantId, $comparison) -and
                [string]::Equals($verificationFacts.PolicyTemplateId, $PolicyTemplateId, $comparison)
            )

            if (-not $identityMatches) {
                $observation.Status = 'IdentityMismatch'
                $observation.Notes.Add("Versuch $($observation.Attempts): Identität der gelesenen Beziehung weicht ab.")

                return $true
            }

            if ([string]::Equals($verificationFacts.Status, $script:CleanupTerminatedState, $comparison)) {
                $observation.Status = 'Verified'

                return $true
            }

            if ([string]::Equals($verificationFacts.Status, 'active', $comparison)) {
                $observation.Status = 'StillActive'

                return $false
            }

            $observation.Status = 'UnexpectedStatus'
            $observation.Notes.Add(
                "Versuch $($observation.Attempts): Status '$($verificationFacts.Status)' ist keine bestätigte Beendigung."
            )

            return $false
        }
    }
    $wait = Wait-GovernanceCondition @waitParameters

    return [pscustomobject]@{
        Status                  = [string] $observation.Status
        Verified                = [string] $observation.Status -eq 'Verified'
        Attempts                = [int] $observation.Attempts
        WaitedSeconds           = [int] $wait.WaitedSeconds
        FinalRelationshipStatus = [string] $observation.FinalRelationshipStatus
        FinalObservedAt         = $observation.FinalObservedAt
        FinalRelationship       = $observation.FinalRelationship
        ErrorRecord             = $observation.ErrorRecord
        Diagnostics             = [string[]] $observation.Notes.ToArray()
    }
}

function Get-GovernanceCleanupPatchFailure {
    <#
    .SYNOPSIS
    Klassifiziert einen fehlgeschlagenen Beendigungs-PATCH als abgelehnt, mehrdeutig oder nicht gesendet.

    .DESCRIPTION
    Diese reine Diagnosefunktion der sichtbaren Option [6] wertet den originalen ErrorRecord eines
    Stop-GovernanceRelationship-Aufrufs aus. HTTP 4xx gilt als abgelehnt (Rejected). HTTP 5xx, eine fehlende Antwort
    oder ein Transportabbruch gelten als mehrdeutig (Ambiguous) und führen immer zuerst zu einer strengen
    Verifikation, niemals zu einem zweiten PATCH. Ein geöffneter Schutzschalter der Engine bedeutet, dass der PATCH
    nachweislich nicht gesendet wurde (NotSent). Transport- und Sitzungsstörungen (HTTP 0, 401, Schutzschalter) beenden
    die weitere Verarbeitung dieses Members. Request- und client-request-id werden sicher übernommen. Kein Graph-Aufruf.

    .PARAMETER ErrorRecord
    Originaler ErrorRecord des PATCH.

    .OUTPUTS
    PSCustomObject mit Kind, StatusCode, Code, Message, RequestId, ClientRequestId und AbortMember.

    .NOTES
    Tokens, Autorisierungsheader und Antwortkörper werden nicht übernommen; Meldungen laufen über Protect-SensitiveText.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    $statusCode = Get-GraphStatusCode -ErrorRecord $ErrorRecord
    $message = Protect-SensitiveText -Value ([string] $ErrorRecord.Exception.Message)
    $correlation = Get-GovernanceDiagnosticCorrelation -ErrorRecord $ErrorRecord
    $errorCode = ''

    if ($statusCode -gt 0) {
        $errorInfo = Get-GraphErrorInfo -Value $ErrorRecord -FallbackMessage $message
        $errorCode = [string] $errorInfo.Code
        $message = Protect-SensitiveText -Value ([string] $errorInfo.Message)
    }

    $notSent = (
        $statusCode -eq 0 -and
        $message -match '(?i)Schutzschalter|Circuit Breaker' -and
        $message -match '(?i)nicht gesendet'
    )
    $kind = if ($notSent) {
        'NotSent'
    }
    elseif ($statusCode -eq 0 -or $statusCode -ge 500) {
        'Ambiguous'
    }
    else {
        'Rejected'
    }

    return [pscustomobject]@{
        Kind            = $kind
        StatusCode      = $statusCode
        Code            = $errorCode
        Message         = $message
        RequestId       = [string] $correlation.RequestId
        ClientRequestId = [string] $correlation.ClientRequestId
        AbortMember     = $notSent -or $statusCode -eq 0 -or $statusCode -eq 401
    }
}

function Invoke-GovernanceRelationshipCleanupTermination {
    <#
    .SYNOPSIS
    Beendet genau einen bestätigten Bereinigungskandidaten nach letzter ID-Prüfung und verifiziert ihn streng.

    .DESCRIPTION
    Diese zustandsändernde Ausführungsfunktion der sichtbaren Option [6] läuft in der aktiven Member-Sitzung. Sie
    verlangt die gespeicherte Einzelbestätigung, liest die Beziehung unmittelbar vor dem PATCH ein letztes Mal per
    exakter ID im Master und vergleicht Status, Tenants, Template-ID, Version und createdType mit den revalidierten
    Daten. Danach verhindert Get-TerminationLockout eine Selbstaussperrung der delegierten Sitzungsrolle. Erst dann
    sendet Stop-GovernanceRelationship genau einen PATCH mit Status terminated und einer neuen client-request-id. Ein
    mehrdeutiger Fehler (5xx, keine Antwort, Abbruch) wird nie wiederholt, sondern streng verifiziert. Das Ergebnis
    wird als genau ein Outcome gesetzt; PATCH-Fehler und Verifikationsfehler bleiben getrennt erhalten.

    .PARAMETER Item
    Bestätigtes Kandidaten-Item.

    .PARAMETER MemberSession
    Aktive Member-Sitzung mit bereitgestellter Beendigungsrolle.

    .PARAMETER MasterSession
    Master001-Sitzung für letzte ID-Prüfung und Verifikation.

    .PARAMETER RemainingActiveRelationship
    Nach dem Beenden verbleibende aktive Beziehungen des Members für den Selbstaussperrungsschutz.

    .PARAMETER RoleInUse
    Delegierte Sitzungsrollen aus Get-DelegatedRoleInUse.

    .PARAMETER TimeoutSeconds
    Zeitlimit der strengen Verifikation.

    .OUTPUTS
    PSCustomObject mit AbortMember (bool) und AbortReason.

    .NOTES
    Neben Invoke-RelationshipTermination die einzige Aufruferin von Stop-GovernanceRelationship; ohne ShouldProcess,
    damit -Confirm:$false niemals als Freigabe wirkt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [object] $MemberSession,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [AllowEmptyCollection()]
        [object[]] $RemainingActiveRelationship = @(),

        [AllowEmptyCollection()]
        [object[]] $RoleInUse = @(),

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-ActiveSession -Session $MemberSession
    Assert-SessionKind -Kind Member -Operation 'Invoke-GovernanceRelationshipCleanupTermination'

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $relationshipId = [string] $Item.RelationshipId
    $noAbort = [pscustomobject]@{ AbortMember = $false; AbortReason = '' }

    if (
        [string] $Item.ConfirmationDecision -ne 'Confirmed' -or
        $relationshipId.Length -lt 8 -or
        -not [string]::Equals([string] $Item.ConfirmationValue, $relationshipId.Substring(0, 8), $comparison)
    ) {
        Set-GovernanceRelationshipCleanupItemOutcome -Item $Item -Outcome 'Blocked' -ReasonCode 'ConfirmationMissing' -Reason (
            'Ohne gültige Einzelbestätigung wird keine Beziehung beendet.'
        )

        return $noAbort
    }

    Write-GovernanceCleanupHeading -Title 'BEZIEHUNG BEENDEN'

    # Letzte exakte ID-Prüfung unmittelbar vor dem PATCH gegen die revalidierten Daten.
    $finalRead = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
        Get-GovernanceRelationshipById -RelationshipId $relationshipId
    }

    if ($finalRead.Outcome -eq 'NotFound') {
        Set-GovernanceRelationshipCleanupItemOutcome -Item $Item -Outcome 'SkippedStateChanged' -ReasonCode 'RelationshipNotFound' -Reason (
            'Die Beziehung ist vor dem PATCH im Master nicht mehr auffindbar (HTTP 404); es wurde nichts gesendet.'
        )
        Write-Log -Level WARN -Message "$relationshipId $($Item.OutcomeReason)"

        return $noAbort
    }

    if ($finalRead.Outcome -ne 'Found') {
        Set-GovernanceRelationshipCleanupItemOutcome -Item $Item -Outcome 'Blocked' -ReasonCode 'FinalCheckReadFailed' -Reason (
            "Die letzte Prüfung vor dem PATCH konnte die Beziehung nicht lesen ($($finalRead.Message)); es wurde nichts gesendet."
        )
        Write-Log -Level WARN -Message "$relationshipId $($Item.OutcomeReason)"

        return $noAbort
    }

    $finalFacts = Get-GovernanceRelationshipFact -Relationship $finalRead.Relationship
    $changes = [System.Collections.Generic.List[string]]::new()

    if (-not [string]::Equals($finalFacts.Status, 'active', $comparison)) {
        $changes.Add("Status '$($finalFacts.Status)'")
    }

    foreach ($check in @(
            , @('GoverningTenantId', $finalFacts.GoverningTenantId, [string] $Item.GoverningTenantId)
            , @('GovernedTenantId', $finalFacts.GovernedTenantId, [string] $Item.GovernedTenantId)
            , @('PolicyTemplateId', $finalFacts.PolicyTemplateId, [string] $Item.PolicyTemplateId)
            , @('CreatedType', $finalFacts.CreatedType, [string] $Item.CreatedType)
        )) {
        if (-not [string]::Equals([string] $check[1], [string] $check[2], $comparison)) {
            $changes.Add([string] $check[0])
        }
    }

    if (-not (Test-VersionEqual -Left $finalFacts.PolicyTemplateVersion -Right $Item.PolicyTemplateVersion)) {
        $changes.Add('PolicyTemplateVersion')
    }

    if ($finalFacts.GovernedTenantCanTerminateState -in @('False', 'Malformed')) {
        $changes.Add('governedTenantCanTerminate')
    }

    if ($changes.Count -gt 0) {
        Set-GovernanceRelationshipCleanupItemOutcome -Item $Item -Outcome 'SkippedStateChanged' -ReasonCode 'RelationshipChanged' -Reason (
            "Die Beziehung hat sich nach der Bestätigung geändert ($($changes -join ', ')); es wurde nichts gesendet."
        )
        Write-Log -Level WARN -Message "$relationshipId $($Item.OutcomeReason)"

        return $noAbort
    }

    # Selbstaussperrung unmittelbar vor dem PATCH erneut ausschließen.
    if (@($RoleInUse).Count -gt 0) {
        $lostRoles = @(Get-TerminationLockout -Remaining $RemainingActiveRelationship -RoleInUse $RoleInUse)

        if ($lostRoles.Count -gt 0) {
            $lostText = (@($lostRoles | ForEach-Object { "'$_'" }) -join ', ')
            Set-GovernanceRelationshipCleanupItemOutcome -Item $Item -Outcome 'Blocked' -ReasonCode 'TerminationWouldRemoveActiveDelegatedRole' -Reason (
                "Nach dem Beenden gewährt keine verbleibende aktive Beziehung mehr die Rolle $lostText, die dieses Konto " +
                'über Delegation trägt; es wurde nichts gesendet.'
            )
            Write-Log -Level WARN -Message "$relationshipId $($Item.OutcomeReason)"

            return $noAbort
        }
    }

    # Genau ein PATCH mit eigener client-request-id; ein Fehler wird nie automatisch wiederholt.
    $clientRequestId = [guid]::NewGuid().ToString()
    $responseMetadata = @{}
    $patchFailure = $null
    $Item.PatchClientRequestId = $clientRequestId
    $Item.PatchSubmittedAt = [DateTime]::UtcNow
    Write-Log -Symbol Action -Message (
        "PATCH $($script:RelationshipsEndpoint)/$relationshipId mit Status terminated (client-request-id $clientRequestId, " +
        "Rolle: $($MemberSession.TerminationRoleName))."
    )

    try {
        Stop-GovernanceRelationship -RelationshipId $relationshipId -ClientRequestId $clientRequestId -ResponseMetadata $responseMetadata
        $Item.TerminationRequestStatus = 'Accepted'
    }
    catch [System.Management.Automation.PipelineStoppedException] {
        throw
    }
    catch {
        $patchFailure = Get-GovernanceCleanupPatchFailure -ErrorRecord $_
        $Item.PatchError = $_
        $Item.PatchErrorDetail = $patchFailure
        $Item.TerminationRequestStatus = [string] $patchFailure.Kind
        Register-GovernanceOperationError -ErrorRecord $_ -Tenant ([string] $Item.MemberTenantFqdn)
    }

    $Item.PatchStatusCode = if ($null -ne $patchFailure) {
        [int] $patchFailure.StatusCode
    }
    else {
        [int] (Get-SafeProperty -InputObject $responseMetadata -Name 'StatusCode' -Default 0)
    }
    $Item.PatchRequestId = if ($null -ne $patchFailure) {
        [string] $patchFailure.RequestId
    }
    else {
        [string] (Get-SafeProperty -InputObject $responseMetadata -Name 'RequestId' -Default '')
    }

    if ($null -ne $patchFailure -and $patchFailure.Kind -ne 'Ambiguous') {
        $failureText = if ($patchFailure.StatusCode -gt 0) {
            "PATCH abgelehnt: HTTP $($patchFailure.StatusCode), error.code='$($patchFailure.Code)', error.message='$($patchFailure.Message)'"
        }
        else {
            "PATCH nicht gesendet: $($patchFailure.Message)"
        }
        $Item.Error = $failureText
        Set-GovernanceRelationshipCleanupItemOutcome -Item $Item -Outcome 'TerminationFailed' -ReasonCode "Patch$($patchFailure.Kind)" -Reason (
            "$failureText. Es erfolgt kein erneuter PATCH und kein Rückfall auf beta."
        )
        Write-Log -Level WARN -Message "$relationshipId $($Item.OutcomeReason)"

        if ($patchFailure.AbortMember) {
            return [pscustomobject]@{
                AbortMember = $true
                AbortReason = "Nach einer Transport- oder Sitzungsstörung beim PATCH ($failureText) werden weitere Kandidaten dieses Members nicht versucht."
            }
        }

        return $noAbort
    }

    if ($null -eq $patchFailure) {
        Write-Log -Symbol Done -Message "PATCH für $relationshipId angenommen (HTTP $($Item.PatchStatusCode)); prüfe die Beendigung per exakter ID."
    }
    else {
        Write-Log -Level WARN -Message (
            "Die PATCH-Antwort für $relationshipId ist mehrdeutig (HTTP $($patchFailure.StatusCode): $($patchFailure.Message)); " +
            'es wird kein zweiter PATCH gesendet, sondern per exakter ID geprüft.'
        )
    }

    # BEENDIGUNG PRÜFEN: strenge Verifikation per exakter ID im Master.
    Write-GovernanceCleanupHeading -Title 'BEENDIGUNG PRÜFEN'
    $verifyParameters = @{
        RelationshipId    = $relationshipId
        GoverningTenantId = [string] $Item.GoverningTenantId
        GovernedTenantId  = [string] $Item.GovernedTenantId
        PolicyTemplateId  = [string] $Item.PolicyTemplateId
        TimeoutSeconds    = $TimeoutSeconds
    }

    try {
        $verification = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
            Confirm-GovernanceRelationshipTermination @verifyParameters
        }
    }
    catch [System.Management.Automation.PipelineStoppedException] {
        throw
    }
    catch {
        $verification = [pscustomobject]@{
            Status                  = 'ReadFailed'
            Verified                = $false
            Attempts                = 0
            WaitedSeconds           = 0
            FinalRelationshipStatus = ''
            FinalObservedAt         = [DateTime]::UtcNow
            FinalRelationship       = $null
            ErrorRecord             = $_
            Diagnostics             = [string[]] @(Protect-SensitiveText -Value ([string] $_.Exception.Message))
        }
    }

    $Item.VerificationStatus = [string] $verification.Status
    $Item.VerificationAttempts = [int] $verification.Attempts
    $Item.FinalRelationshipStatus = [string] $verification.FinalRelationshipStatus
    $Item.FinalObservedAt = $verification.FinalObservedAt
    $Item.FinalRelationship = $verification.FinalRelationship
    $Item.VerificationDiagnostics = [string[]] @($verification.Diagnostics)
    $Item.VerificationError = $verification.ErrorRecord
    $statusText = if ([string]::IsNullOrWhiteSpace([string] $verification.FinalRelationshipStatus)) {
        $verification.Status
    }
    else {
        "$($verification.Status), Status '$($verification.FinalRelationshipStatus)'"
    }

    if ($verification.Verified) {
        $verifiedReason = if ($null -eq $patchFailure) {
            'Beendigung per exakter ID verifiziert (Status terminated).'
        }
        else {
            "Die PATCH-Antwort war mehrdeutig (HTTP $($patchFailure.StatusCode)); die Beendigung ist per exakter ID verifiziert (Status terminated)."
        }
        Set-GovernanceRelationshipCleanupItemOutcome -Item $Item -Outcome 'TerminatedVerified' -ReasonCode 'Verified' -Reason $verifiedReason
        Write-Log -Symbol Done -Message "$relationshipId $verifiedReason"
    }
    elseif ($null -eq $patchFailure) {
        Set-GovernanceRelationshipCleanupItemOutcome -Item $Item -Outcome 'TerminationAcceptedUnverified' -ReasonCode "Verification$($verification.Status)" -Reason (
            "PATCH angenommen, die Beendigung ist aber nicht verifiziert ($statusText). Vor einem erneuten Versuch wird zuerst verifiziert."
        )
        Write-Log -Level WARN -Message "$relationshipId $($Item.OutcomeReason)"
    }
    elseif ([string] $verification.Status -eq 'StillActive') {
        $Item.Error = [string] $patchFailure.Message
        Set-GovernanceRelationshipCleanupItemOutcome -Item $Item -Outcome 'TerminationFailed' -ReasonCode 'PatchAmbiguousStillActive' -Reason (
            "Die PATCH-Antwort war mehrdeutig (HTTP $($patchFailure.StatusCode)) und die Beziehung ist weiterhin aktiv; es wurde kein zweiter PATCH gesendet."
        )
        Write-Log -Level WARN -Message "$relationshipId $($Item.OutcomeReason)"
    }
    else {
        $Item.Error = [string] $patchFailure.Message
        Set-GovernanceRelationshipCleanupItemOutcome -Item $Item -Outcome 'TerminationOutcomeUnknown' -ReasonCode "PatchAmbiguous$($verification.Status)" -Reason (
            "Die PATCH-Antwort war mehrdeutig (HTTP $($patchFailure.StatusCode)) und die Verifikation ist nicht eindeutig ($statusText). Vor jedem neuen Versuch zuerst prüfen."
        )
        Write-Log -Level WARN -Message "$relationshipId $($Item.OutcomeReason)"
    }

    if ($null -ne $patchFailure -and $patchFailure.AbortMember) {
        return [pscustomobject]@{
            AbortMember = $true
            AbortReason = (
                'Nach einer Transport- oder Sitzungsstörung beim PATCH werden weitere Kandidaten dieses Members nicht versucht.'
            )
        }
    }

    return $noAbort
}

function Invoke-GovernanceRelationshipCleanupMember {
    <#
    .SYNOPSIS
    Verarbeitet alle Kandidaten eines Members nach der Member-Anmeldung einzeln: Prüfung, Auswirkung, Bestätigung, PATCH.

    .DESCRIPTION
    Diese Member-seitige Verarbeitungsfunktion der sichtbaren Option [6] läuft innerhalb der mit
    AccessCapability RelationshipManagement geöffneten Member-Sitzung. Sie prüft zuerst ohne Aktivierung Scope und
    Beendigungsrolle (Resolve-TerminationPrerequisite) sowie Restlaufzeiten, liest die Beziehungen des Members einmal
    frisch im Master, ordnet Trägerbeziehungen der delegierten Sitzungsrolle ans Ende und verarbeitet dann jeden
    Kandidaten einzeln: KANDIDAT PRÜFEN (exakte Revalidierung), AUSWIRKUNGEN, Selbstaussperrungsschutz, BEENDIGUNG
    BESTÄTIGEN über den übergebenen Bestätigungsanbieter, verzögerte Rollenbereitstellung nach der ersten gültigen
    Bestätigung (Complete-TerminationRole) und BEZIEHUNG BEENDEN mit strenger Verifikation. A lehnt genau einen
    Kandidaten ab, S hält den gesamten Lauf an. Teilergebnisse bleiben in den Items erhalten.

    .PARAMETER MemberResult
    Member-Ergebnis aus dem Bereinigungsplan.

    .PARAMETER MemberSession
    Aktive Member-Sitzung (RelationshipManagement).

    .PARAMETER MasterSession
    Master001-Sitzung für Revalidierung und Verifikation.

    .PARAMETER CandidateDecisionProvider
    Skriptblock, der je Kandidat ein Objekt mit Decision (Confirm, Decline oder Stop), Value (bestätigtes 8-Zeichen-
    Präfix) und Attempts liefert.

    .PARAMETER TimeoutSeconds
    Zeitlimit für Rollenaktivierung und Verifikation.

    .PARAMETER RoleActivationDurationMinutes
    Optionale PIM-Aktivierungsdauer der Beendigungsrolle.

    .PARAMETER RoleActivationJustification
    PIM-Begründung.

    .PARAMETER RoleActivationTicketNumber
    Optionale PIM-Ticketnummer.

    .PARAMETER RoleActivationTicketSystem
    Optionales PIM-Ticketsystem.

    .PARAMETER RenewExpiringRole
    Erlaubt die Erneuerung einer bald ablaufenden Beendigungsrolle.

    .OUTPUTS
    PSCustomObject mit StopRun (bool).

    .NOTES
    Ohne ShouldProcess; ohne gültige getippte Bestätigung wird weder eine Rolle aktiviert noch ein PATCH gesendet.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MemberResult,

        [Parameter(Mandatory)]
        [object] $MemberSession,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [scriptblock] $CandidateDecisionProvider,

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
    Assert-SessionKind -Kind Member -Operation 'Invoke-GovernanceRelationshipCleanupMember'

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $memberText = Format-GovernanceMemberIdentity -Identity $MemberResult
    $memberTenantIdValue = [string] $MemberResult.MemberTenantId
    $masterTenantIdValue = [string] $MasterSession.TenantId
    $accountMode = if ([bool] (Get-SafeProperty -InputObject $MemberSession -Name 'RoleDelegated' -Default $false)) {
        'Delegation'
    }
    else {
        'Member-Konto'
    }
    $authenticationIdentity = "$([string] $MemberSession.Account) ($accountMode)"
    $MemberResult.AuthenticationIdentity = $authenticationIdentity
    $candidateItems = @(
        Get-SafeArray -InputObject $MemberResult -Name 'Items' |
            Where-Object { [string] $_.Category -eq 'Candidate' -and [string]::IsNullOrWhiteSpace([string] $_.Outcome) }
    )

    foreach ($candidateItem in $candidateItems) {
        $candidateItem.AuthenticationIdentity = $authenticationIdentity
    }

    $closeOpenItems = {
        param(
            [string] $Outcome,
            [string] $Code,
            [string] $Reason
        )

        foreach ($openItem in @($candidateItems | Where-Object { [string]::IsNullOrWhiteSpace([string] $_.Outcome) })) {
            Set-GovernanceRelationshipCleanupItemOutcome -Item $openItem -Outcome $Outcome -ReasonCode $Code -Reason $Reason
        }
    }

    # Voraussetzungen ohne jede Aktivierung prüfen: Scope, Beendigungsrolle (aktiv, aktivierbar, delegiert) und Laufzeit.
    $prerequisite = Resolve-TerminationPrerequisite -Session $MemberSession -RenewExpiringRole:$RenewExpiringRole
    $pendingRole = Get-SafeProperty -InputObject $prerequisite -Name 'Pending'
    $missingReasons = [System.Collections.Generic.List[string]]::new()

    foreach ($missingEntry in @($prerequisite.Missing)) {
        if (-not [string]::IsNullOrWhiteSpace([string] $missingEntry)) {
            $missingReasons.Add([string] $missingEntry)
        }
    }

    if ($prerequisite.Ready) {
        try {
            $lifetimeParameters = @{
                Session        = $MemberSession
                MinimumMinutes = $script:Phase2MinimumMinutes
            }

            if ($null -eq $pendingRole) {
                $lifetimeParameters.IncludeTerminationRole = $true
            }

            $null = Assert-SessionLifetime @lifetimeParameters
            $null = Assert-SessionLifetime -Session $MasterSession -MinimumMinutes $script:Phase2MinimumMinutes
        }
        catch {
            $missingReasons.Add(([string] $_.Exception.Message).Trim())
        }
    }
    elseif ($missingReasons.Count -eq 0) {
        $missingReasons.Add('Die Voraussetzungen zum Beenden sind nicht erfüllt.')
    }

    if ($missingReasons.Count -gt 0) {
        $prerequisiteText = (
            "Voraussetzung zum Beenden in '$memberText' für das Konto '$($MemberSession.Account)' nicht erfüllt: " +
            "$($missingReasons -join '; '). Es wird nichts gefragt, nichts aktiviert und nichts beendet."
        )
        Write-Log -Level WARN -Message $prerequisiteText
        & $closeOpenItems 'Blocked' 'TerminationPrerequisiteMissing' $prerequisiteText

        return [pscustomobject]@{ StopRun = $false }
    }

    # Genau eine frische Beziehungsliste des Members aus dem Master für Duplikat- und Selbstaussperrungsprüfung lesen.
    try {
        $freshRelationships = @(
            Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                @(Get-GovernanceRelationship -GovernedTenantId $memberTenantIdValue -GoverningTenantId $masterTenantIdValue)
            }
        )
    }
    catch [System.Management.Automation.PipelineStoppedException] {
        throw
    }
    catch {
        $listFailure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
        $listText = "Die Beziehungen von '$memberText' konnten im Master nicht frisch gelesen werden ($listFailure); es wird nichts beendet."
        Write-Log -Level WARN -Message $listText
        $MemberResult.Error = $listText
        & $closeOpenItems 'NotAttempted' 'RevalidationListUnavailable' $listText

        return [pscustomobject]@{ StopRun = $false }
    }

    # Trägerbeziehungen der delegierten Sitzungsrolle werden wie im historischen Pfad zuletzt verarbeitet.
    $roleInUse = @(Get-DelegatedRoleInUse -Session $MemberSession)
    $freshById = @{}

    foreach ($freshRelationship in $freshRelationships) {
        $freshKey = ([string] (Get-SafeProperty -InputObject $freshRelationship -Name 'id')).Trim().ToLowerInvariant()

        if ($freshKey) {
            $freshById[$freshKey] = $freshRelationship
        }
    }

    foreach ($candidateItem in $candidateItems) {
        $carrierKey = ([string] $candidateItem.RelationshipId).ToLowerInvariant()
        $carrierRelationship = if ($freshById.ContainsKey($carrierKey)) { $freshById[$carrierKey] } else { $candidateItem.Relationship }
        $candidateItem.IsCarrier = $false

        foreach ($sessionRole in $roleInUse) {
            $grantParameters = @{
                Relationship     = $carrierRelationship
                RoleDisplayName  = [string] $sessionRole.Name
                RoleDefinitionId = [string] $sessionRole.Id
            }

            if (Test-RelationshipGrantsRole @grantParameters) {
                $candidateItem.IsCarrier = $true
            }
        }
    }

    $orderedItems = @(
        @($candidateItems | Where-Object { -not [bool] $_.IsCarrier })
        @($candidateItems | Where-Object { [bool] $_.IsCarrier })
    )
    $terminatedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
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

    $stopRun = $false
    $abortCode = ''
    $abortReason = ''
    $position = 0
    $total = $orderedItems.Count

    try {
        foreach ($candidateItem in $orderedItems) {
            $position++
            $candidateItem.StartedAt = [DateTime]::UtcNow
            $label = "Kandidat $position von $total"

            if ($stopRun) {
                Set-GovernanceRelationshipCleanupItemOutcome -Item $candidateItem -Outcome 'NotAttempted' -ReasonCode 'StoppedByOperator' -Reason (
                    'Der Bereinigungslauf wurde mit [S] angehalten; der Kandidat wurde nicht verarbeitet.'
                )
                continue
            }

            if ($abortReason) {
                Set-GovernanceRelationshipCleanupItemOutcome -Item $candidateItem -Outcome 'NotAttempted' -ReasonCode $abortCode -Reason $abortReason
                continue
            }

            # KANDIDAT PRÜFEN: exakte ID-Revalidierung im Master vor jeder Rückfrage.
            Write-GovernanceCleanupHeading -Title 'KANDIDAT PRÜFEN'
            Write-Log -Symbol Info -Message (
                "${label}: $memberText | $($candidateItem.CandidateType) | Beziehung-ID $($candidateItem.RelationshipId)"
            )
            $revalidationParameters = @{
                Item                     = $candidateItem
                MasterSession            = $MasterSession
                MemberRelationship       = $freshRelationships
                TerminatedRelationshipId = [string[]] @($terminatedIds)
            }
            $revalidation = Test-GovernanceRelationshipCleanupCandidate @revalidationParameters
            $candidateItem.RevalidatedAt = $revalidation.CheckedAt
            $candidateItem.RevalidationStatus = [string] $revalidation.Status
            $candidateItem.RevalidationReason = [string] $revalidation.Reason
            $candidateItem.RevalidatedRelationship = $revalidation.Relationship
            $candidateItem.Diagnostics = [string[]] (@($candidateItem.Diagnostics) + @($revalidation.Diagnostics))

            if ([string] $revalidation.Status -eq 'StateChanged') {
                Write-Log -Level WARN -Message "${label}: $($revalidation.Reason)"
                Set-GovernanceRelationshipCleanupItemOutcome -Item $candidateItem -Outcome 'SkippedStateChanged' -ReasonCode ([string] $revalidation.ReasonCode) -Reason ([string] $revalidation.Reason)
                continue
            }

            if ([string] $revalidation.Status -ne 'Confirmed') {
                Write-Log -Level WARN -Message "${label}: $($revalidation.Reason)"
                Set-GovernanceRelationshipCleanupItemOutcome -Item $candidateItem -Outcome 'Blocked' -ReasonCode ([string] $revalidation.ReasonCode) -Reason ([string] $revalidation.Reason)
                continue
            }

            Write-Log -Symbol Done -Message "${label}: $($revalidation.Reason)"

            # AUSWIRKUNGEN aus den frisch gelesenen Daten berechnen und vollständig anzeigen.
            $otherActive = @(
                $freshRelationships |
                    Where-Object {
                        $otherId = ([string] (Get-SafeProperty -InputObject $_ -Name 'id')).Trim()
                        [string]::Equals(([string] (Get-SafeProperty -InputObject $_ -Name 'status')).Trim(), 'active', $comparison) -and
                        -not [string]::Equals($otherId, [string] $candidateItem.RelationshipId, $comparison) -and
                        -not $terminatedIds.Contains($otherId)
                    }
            )
            $impactParameters = @{
                Relationship            = $revalidation.Relationship
                Member                  = $MemberResult
                CandidateType           = [string] $candidateItem.CandidateType
                TemplateDisplayName     = [string] $candidateItem.TemplateDisplayName
                OtherActiveRelationship = $otherActive
                RoleInUse               = $roleInUse
                EligibilityReason       = [string] $candidateItem.EligibilityReason
                EligibilityDiagnostics  = @($candidateItem.EligibilityDiagnostics)
            }
            $candidateItem.Impact = Get-GovernanceRelationshipImpact @impactParameters
            $candidateItem.IsCarrier = [bool] $candidateItem.Impact.IsCarrier
            Write-GovernanceCleanupCandidateImpact -Item $candidateItem

            # Selbstaussperrung vor jeder Rückfrage ausschließen; der Schutz wird vor dem PATCH erneut geprüft.
            if ($roleInUse.Count -gt 0) {
                $lostRoles = @(Get-TerminationLockout -Remaining $otherActive -RoleInUse $roleInUse)

                if ($lostRoles.Count -gt 0) {
                    $lostText = (@($lostRoles | ForEach-Object { "'$_'" }) -join ', ')
                    $lockoutText = (
                        "Nach dem Beenden gewährt keine verbleibende aktive Beziehung mehr die Rolle $lostText, die dieses " +
                        'Konto über Delegation trägt; die Beziehung wird nicht angeboten.'
                    )
                    Write-Log -Level WARN -Message "${label}: $lockoutText"
                    Set-GovernanceRelationshipCleanupItemOutcome -Item $candidateItem -Outcome 'Blocked' -ReasonCode 'TerminationWouldRemoveActiveDelegatedRole' -Reason $lockoutText
                    continue
                }
            }

            # BEENDIGUNG BESTÄTIGEN: genau eine Entscheidung je Kandidat; keine Sammelfreigabe.
            $decision = & $CandidateDecisionProvider $candidateItem
            $decisionValue = [string] (Get-SafeProperty -InputObject $decision -Name 'Decision')
            $suppliedPrefix = ([string] (Get-SafeProperty -InputObject $decision -Name 'Value')).Trim()
            $expectedPrefix = ([string] $candidateItem.RelationshipId).Substring(0, 8)
            $candidateItem.ConfirmationAttempts = [int] (Get-SafeProperty -InputObject $decision -Name 'Attempts' -Default 0)

            if ($decisionValue -eq 'Stop') {
                $candidateItem.ConfirmationDecision = 'Stopped'
                Set-GovernanceRelationshipCleanupItemOutcome -Item $candidateItem -Outcome 'NotAttempted' -ReasonCode 'StoppedByOperator' -Reason (
                    'Der Operator hat den gesamten Bereinigungslauf mit [S] angehalten; die Beziehung bleibt aktiv.'
                )
                Write-Log -Symbol Info -Message "${label}: [S] Bereinigungslauf angehalten; weitere Kandidaten werden nicht verarbeitet."
                $stopRun = $true
                continue
            }

            if ($decisionValue -ne 'Confirm' -or -not [string]::Equals($suppliedPrefix, $expectedPrefix, $comparison)) {
                $candidateItem.ConfirmationDecision = 'Declined'
                Set-GovernanceRelationshipCleanupItemOutcome -Item $candidateItem -Outcome 'SkippedByOperator' -ReasonCode 'DeclinedByOperator' -Reason (
                    'Der Operator hat den Kandidaten abgelehnt; die Beziehung bleibt aktiv.'
                )
                Write-Log -Symbol Info -Message "${label}: abgelehnt; die Beziehung $($candidateItem.RelationshipId) bleibt aktiv."
                continue
            }

            $candidateItem.ConfirmationDecision = 'Confirmed'
            $candidateItem.ConfirmationValue = $expectedPrefix
            $candidateItem.ConfirmedAt = [DateTime]::UtcNow
            Write-Log -Symbol Info -Message "${label}: Eingabe stimmt mit den ersten 8 Zeichen der Beziehung-ID überein; zum Beenden bestätigt."

            # Die Beendigungsrolle wird erst nach der ersten gültigen Bestätigung aktiviert oder ins Token übernommen.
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
                    $roleText = "Die Rolle zum Beenden ist in '$memberText' nicht verfügbar: $completionProblem. Es wird nichts beendet."
                    $roleLevel = if ([bool] $completion.Fatal) { 'ERROR' } else { 'WARN' }
                    Write-Log -Level $roleLevel -Message $roleText
                    Set-GovernanceRelationshipCleanupItemOutcome -Item $candidateItem -Outcome 'Blocked' -ReasonCode 'TerminationRoleUnavailable' -Reason $roleText

                    if ([bool] $completion.Fatal) {
                        $MemberResult.Error = $roleText
                    }

                    $abortCode = 'TerminationRoleUnavailable'
                    $abortReason = $roleText
                    continue
                }

                $roleInUse = @(Get-DelegatedRoleInUse -Session $MemberSession)

                if ([bool] (Get-SafeProperty -InputObject $MemberSession -Name 'TerminationRoleActivated' -Default $false)) {
                    $MemberSession.ForbiddenRetryRemaining = 1
                }
            }

            # BEZIEHUNG BEENDEN und BEENDIGUNG PRÜFEN für genau diese bestätigte Beziehung.
            $executionParameters = @{
                Item                        = $candidateItem
                MemberSession               = $MemberSession
                MasterSession               = $MasterSession
                RemainingActiveRelationship = $otherActive
                RoleInUse                   = $roleInUse
                TimeoutSeconds              = $TimeoutSeconds
            }
            $execution = Invoke-GovernanceRelationshipCleanupTermination @executionParameters

            if ([string] $candidateItem.Outcome -in @('TerminatedVerified', 'TerminationAcceptedUnverified', 'TerminationOutcomeUnknown')) {
                $null = $terminatedIds.Add([string] $candidateItem.RelationshipId)
            }

            if ([bool] $execution.AbortMember) {
                $abortCode = 'MemberProcessingAborted'
                $abortReason = [string] $execution.AbortReason
            }
        }
    }
    finally {
        $MemberSession.ForbiddenRetryRemaining = 0
    }

    return [pscustomobject]@{ StopRun = $stopRun }
}

function Invoke-GovernanceRelationshipCleanup {
    <#
    .SYNOPSIS
    Orchestriert die sichtbare Option [6]: Assessment, Plan, Planfreigabe, Member-Anmeldung, Einzelbestätigung, Beendigung.

    .DESCRIPTION
    Dieser Master-seitige Orchestrierungskernel der sichtbaren Option [6] erzeugt genau ein frisches Option-[4]-
    Assessment, den rein lesenden Bereinigungsplan und zeigt ihn vollständig an. Die Konsistenzprüfung vergleicht
    Planzähler, Items und tatsächlich angezeigte Elemente. Ohne sichere Kandidaten endet der Lauf erfolgreich ohne
    Aktion. Unter WhatIf, Confirm:$false oder in nicht interaktiven Sitzungen werden Kandidaten nur als WhatIf
    beziehungsweise ConfirmationRequired zurückgegeben; es gibt dann keine Member-Anmeldung und keinen PATCH. Nur im
    Modus Ask fragt der Planentscheidungsanbieter [F]/[A]; [F] erlaubt ausschließlich Member-Anmeldung, Revalidierung
    und Einzelbestätigung. Member mit Kandidaten werden nacheinander mit AccessCapability RelationshipManagement
    angemeldet; ein Anmeldefehler betrifft nur diesen Member. Die Funktion fragt nie selbst nach, sondern nutzt
    ausschließlich die übergebenen Entscheidungsanbieter, und liefert strukturierte Member-Ergebnisse.

    .PARAMETER MasterSession
    Aktive Master001-Sitzung.

    .PARAMETER Engine
    Gemeinsame AzureApiEngine-Instanz.

    .PARAMETER GoverningTenantFqdn
    Primärer FQDN des Masters.

    .PARAMETER ConfigurationPath
    Pfad oder Verzeichnis der governanceRelationships.json.

    .PARAMETER GovernedTenantFqdn
    Optional genau ein konfigurierter Member-FQDN.

    .PARAMETER RelationshipId
    Optionale, nur eingrenzende Liste von Beziehungs-IDs.

    .PARAMETER PrefetchedAssessment
    Optional bereits in diesem Lauf erzeugtes Option-[4]-Assessment.

    .PARAMETER InteractionMode
    Ask, WhatIf, ConfirmOff oder NonInteractive aus Get-TerminationPromptMode.

    .PARAMETER PlanDecisionProvider
    Skriptblock, der die Planübersicht erhält und Continue oder Abort liefert.

    .PARAMETER CandidateDecisionProvider
    Skriptblock, der je Kandidat Decision, Value und Attempts liefert.

    .PARAMETER TimeoutSeconds
    Zeitlimit für Rollenaktivierung und Verifikation.

    .PARAMETER RoleActivationDurationMinutes
    Optionale PIM-Aktivierungsdauer der Beendigungsrolle.

    .PARAMETER RoleActivationJustification
    PIM-Begründung.

    .PARAMETER RoleActivationTicketNumber
    Optionale PIM-Ticketnummer.

    .PARAMETER RoleActivationTicketSystem
    Optionales PIM-Ticketsystem.

    .PARAMETER RenewExpiringRole
    Erlaubt die Erneuerung einer bald ablaufenden Beendigungsrolle.

    .OUTPUTS
    PSCustomObject je ausgewähltem Member im Ergebnisvertrag der Option [6] (inklusive Items).

    .NOTES
    Ohne ShouldProcess: -Confirm:$false ist nie eine Freigabe. Ein inkonsistenter Plan endet vor [F] mit Status Failed.
    #>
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
        [string[]] $RelationshipId = @(),

        [AllowEmptyCollection()]
        [object[]] $PrefetchedAssessment = @(),

        [Parameter(Mandatory)]
        [ValidateSet('Ask', 'WhatIf', 'ConfirmOff', 'NonInteractive')]
        [string] $InteractionMode,

        [AllowNull()]
        [scriptblock] $PlanDecisionProvider = $null,

        [AllowNull()]
        [scriptblock] $CandidateDecisionProvider = $null,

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

    Assert-SessionKind -Kind Master -Operation 'Invoke-GovernanceRelationshipCleanup'

    $cleanupRunId = [guid]::NewGuid().ToString()
    $assessmentParameters = @{
        MasterSession       = $MasterSession
        GoverningTenantFqdn = $GoverningTenantFqdn
        ConfigurationPath   = $ConfigurationPath
        GovernedTenantFqdn  = $GovernedTenantFqdn
    }

    if ($PSBoundParameters.ContainsKey('PrefetchedAssessment')) {
        $assessmentParameters.PrefetchedAssessment = $PrefetchedAssessment
    }

    $assessmentData = Get-GovernanceRelationshipCleanupAssessment @assessmentParameters
    $planParameters = @{
        Assessment        = @($assessmentData.Assessment)
        ConfiguredMember  = @($assessmentData.ConfiguredMember)
        MasterTenantId    = [string] $MasterSession.TenantId
        CleanupRunId      = $cleanupRunId
        RelationshipId    = @($RelationshipId)
        InitiatingAccount = [string] $MasterSession.Account
    }
    $memberResults = @(New-GovernanceRelationshipCleanupPlan @planParameters)

    # Plan vollständig anzeigen und die angezeigten Elemente gegen die Items prüfen.
    $renderedCount = Write-GovernanceRelationshipCleanupPlan -MemberPlan $memberResults
    $consistency = Test-GovernanceRelationshipCleanupPlanConsistency -MemberPlan $memberResults -RenderedCount $renderedCount

    foreach ($cleanupMemberEntry in $memberResults) {
        $cleanupMemberEntry.PlanConsistent = [bool] $consistency.Consistent
    }

    $closeCandidates = {
        param(
            [string] $Outcome,
            [string] $Code,
            [string] $Reason,
            [string] $Decision = ''
        )

        foreach ($closingMember in $memberResults) {
            foreach ($closingItem in @(
                    Get-SafeArray -InputObject $closingMember -Name 'Items' |
                        Where-Object {
                            [string] $_.Category -eq 'Candidate' -and [string]::IsNullOrWhiteSpace([string] $_.Outcome)
                        }
                )) {
                if ($Decision) {
                    $closingItem.ConfirmationDecision = $Decision
                }

                Set-GovernanceRelationshipCleanupItemOutcome -Item $closingItem -Outcome $Outcome -ReasonCode $Code -Reason $Reason
            }

            $null = Complete-GovernanceRelationshipCleanupMember -MemberResult $closingMember -Final
        }
    }

    if (-not [bool] $consistency.Consistent) {
        $consistencyText = (
            'Die interne Konsistenzprüfung des Bereinigungsplans ist fehlgeschlagen. Es wurde kein Member angemeldet und ' +
            'keine Beziehung beendet.'
        )
        Write-Log -Level ERROR -Message $consistencyText

        foreach ($consistencyDiagnostic in @($consistency.Diagnostics)) {
            Write-Log -Level ERROR -Message "Planinvariante: $consistencyDiagnostic"
        }

        foreach ($cleanupMemberEntry in $memberResults) {
            $cleanupMemberEntry.Error = $consistencyText
            $cleanupMemberEntry.Diagnostics = [string[]] (
                @($cleanupMemberEntry.Diagnostics) + @('PlanConsistencyFailed') + @($consistency.Diagnostics)
            )
        }

        & $closeCandidates 'NotAttempted' 'PlanInconsistent' $consistencyText

        return $memberResults
    }

    if ([int] $consistency.Overview.CandidatesTotal -eq 0) {
        Write-Log -Symbol Info -Message 'Es wurden keine sicher beendbaren verwaisten oder leeren Beziehungen gefunden.'
        & $closeCandidates 'NotAttempted' 'NoCandidates' ''

        return $memberResults
    }

    # WhatIf, -Confirm:$false und nicht interaktive Läufe zeigen nur den Plan: keine Anmeldung, kein PATCH.
    $providersMissing = $null -eq $PlanDecisionProvider -or $null -eq $CandidateDecisionProvider

    if ($InteractionMode -ne 'Ask' -or $providersMissing) {
        $modeText = switch ($InteractionMode) {
            'WhatIf' { 'WhatIf: Es wurde kein Member angemeldet und keine Beziehung beendet.' }
            'ConfirmOff' { '-Confirm:$false ist keine Freigabe; ohne getippte Einzelbestätigung wird nichts beendet.' }
            'NonInteractive' { 'Die Sitzung ist nicht interaktiv; ohne getippte Einzelbestätigung wird nichts beendet.' }
            default { 'Es ist keine Bestätigungsquelle verfügbar; ohne getippte Einzelbestätigung wird nichts beendet.' }
        }
        $modeOutcome = if ($InteractionMode -eq 'WhatIf') { 'WhatIf' } else { 'ConfirmationRequired' }
        Write-Log -Symbol Info -Message $modeText
        & $closeCandidates $modeOutcome $modeOutcome $modeText 'NotRequested'

        return $memberResults
    }

    # PLAN BESTÄTIGEN: [F] erlaubt nur Anmeldung, Revalidierung und Einzelbestätigung, niemals eine Beendigung.
    $planDecision = [string] (& $PlanDecisionProvider $consistency.Overview)

    if ($planDecision -ne 'Continue') {
        $abortText = 'Der Operator hat den Bereinigungsplan mit [A] abgebrochen; es wurde kein Member angemeldet und nichts beendet.'
        Write-Log -Symbol Info -Message $abortText
        & $closeCandidates 'NotAttempted' 'PlanAborted' $abortText 'PlanAborted'

        return $memberResults
    }

    $stopRun = $false
    $runCompleted = $false
    $processingParameters = @{
        MasterSession               = $MasterSession
        CandidateDecisionProvider   = $CandidateDecisionProvider
        TimeoutSeconds              = $TimeoutSeconds
        RoleActivationJustification = $RoleActivationJustification
        RoleActivationTicketNumber  = $RoleActivationTicketNumber
        RoleActivationTicketSystem  = $RoleActivationTicketSystem
        RenewExpiringRole           = [bool] $RenewExpiringRole
    }

    if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
        $processingParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
    }

    try {
        foreach ($cleanupMemberEntry in $memberResults) {
            $memberCandidates = @(
                Get-SafeArray -InputObject $cleanupMemberEntry -Name 'Items' |
                    Where-Object { [string] $_.Category -eq 'Candidate' -and [string]::IsNullOrWhiteSpace([string] $_.Outcome) }
            )

            if ($memberCandidates.Count -eq 0) {
                $null = Complete-GovernanceRelationshipCleanupMember -MemberResult $cleanupMemberEntry -Final
                continue
            }

            if ($stopRun) {
                foreach ($stoppedItem in $memberCandidates) {
                    Set-GovernanceRelationshipCleanupItemOutcome -Item $stoppedItem -Outcome 'NotAttempted' -ReasonCode 'StoppedByOperator' -Reason (
                        'Der Bereinigungslauf wurde mit [S] angehalten; dieser Member wurde nicht angemeldet.'
                    )
                }

                $null = Complete-GovernanceRelationshipCleanupMember -MemberResult $cleanupMemberEntry -Final
                continue
            }

            $cleanupMemberEntry.StartedAt = [DateTime]::UtcNow
            $cleanupProcessingParameters = @{}

            foreach ($processingKey in $processingParameters.Keys) {
                $cleanupProcessingParameters[$processingKey] = $processingParameters[$processingKey]
            }

            $cleanupProcessingParameters.MemberResult = $cleanupMemberEntry
            $memberOperationParameters = @{
                MasterSession               = $MasterSession
                Engine                      = $Engine
                GovernedTenantFqdn          = [string] $cleanupMemberEntry.MemberTenantFqdn
                AccessCapability            = 'RelationshipManagement'
                RoleActivationJustification = $RoleActivationJustification
                RoleActivationTicketNumber  = $RoleActivationTicketNumber
                RoleActivationTicketSystem  = $RoleActivationTicketSystem
                RenewExpiringRole           = [bool] $RenewExpiringRole
                TimeoutSeconds              = $TimeoutSeconds
                Operation                   = {
                    param($cleanupMemberSession)

                    Invoke-GovernanceRelationshipCleanupMember @cleanupProcessingParameters -MemberSession $cleanupMemberSession
                }
            }

            try {
                $memberOutcome = Invoke-MemberGovernanceOperation @memberOperationParameters

                if ([bool] (Get-SafeProperty -InputObject $memberOutcome -Name 'StopRun' -Default $false)) {
                    $stopRun = $true
                }
            }
            catch [System.Management.Automation.PipelineStoppedException] {
                throw
            }
            catch {
                Register-GovernanceOperationError -ErrorRecord $_ -Tenant ([string] $cleanupMemberEntry.MemberTenantFqdn)
                $memberFailure = Get-GraphFailureMessage -ErrorRecord $_
                $memberFailureText = (
                    "Die Member-Anmeldung oder -Verarbeitung für '$(Format-GovernanceMemberIdentity -Identity $cleanupMemberEntry)' " +
                    "ist fehlgeschlagen: $memberFailure"
                )
                Write-Log -Level ERROR -Message $memberFailureText
                $cleanupMemberEntry.Error = $memberFailureText

                foreach ($failedMemberItem in @(
                        Get-SafeArray -InputObject $cleanupMemberEntry -Name 'Items' |
                            Where-Object {
                                [string] $_.Category -eq 'Candidate' -and [string]::IsNullOrWhiteSpace([string] $_.Outcome)
                            }
                    )) {
                    Set-GovernanceRelationshipCleanupItemOutcome -Item $failedMemberItem -Outcome 'NotAttempted' -ReasonCode 'MemberFailed' -Reason $memberFailureText
                }
            }

            $null = Complete-GovernanceRelationshipCleanupMember -MemberResult $cleanupMemberEntry -Final
        }

        $runCompleted = $true
    }
    finally {
        if (-not $runCompleted) {
            $finishedItems = @(
                $memberResults |
                    ForEach-Object { @(Get-SafeArray -InputObject $_ -Name 'Items') } |
                    Where-Object { [string] $_.Category -eq 'Candidate' -and -not [string]::IsNullOrWhiteSpace([string] $_.Outcome) }
            )
            $verifiedItems = @($finishedItems | Where-Object { [string] $_.Outcome -eq 'TerminatedVerified' })
            Write-Log -Level WARN -Message (
                "Der Bereinigungslauf $cleanupRunId wurde unterbrochen. Abgeschlossene Kandidaten: $($finishedItems.Count), " +
                "davon verifiziert beendet: $($verifiedItems.Count) ($(@($verifiedItems | ForEach-Object { [string] $_.RelationshipId }) -join ', '))."
            )
        }
    }

    foreach ($cleanupMemberEntry in $memberResults) {
        if ($null -eq $cleanupMemberEntry.CompletedAt) {
            $null = Complete-GovernanceRelationshipCleanupMember -MemberResult $cleanupMemberEntry -Final
        }
    }

    return $memberResults
}

function Get-GovernanceRelationshipCleanupOverview {
    <#
    .SYNOPSIS
    Aggregiert Member-Ergebnisse der Option [6] zu Ergebnis- und Abschlusszählern aus denselben Items.

    .DESCRIPTION
    Diese reine Aggregationsfunktion zählt Member nach Status und Kandidaten nach ihrem einen Endergebnis. Sie liefert
    die Werte für BEREINIGUNGSERGEBNIS und den Abschlussblock. Plan- und Ausführungsblockaden werden gemeinsam als
    Blockierte Elemente ausgewiesen, damit Blockierte Member und Blockierte Elemente unterscheidbar bleiben. Kein
    Graph-Aufruf.

    .PARAMETER Result
    Ergebnisobjekte aus Invoke-GovernanceRelationshipCleanup.

    .OUTPUTS
    PSCustomObject mit Member- und Kandidatenzählern sowie Candidates (alle Kandidaten-Items) und PlanBlocked.

    .NOTES
    Objekte ohne CleanupRunId (etwa fremde Ausgaben) werden ignoriert.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $members = @($Result | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['CleanupRunId'] })
    $allItems = @($members | ForEach-Object { @(Get-SafeArray -InputObject $_ -Name 'Items') })
    $candidates = @($allItems | Where-Object { [string] $_.Category -eq 'Candidate' })
    $planBlocked = @($allItems | Where-Object { [string] $_.Category -eq 'Blocked' })
    $countStatus = {
        param([string] $Status)

        @($members | Where-Object { [string] $_.Status -eq $Status }).Count
    }
    $countOutcome = {
        param([string[]] $Outcome)

        @($candidates | Where-Object { [string] $_.Outcome -in $Outcome }).Count
    }
    $blockedCandidates = & $countOutcome @('Blocked')

    return [pscustomobject]@{
        ProcessedMembers            = $members.Count
        CleanedMembers              = & $countStatus 'Terminated'
        PartiallyCleanedMembers     = & $countStatus 'PartiallyTerminated'
        MembersWithoutCandidates    = @($members | Where-Object { [int] $_.CandidatesFound -eq 0 }).Count
        DeclinedMembers             = & $countStatus 'Declined'
        BlockedMembers              = & $countStatus 'Blocked'
        FailedMembers               = & $countStatus 'Failed'
        StoppedMembers              = & $countStatus 'Stopped'
        WhatIfMembers               = & $countStatus 'WhatIf'
        ConfirmationRequiredMembers = & $countStatus 'ConfirmationRequired'
        CandidatesFound             = $candidates.Count
        Orphan                      = @($candidates | Where-Object { [string] $_.CandidateType -eq 'Orphan' }).Count
        Empty                       = @($candidates | Where-Object { [string] $_.CandidateType -eq 'Empty' }).Count
        Confirmed                   = @($candidates | Where-Object { [string] $_.ConfirmationDecision -eq 'Confirmed' }).Count
        Declined                    = & $countOutcome @('SkippedByOperator')
        Terminated                  = & $countOutcome @('TerminatedVerified', 'TerminationAcceptedUnverified')
        Verified                    = & $countOutcome @('TerminatedVerified')
        StateChanged                = & $countOutcome @('SkippedStateChanged')
        Unverified                  = & $countOutcome @('TerminationAcceptedUnverified', 'TerminationOutcomeUnknown')
        AcceptedUnverified          = & $countOutcome @('TerminationAcceptedUnverified')
        OutcomeUnknown              = & $countOutcome @('TerminationOutcomeUnknown')
        Failed                      = & $countOutcome @('TerminationFailed')
        NotAttempted                = & $countOutcome @('NotAttempted')
        BlockedCandidates           = $blockedCandidates
        WhatIf                      = & $countOutcome @('WhatIf')
        ConfirmationRequired        = & $countOutcome @('ConfirmationRequired')
        ExcludedItems               = @($allItems | Where-Object { [string] $_.Category -eq 'Excluded' }).Count
        PlanBlockedItems            = $planBlocked.Count
        BlockedItems                = $planBlocked.Count + $blockedCandidates
        Candidates                  = [object[]] $candidates
        PlanBlocked                 = [object[]] $planBlocked
    }
}
