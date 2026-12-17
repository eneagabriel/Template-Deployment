#Requires -Version 7.6

<#
.SYNOPSIS
    Interaktives Operator-Menü und Dispatcher für das Entra ID Governance Relationship Toolkit.

.DESCRIPTION
    Start-GovernanceToolkit.ps1 stellt die zentrale Bedienoberfläche für alle fachlichen Onboarding-, Discovery-,
    Reconciliation- und End-to-End-Operationen zwischen Master001 und Member-Tenants bereit. Jede gewählte Operation
    wird an das zugehörige fokussierte Operator-Skript weitergeleitet, das dieselben gemeinsamen Module unter
    GovernanceToolkit\ (AzureApiEngine-Integration, Mandantensitzungen, PIM/GDAP-Rollen, Templates, Beziehungen und
    Beendigungsschutz) verwendet. Mit -Action lässt sich jede Menüoption auch direkt nicht-interaktiv aufrufen.

.PARAMETER Action
    Optionaler historischer direkter Aktionswert (1 bis 11 oder Q) für einen nicht-interaktiven Einzellauf. Diese
    Kompatibilitätswerte sind absichtlich von den sichtbaren Zielmenüpositionen [1] bis [7] getrennt.

.PARAMETER GoverningTenantFqdn
    Optional vorab übergebener FQDN oder Tenant-GUID des Master001-Tenants; erspart die interaktive Rückfrage.

.PARAMETER GovernedTenantFqdn
    Optional vorab übergebener Member-FQDN (oder Liste für Stapeloperationen). Menüpunkt [2] akzeptiert höchstens einen
    Wert und darf ihn nicht gemeinsam mit -Prefix verwenden.

.PARAMETER ConfigurationPath
    Optional vorab übergebener Pfad zu governanceRelationships.json.

.PARAMETER Prefix
    Optionaler Gruppenpräfix-Filter (Bnk, Atr oder Rss) für Menüpunkt [2]. Darf nicht gemeinsam mit
    -GovernedTenantFqdn verwendet werden.

.PARAMETER RelationshipId
    Optionale Beziehungs-ID(s) für die historische Direktaktion 9 sowie als rein eingrenzender Filter der sichtbaren
    Option [6]; eine angegebene ID macht nie eine nicht qualifizierte Beziehung beendbar.

.PARAMETER RelationshipStatus
    Optionaler Statusfilter für die historischen direkten -Action-Werte 3 und 4: Active, Terminated oder All.
    Ohne Angabe verwendet die interaktive Menüauswahl den Standard Active.

.PARAMETER EngineModulePath
    Pfad zum bereitgestellten Modulordner der AzureApiEngine (Standard: Unterordner AzureApiEngine neben dem Skript).

.PARAMETER RoleActivationDurationHours
    Veralteter Kompatibilitätsparameter. Bei expliziter Übergabe wird ausschließlich 2 Stunden akzeptiert;
    die PIM-Aktivierung verwendet immer den zentralen Atruvia-Standard von genau zwei Stunden.

.PARAMETER RoleActivationJustification
    Begründungstext für eventuell erforderliche PIM-Selbstaktivierungen.

.PARAMETER RoleActivationTicketNumber
    Optionale Ticketnummer für PIM.

.PARAMETER RoleActivationTicketSystem
    Optionales Ticketsystem für PIM.

.PARAMETER RenewExpiringRole
    Erlaubt die Erneuerung bald ablaufender PIM-Rollen (< 15 Minuten).

.PARAMETER TimeoutMinutes
    Zeitlimit in Minuten (1 bis 240, Standard 10) je Propagations- und Aktivierungswarteschritt.

.PARAMETER LogPath
    Optionaler Pfad einer UTF-8-Klartext-Protokolldatei.

.PARAMETER Diagnostic
    Zeigt zusätzliche Diagnose-Detailzeilen gedämpft auf der Konsole an.

.OUTPUTS
    System.Object. Gibt die unveränderten Fachobjekte der jeweils ausgeführten Operation zurück.

.NOTES
    Das sichtbare Menü enthält [1] bis [7]; [1] bis [6] sind verfügbar, der geplante Eintrag [7] führt keine
    Fachoperation aus. Direkte -Action-Werte 3 bis 11 bleiben unverändert für Übergangskompatibilität erreichbar und
    entsprechen nicht den sichtbaren Menünummern (etwa -Action 6 Request-Erstellung, sichtbare Option [6] Bereinigung).
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter()]
    [string] $Action = '',

    [Parameter()]
    [string] $GoverningTenantFqdn = '',

    [Parameter()]
    [string[]] $GovernedTenantFqdn = @(),

    [Parameter()]
    [string] $ConfigurationPath = '',

    [Parameter()]
    [ValidateSet('', 'Bnk', 'Atr', 'Rss')]
    [string] $Prefix = '',

    [Parameter()]
    [string[]] $RelationshipId = @(),

    [Parameter()]
    [ValidateSet('', 'Active', 'Terminated', 'All')]
    [string] $RelationshipStatus = '',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $EngineModulePath = (Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine'),

    [Parameter()]
    [ValidateSet('', '2')]
    [string] $RoleActivationDurationHours = '',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $RoleActivationJustification = 'Automatisierter Governance-Handshake (Invoke-GovernanceHandshake.ps1)',

    [Parameter()]
    [string] $RoleActivationTicketNumber = '',

    [Parameter()]
    [string] $RoleActivationTicketSystem = '',

    [Parameter()]
    [switch] $RenewExpiringRole,

    [Parameter()]
    [ValidateRange(1, 240)]
    [int] $TimeoutMinutes = 10,

    [Parameter()]
    [string] $LogPath = '',

    [Parameter()]
    [switch] $Diagnostic
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Gemeinsame Module des Governance Relationship Toolkits laden
# ---------------------------------------------------------------------------

# Die gemeinsamen Module werden vor der Launcher-Orchestrierung geladen. PIM liest seine einzige fachliche Dauerquelle
# anschließend zentral aus Diagnostics.ps1; weder Console.ps1 noch der Launcher fragen eine Aktivierungsdauer ab.
$toolkitDirectory = Join-Path -Path $PSScriptRoot -ChildPath 'GovernanceToolkit'
foreach ($moduleFile in @('Diagnostics.ps1', 'Console.ps1', 'Engine.ps1', 'Authentication.ps1', 'Pim.ps1', 'Templates.ps1', 'Relationships.ps1', 'Termination.ps1')) {
    . (Join-Path -Path $toolkitDirectory -ChildPath $moduleFile)
}

# ---------------------------------------------------------------------------
# Routing- und Menüsteuerungsfunktionen
# ---------------------------------------------------------------------------

function Invoke-GovernanceToolkitScript {
    <#
    .SYNOPSIS
    Ruft ein fokussiertes Operator-Skript im Verzeichnis governanceRelationships mit sauberem Parameter-Splatting auf.

    .DESCRIPTION
    Diese interne Weiterleitungsfunktion führt das vom Menüpunkt gewählte Operator-Skript aus und reicht gemeinsame
    Optionen (EngineModulePath, PIM-Parameter, Timeout, LogPath, Diagnostic sowie bei zustandsändernden Skripten
    -WhatIf und -Confirm:$false) verlustfrei weiter. Sie ruft selbst weder AzureApiEngine noch Microsoft Graph auf; die
    Authentifizierung an Master001 bzw. Member erfolgt im aufgerufenen Fachskript.

    .PARAMETER ScriptName
    Dateiname des Zielskripts im selben Verzeichnis (z. B. Get-GovernanceTemplate.ps1).

    .PARAMETER Parameters
    Fachspezifische Parameter für das Zielskript als Hashtable.

    .PARAMETER SupportsStateChange
    Gibt an, ob das Zielskript zustandsändernd ist und daher -WhatIf sowie -Confirm:$false entgegennimmt.

    .OUTPUTS
    System.Object. Das unveränderte Rückgabeergebnis des aufgerufenen Operator-Skripts.

    .NOTES
    Zentrale Aufrufstelle, damit Pester-Tests Menü-Routing und Parameter-Forwarding ohne Live-Zugriff prüfen können.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $ScriptName,

        [hashtable] $Parameters = @{},

        [switch] $SupportsStateChange
    )

    $scriptPath = Join-Path -Path $PSScriptRoot -ChildPath $ScriptName

    if ($SupportsStateChange) {
        if ($WhatIfPreference) {
            $Parameters['WhatIf'] = $true
        }

        if ($ConfirmPreference -eq 'None') {
            $Parameters['Confirm'] = $false
        }
    }

    & $scriptPath @Parameters
}

function Get-GovernanceFailedMemberResult {
    <#
    .SYNOPSIS
    Ermittelt aus gemischter Operatorausgabe ausschließlich strukturierte fehlgeschlagene Member-Ergebnisse.

    .DESCRIPTION
    Diese rein lesende Klassifizierungsfunktion wird in der Member-Dispatcher- und der Launcher-Nachverarbeitung
    verwendet. Toolkit-Operationen liefern unterschiedliche Geschäftsobjekte: Templates, Beziehungen und
    Beendigungskandidaten besitzen nicht zwingend eine Status-Eigenschaft, während End-to-End-, Request-,
    Beendigungs- und Onboarding-Abläufe Member-Ergebnisse mit Member oder MemberTenantFqdn sowie Status zurückgeben.
    Der neue Vergleichsvertrag verwendet zusätzlich AssessmentState. Die Funktion prüft deshalb beide möglichen
    Memberfelder sowie Status oder AssessmentState ausdrücklich, bevor Failed gelesen wird.
    Operationserläuterungen und ErrorRecords bleiben getrennt im Diagnosespeicher; die Funktion verändert weder
    Ausgabeobjekte noch Tenant-Zustand und ruft Microsoft Graph nicht auf.

    .PARAMETER Output
    Beliebige, eventuell null oder leere Ausgabe eines fokussierten Operator-Skripts.

    .OUTPUTS
    System.Object. Nur Eingabeobjekte mit Member und Status = Failed beziehungsweise AssessmentState = Failed; rohe
    Geschäftsobjekte werden nicht verändert oder mit künstlichen Status-Eigenschaften ergänzt.

    .NOTES
    Member oder MemberTenantFqdn und Status beziehungsweise AssessmentState bilden die gemeinsamen Marker der
    strukturierten Member-Ergebnisschemata.
    #>
    param(
        [AllowNull()]
        [object[]] $Output = @()
    )

    # Geschäftsobjekte dürfen kein Status-Feld besitzen; Status wird erst nach den vorhandenen Schemenmerkmalen gelesen.
    foreach ($outputItem in @($Output)) {
        if ($null -eq $outputItem) {
            continue
        }

        $memberProperty = $outputItem.PSObject.Properties['Member']

        if ($null -eq $memberProperty) {
            $memberProperty = $outputItem.PSObject.Properties['MemberTenantFqdn']
        }

        $statusProperty = $outputItem.PSObject.Properties['Status']
        $assessmentStateProperty = $outputItem.PSObject.Properties['AssessmentState']

        if (
            $null -eq $memberProperty -or
            ($null -eq $statusProperty -and $null -eq $assessmentStateProperty)
        ) {
            continue
        }

        $failedByStatus = $null -ne $statusProperty -and [string] $statusProperty.Value -eq 'Failed'
        $failedByAssessment = $null -ne $assessmentStateProperty -and
            [string] $assessmentStateProperty.Value -eq 'Failed'

        if ($failedByStatus -or $failedByAssessment) {
            $outputItem
        }
    }
}

function Invoke-GovernanceToolkitMemberScript {
    <#
    .SYNOPSIS
    Führt eine Member-bezogene Operatoraktion nacheinander für die ausgewählten konfigurierten Member aus.

    .DESCRIPTION
    Diese Dispatcher-Hilfsfunktion wird von Menüoperationen verwendet, die pro ausgewähltem Member ein fokussiertes
    Skript ausführen. MemberSessionRequired kennzeichnet Annahme, Beenden und End-to-End als Vorgänge mit zusätzlicher
    Member-Anmeldung; reine Master-only-Abgleiche und Kandidatensuchen verwenden dieselbe Sequenzierung ohne diese
    Kennzeichnung. Vor jedem Aufruf wird eine deutsche Fortschrittszeile ausgegeben, das bestehende Skript erhält genau
    einen Member und ein Authentifizierungs- oder Verarbeitungsfehler bleibt auf diesen Member begrenzt. Der Dispatcher
    authentifiziert nie selbst und ruft keine Microsoft-Graph-Ressource direkt auf.

    .PARAMETER ScriptName
    Dateiname des fokussierten Operator-Skripts.

    .PARAMETER SelectedMember
    Bereits gegen die Startup-Konfiguration validierte Member-FQDN-Zeichenfolgen.

    .PARAMETER Parameters
    Gemeinsame und operationsspezifische Parameter für den jeweiligen Skriptaufruf.

    .PARAMETER SupportsStateChange
    Gibt an, dass -WhatIf/-Confirm an das Zielskript weitergereicht werden.

    .PARAMETER MemberSessionRequired
    Kennzeichnet Operationen, die vor dem Fachskript tatsächlich eine Member-Anmeldung öffnen. Reine Master-only-
    Operationen verwenden die gleiche sequenzielle Member-Verarbeitung, zeigen aber eine neutrale Fortschrittszeile.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für die D/R/H-Fehlerauswahl in Offline-Pester-Tests.

    .OUTPUTS
    System.Object[]. Ergebnisobjekte der erfolgreichen Teilaufrufe. Ein nicht wiederholter Fehler kehrt nach [H] zum
    Hauptmenü zurück; in nicht interaktiven Sitzungen wird der originale ErrorRecord weitergereicht.

    .NOTES
    Nutzt die bereits authentifizierte Master-Sitzung; eine eventuell erforderliche Member-Sitzung wird ausschließlich
    durch das jeweilige Fachskript angelegt. Die Auswahl liefert FQDN-Zeichenfolgen statt vollständiger
    Konfigurationsobjekte oder Tenant-IDs; je Teilaufruf wird deshalb genau eine dieser Zeichenfolgen weitergereicht.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $ScriptName,

        [Parameter(Mandatory)]
        [string[]] $SelectedMember,

        [Parameter(Mandatory)]
        [hashtable] $Parameters,

        [switch] $SupportsStateChange,

        [switch] $MemberSessionRequired,

        [AllowNull()]
        [object] $HostUi = $null
    )

    $members = @($SelectedMember)
    $position = 0

    foreach ($memberFqdn in $members) {
        # Die Konfigurationsprüfung liefert bereits den FQDN als Zeichenfolge. Vollständiges Member-Objekt, FQDN und
        # Tenant-ID müssen getrennt bleiben; ein komplexes Objekt darf nie in GovernedTenantFqdn eingebunden werden.
        if ($memberFqdn -isnot [string] -or [string]::IsNullOrWhiteSpace($memberFqdn)) {
            throw 'Der ausgewählte Member enthält keinen eindeutigen, nicht leeren FQDN.'
        }

        $selectedMemberFqdn = $memberFqdn.Trim()
        $position++
        $progressText = if ($MemberSessionRequired) {
            "Authentifizierung für ${selectedMemberFqdn}..."
        }
        else {
            "Verarbeitung von ${selectedMemberFqdn}..."
        }
        # In der kompakten Option-[1]-Ausführung ersetzt der ONBOARDING-Kopf die Fortschrittszeile; sie bleibt im Protokoll.
        Write-Log -Symbol Info -LogOnly:$script:CompactOnboardingConsole -Message "[$position/$($members.Count)] $progressText"

        $memberParameters = @{}

        foreach ($key in $Parameters.Keys) {
            $memberParameters[$key] = $Parameters[$key]
        }

        # Skalar binden: Approve- und Remove-Skripte erwarten [string] GovernedTenantFqdn. Ein Array mit einem Element
        # ist für PowerShell weiterhin System.Object[] und kann nicht zuverlässig in diesen Parameter transformiert werden.
        $memberParameters.GovernedTenantFqdn = $selectedMemberFqdn

        while ($true) {
            Clear-GovernanceOperationError -Tenant $selectedMemberFqdn

            try {
                $memberOutput = @(
                    Invoke-GovernanceToolkitScript -ScriptName $ScriptName -Parameters $memberParameters -SupportsStateChange:$SupportsStateChange
                )
                # Rohobjekte einzelner Fachoperationen von strukturierten Member-Fehlerergebnissen trennen.
                $failedOutput = @(Get-GovernanceFailedMemberResult -Output $memberOutput)
                $registeredError = Get-GovernanceOperationError -Tenant $selectedMemberFqdn

                # Failed-Ergebnisobjekte behalten ihr vorhandenes Schema; der ErrorRecord kommt aus dem privaten Diagnosespeicher.
                if ($failedOutput.Count -gt 0 -and $null -ne $registeredError) {
                    $diagnosticRecord = New-GovernanceDiagnosticRecord -ErrorRecord $registeredError -Operation "Member '$selectedMemberFqdn' verarbeiten" -BusinessStep $ScriptName -Tenant $selectedMemberFqdn
                    $decision = Invoke-GovernanceErrorDecision -DiagnosticRecord $diagnosticRecord -HostUi $HostUi

                    if ($decision -eq 'Retry') {
                        continue
                    }

                    if ($decision -eq 'ReturnToMenu') {
                        $registeredError.Exception.Data['GovernanceToolkitReturnToMenu'] = $true
                        throw $registeredError
                    }
                }

                foreach ($outputItem in $memberOutput) {
                    $outputItem
                }
                break
            }
            catch {
                $caughtError = $_
                $diagnosticRecord = New-GovernanceDiagnosticRecord -ErrorRecord $caughtError -Operation "Member '$selectedMemberFqdn' verarbeiten" -BusinessStep $ScriptName -Tenant $selectedMemberFqdn
                $decision = Invoke-GovernanceErrorDecision -DiagnosticRecord $diagnosticRecord -HostUi $HostUi

                if ($decision -eq 'Retry') {
                    continue
                }

                if ($decision -eq 'ReturnToMenu') {
                    $caughtError.Exception.Data['GovernanceToolkitReturnToMenu'] = $true
                    throw $caughtError
                }
            }
        }
    }
}

function Get-GovernanceToolkitOperationIdentity {
    <#
    .SYNOPSIS
    Liefert Vorgangsnamen und Geschäftsschritt für die Fehlerdiagnose einer Toolkit-Menüauswahl.

    .DESCRIPTION
    Diese rein rechnerische Zuordnungsfunktion wird im Catch-Pfad nach einer fehlgeschlagenen Menüoperation aufgerufen.
    Sie übersetzt die Auswahl [1] bis [11] in kurze technische und fachliche Bezeichnungen für
    New-GovernanceDiagnosticRecord. Sie liest oder verändert keinen Tenant-Zustand, ruft Microsoft Graph nicht auf und
    löst bei unbekannter Auswahl keinen Seiteneffekt aus.

    .PARAMETER Selection
    Die Menüauswahl [1] bis [11].

    .OUTPUTS
    PSCustomObject mit Operation und BusinessStep für Diagnosezwecke sowie DisplayName und ResultLabel für die
    interaktive Abschlussanzeige.

    .NOTES
    Fehlt eine Zuordnung, liefert die Funktion neutrale Labels mit der ausgewählten Nummer.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Selection
    )

    $mapping = @{
        '1'  = [pscustomobject]@{ Operation = 'Member-Tenant initial onboarden'; BusinessStep = 'Initiale Governance-Drei-Wege-Onboardings ausführen'; DisplayName = 'Member-Tenants onboarden'; ResultLabel = 'Ausgewählte Member' }
        '2'  = [pscustomobject]@{ Operation = 'Governance-Templates lesen'; BusinessStep = 'Policy Templates in Master001 ermitteln'; DisplayName = 'Governance Policy Templates anzeigen'; ResultLabel = 'Angezeigte Templates' }
        '3'  = [pscustomobject]@{ Operation = 'Governance-Beziehungen lesen'; BusinessStep = 'Beziehungen in Master001 inventarisieren'; DisplayName = 'Governance-Beziehungen anzeigen'; ResultLabel = 'Angezeigte Beziehungen' }
        '4'  = [pscustomobject]@{ Operation = 'Member-Beziehungen lesen'; BusinessStep = 'Beziehungen eines Members ermitteln'; DisplayName = 'Governance-Beziehungen für Member anzeigen'; ResultLabel = 'Angezeigte Ergebnisse' }
        '5'  = [pscustomobject]@{ Operation = 'Templates und Beziehungen vergleichen'; BusinessStep = 'Governance-Soll-Ist-Abgleich erstellen'; DisplayName = 'Templates und Beziehungen abgleichen'; ResultLabel = 'Verarbeitete Member' }
        '6'  = [pscustomobject]@{ Operation = 'Governance-Requests anlegen'; BusinessStep = 'Missing- und Stale-Templates anfordern'; DisplayName = 'Governance-Requests anlegen'; ResultLabel = 'Verarbeitete Member' }
        '7'  = [pscustomobject]@{ Operation = 'Governance-Requests annehmen'; BusinessStep = 'Offene Requests annehmen und verifizieren'; DisplayName = 'Governance-Requests annehmen und prüfen'; ResultLabel = 'Requests gefunden' }
        '8'  = [pscustomobject]@{ Operation = 'Beziehungskandidaten suchen'; BusinessStep = 'Verwaiste oder leere Beziehungen ermitteln'; DisplayName = 'Verwaiste oder leere Beziehungen suchen'; ResultLabel = 'Gefundene Kandidaten' }
        '9'  = [pscustomobject]@{ Operation = 'Governance-Beziehungskandidaten beenden'; BusinessStep = 'Orphan- oder Empty-Kandidaten einzeln bestätigen und beenden'; DisplayName = 'Verwaiste oder leere Governance-Beziehungen beenden'; ResultLabel = 'Verarbeitete Member' }
        '10' = [pscustomobject]@{ Operation = 'Member vollständig reconciliieren'; BusinessStep = 'Komplette Governance-Reconciliation für einen Member ausführen'; DisplayName = 'Einen Member vollständig abgleichen'; ResultLabel = 'Verarbeitete Member' }
        '11' = [pscustomobject]@{ Operation = 'Alle Member reconciliieren'; BusinessStep = 'Komplette Governance-Reconciliation für alle Member ausführen'; DisplayName = 'Alle konfigurierten Member vollständig abgleichen'; ResultLabel = 'Verarbeitete Member' }
    }

    $normalized = $Selection.Trim()

    if ($mapping.ContainsKey($normalized)) {
        return $mapping[$normalized]
    }

    return [pscustomobject]@{
        Operation    = "Menüoperation $normalized"
        BusinessStep = 'Governance Relationship Toolkit'
        DisplayName  = "Menüoperation $normalized"
        ResultLabel  = 'Angezeigte Ergebnisse'
    }
}

function Get-GovernanceCandidateTerminationCompletionSummary {
    <#
    .SYNOPSIS
    Erzeugt aus dem unveränderten Option-[9]-Ergebnis getrennte Abschlusszähler für Member, Kandidaten und Beendigungen.

    .DESCRIPTION
    Diese rein darstellende Hilfsfunktion wird nur für Remove-GovernanceRelationshipCandidate.ps1 aufgerufen. Sie liest
    explizit die dokumentierten Felder Terminated, Failed, Skipped, Declined und Message. Der Member-Zähler bezeichnet
    die Anzahl verarbeiteter Member und wird niemals als Anzahl beendeter Beziehungen ausgegeben. Kandidaten-,
    Übersprungs-, Ablehnungs-, Erfolgs- und Fehlerzahlen bleiben getrennt. Bei unbekannter Kandidatenanzahl, etwa unter
    -WhatIf, wird die Kandidatenzeile weggelassen statt erfunden. Das Ergebnisobjekt wird weder erweitert noch verändert.

    .PARAMETER Output
    Bereits zurückgegebene Remove-GovernanceRelationshipCandidate-Ergebnisobjekte.

    .PARAMETER RelationshipIdSupplied
    Kennzeichnet eine optionale Eingrenzung auf bestimmte Kandidaten-IDs. In diesem Fall wird eine aus den Partitionen
    abgeleitete Gesamtkandidatensumme nur gezeigt, wenn die Ergebnisse tatsächlich Kandidaten ausweisen.

    .OUTPUTS
    PSCustomObject-Elemente mit Label und Count für Show-GovernanceOperationCompletion.

    .NOTES
    Diese Funktion ruft keine Graph- oder Geschäftslogik auf und verändert insbesondere nicht das öffentliche Ergebnis-Schema.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Output = @(),

        [switch] $RelationshipIdSupplied
    )

    $items = @($Output | Where-Object { $null -ne $_ })
    $terminated = 0
    $failed = 0
    $skipped = 0
    $declined = 0
    $explicitNoCandidate = $false

    foreach ($item in $items) {
        $terminated += [int] (Get-SafeProperty -InputObject $item -Name 'Terminated' -Default 0)
        $failed += @(Get-SafeArray -InputObject $item -Name 'Failed').Count
        $skipped += [int] (Get-SafeProperty -InputObject $item -Name 'Skipped' -Default 0)
        $declined += [int] (Get-SafeProperty -InputObject $item -Name 'Declined' -Default 0)

        $message = [string] (Get-SafeProperty -InputObject $item -Name 'Message' -Default '')

        if ($message -like 'Keine verwaisten (Orphan) oder leeren (Empty) Beziehungen zum Beenden vorhanden.*') {
            $explicitNoCandidate = $true
        }
    }

    $summary = [System.Collections.Generic.List[object]]::new()
    $summary.Add([pscustomobject]@{ Label = 'Verarbeitete Member'; Count = $items.Count })
    $candidateCount = $terminated + $failed + $skipped + $declined

    # Eine Kandidatensumme nur bei eindeutiger leerer Menge oder mindestens einem tatsächlich berichteten Kandidaten
    # ausgeben. Unbekannte -WhatIf-/Voraussetzungsfälle werden nicht als null Kandidaten interpretiert.
    if ($candidateCount -gt 0 -and -not $RelationshipIdSupplied) {
        $summary.Add([pscustomobject]@{ Label = 'Gefundene Kandidaten'; Count = $candidateCount })
    }
    elseif (($explicitNoCandidate -or $items.Count -eq 0) -and $candidateCount -eq 0) {
        $summary.Add([pscustomobject]@{ Label = 'Gefundene Kandidaten'; Count = 0 })
    }

    $summary.Add([pscustomobject]@{ Label = 'Beendete Beziehungen'; Count = $terminated })

    if ($skipped -gt 0) {
        $summary.Add([pscustomobject]@{ Label = 'Übersprungene Kandidaten'; Count = $skipped })
    }

    if ($declined -gt 0) {
        $summary.Add([pscustomobject]@{ Label = 'Abgelehnte Kandidaten'; Count = $declined })
    }

    if ($failed -gt 0) {
        $summary.Add([pscustomobject]@{ Label = 'Fehlgeschlagene Beendigungen'; Count = $failed })
    }

    return $summary.ToArray()
}

function Initialize-GovernanceToolkitContext {
    <#
    .SYNOPSIS
    Authentifiziert Master001, ermittelt die benötigte Rolle und aktiviert sie nur bei tatsächlichem PIM-Bedarf.

    .DESCRIPTION
    Diese Startup-Orchestrierungsfunktion wird vor dem ersten Menüanzeigen aufgerufen. Sie normiert den Konfigurationspfad,
    validiert die Zugehörigkeit zu GoverningTenantFqdn, lädt die AzureApiEngine, löst die Tenant-ID auf, erstellt genau
    eine Master-Sitzung, authentifiziert mit Connect-GovernanceTenant und ermittelt über Initialize-GovernanceRole die
    aktive, berechtigte oder fallbackfähige Rolle. Jede tatsächlich erforderliche Aktivierung oder ausdrücklich
    freigegebene Erneuerung verwendet unverändert den zentralen Atruvia-Standard von 120 Minuten; eine Dauerabfrage
    existiert nicht. Anschließend liest die Funktion die konfigurierte Member-Liste. Die Tokens verbleiben in
    AzureApiEngine und im Speicher; Master001 wird nicht erneut angemeldet.
    Bei jedem Fehler wird eine bereits gestartete Engine freigegeben und der bestehende ErrorRecord weitergereicht.

    .PARAMETER GoverningTenantFqdn
    Der primäre Domänenname oder die Tenant-GUID des Master001-Tenants.

    .PARAMETER ConfigurationPath
    Pfad zur governanceRelationships.json oder zum Verzeichnis, das diese Datei enthält.

    .PARAMETER RoleActivationDurationHours
    Veralteter Kompatibilitätsparameter. Bei expliziter Übergabe wird ausschließlich 2 Stunden akzeptiert;
    die PIM-Aktivierung verwendet immer den zentralen Atruvia-Standard von genau zwei Stunden.
    .PARAMETER DurationWasSupplied
    Kennzeichnet, dass der Operator den Stundenwert auf der Kommandozeile übergeben hat.

    .PARAMETER CommonOptions
    Gemeinsame Engine-, PIM-, Timeout-, Log- und Diagnoseoptionen.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für bestehende Startup- und Fehlerdialoge in Offline-Tests.

    .OUTPUTS
    PSCustomObject mit GoverningTenantFqdn, ConfigurationPath, Engine, MasterSession, MasterAccount, ConfiguredMembers,
    ConfiguredMemberMetadata,
    ActiveRoleName, ActiveRoleAssignmentType, ActiveRoleStartUtc, ActiveRoleExpirationUtc,
    RoleActivationDurationHours, RoleActivationDurationMinutes, RoleActivationDurationWasSupplied,
    ActiveRoles, GovernanceRoleIds, MemberAuthenticationContexts und OperationErrorRecords.

    .NOTES
    Führt Microsoft Graph nur über den bestehenden authentifizierten AzureApiEngine-Transport aus; keine alternative Anmeldung.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $ConfigurationPath,

        [ValidateSet('', '2')]
        [string] $RoleActivationDurationHours = '',

        [switch] $DurationWasSupplied,

        [Parameter(Mandatory)]
        [hashtable] $CommonOptions,

        [AllowNull()]
        [object] $HostUi = $null
    )

    if (-not (Test-TenantIdentifier -Value $GoverningTenantFqdn)) {
        throw "Ungültiger Tenant-Bezeichner '$GoverningTenantFqdn'; erwartet wird ein FQDN oder eine Tenant-GUID."
    }

    # Lokale Konfiguration vor jeder Anmeldung vollständig validieren; Verzeichnisparameter normalisieren.
    $configurationFilePath = Resolve-GovernanceConfigurationFilePath -ConfigurationPath $ConfigurationPath
    $null = Read-GovernanceConfiguration -ConfigurationPath $configurationFilePath -GoverningTenantFqdn $GoverningTenantFqdn
    $durationWasSuppliedResolved = [bool] $DurationWasSupplied -or
        -not [string]::IsNullOrWhiteSpace([string] $RoleActivationDurationHours)
    Reset-GovernanceRunState
    Import-GovernanceEngine -Path $CommonOptions.EngineModulePath

    $engine = $null

    try {
        # Tenant-ID vor Anmeldung auflösen und eine einzige Engine-Instanz für den kompletten Toolkit-Lauf starten.
        $masterTenantId = Resolve-GovernanceTenantId -Tenant $GoverningTenantFqdn

        if (-not $masterTenantId) {
            throw (
                "Die Tenant-ID des Masters '$GoverningTenantFqdn' konnte nicht ermittelt werden " +
                '(FQDN prüfen oder login.microsoftonline.com nicht erreichbar).'
            )
        }

        $engine = New-GovernanceEngine
        $sessionParameters = @{
            Kind           = 'Master'
            Engine         = $engine
            TenantFqdn     = $GoverningTenantFqdn
            TenantId       = $masterTenantId
            RequiredScopes = $script:MasterRequiredScopes
        }
        $masterSession = New-GovernanceSession @sessionParameters
        $timeoutSeconds = [int] $CommonOptions.TimeoutMinutes * 60
        $roleParameters = @{
            Session                  = $masterSession
            Justification            = [string] $CommonOptions.RoleActivationJustification
            TicketNumber             = [string] $CommonOptions.RoleActivationTicketNumber
            TicketSystem             = [string] $CommonOptions.RoleActivationTicketSystem
            RenewExpiringRole        = [bool] $CommonOptions.RenewExpiringRole
            ActivationTimeoutSeconds = [Math]::Min(120, $timeoutSeconds)
        }

        # Master001 zuerst authentifizieren und Rollen prüfen; PIM verwendet bei Bedarf immer den Atruvia-Standard.
        Use-GovernanceSession -Session $masterSession -ScriptBlock {
            $null = Connect-GovernanceTenant -Session $masterSession
            $null = Initialize-GovernanceRole @roleParameters
        }

        if ($masterSession.RoleSkippedByWhatIf -or
            -not [bool] (Get-SafeProperty -InputObject $masterSession -Name 'RoleReady' -Default $false)) {
            throw (
                "Die erforderliche Master-Rolle in '$GoverningTenantFqdn' ist nicht aktiv bereitgestellt. " +
                'Der Menüablauf wurde nicht geöffnet.'
            )
        }

        # Erst nach erfolgreicher Master-Authentifizierung die vollständig deduplizierten Member-Metadaten festhalten.
        $configuredMemberParameters = @{
            ConfigurationPath   = $configurationFilePath
            GoverningTenantFqdn = $GoverningTenantFqdn
        }
        $configuredMemberMetadata = @(Get-GovernanceConfiguredMemberMetadata @configuredMemberParameters)
        $configuredMembers = @(
            $configuredMemberMetadata | ForEach-Object { [string] $_.MemberTenantFqdn }
        )

        return [pscustomobject]@{
            GoverningTenantFqdn       = $GoverningTenantFqdn
            ConfigurationPath         = $configurationFilePath
            Engine                    = $engine
            EngineModulePath          = [string] $CommonOptions.EngineModulePath
            MasterSession             = $masterSession
            MasterAccount             = [string] $masterSession.Account
            MasterSignInCount         = [int] $masterSession.SignInCount
            ConfiguredMembers         = $configuredMembers
            ConfiguredMemberMetadata  = $configuredMemberMetadata
            ActiveRoleName                = [string] $masterSession.RoleName
            ActiveRoleAssignmentType      = [string] $masterSession.RoleAssignmentType
            ActiveRoleStartUtc            = $masterSession.RoleStartUtc
            ActiveRoleExpirationUtc       = $masterSession.RoleEndUtc
            RoleActivationDurationHours   = [int] ($script:GovernanceRoleActivationDurationMinutes / 60)
            RoleActivationDurationMinutes = [int] $script:GovernanceRoleActivationDurationMinutes
            RoleActivationDurationWasSupplied = [bool] $durationWasSuppliedResolved
            ActiveRoles               = @(Get-SafeArray -InputObject $masterSession -Name 'RoleAssignments')
            GovernanceRoleIds         = $script:GovernanceRoleIds.Clone()
            MemberAuthenticationContexts = @{}
            OperationErrorRecords         = @{}
        }
    }
    catch {
        Stop-GovernanceEngine -Engine $engine
        throw
    }
}

function Stop-GovernanceToolkitContext {
    <#
    .SYNOPSIS
    Beendet den persistenten Toolkit-Lauf und gibt die gemeinsam genutzte AzureApiEngine frei.

    .DESCRIPTION
    Diese Aufräumfunktion wird erst beim Verlassen des interaktiven Toolkits oder nach einem finalen -Action-Lauf
    aufgerufen. Sie entfernt den globalen Startup-Kontext und stoppt die einzige Engine-Instanz dieses Laufs. Sie ruft
    keine Microsoft-Graph-Ressource auf und verändert keinen Tenant-Zustand.

    .PARAMETER SessionContext
    Der optionale Toolkit-Kontext aus Initialize-GovernanceToolkitContext.

    .OUTPUTS
    Kein Rückgabewert. Entfernt In-Memory-Tokens durch Stop-GovernanceEngine.

    .NOTES
    Darf im finally-Block auch mit $null aufgerufen werden.
    #>
    param(
        [AllowNull()]
        [object] $SessionContext = $null
    )

    Remove-Variable -Name GovernanceToolkitSessionContext -Scope Global -ErrorAction SilentlyContinue

    if ($null -ne $SessionContext) {
        Stop-GovernanceEngine -Engine $SessionContext.Engine
    }
}

function Select-GovernanceToolkitMember {
    <#
    .SYNOPSIS
    Wählt einen konfigurierten Member-FQDN oder alle geladenen Member nach einmaliger deutscher Operator-Eingabe aus.

    .DESCRIPTION
    Diese lokale Auswahlfunktion wird nur vor Mitglied-bezogenen Menüoperationen aufgerufen. Ist bereits ein FQDN
    übergeben, prüft sie ihn gegen die Startup-Konfiguration ohne weitere Eingabe. Andernfalls zeigt sie die bestätigte
    deutsche Mehrzweckaufforderung mit sichtbarem [Enter]-Hinweis an: Enter wählt alle konfigurierten Member; ein FQDN
    wählt genau diesen.
    Sie authentifiziert noch nicht und ruft keine Microsoft-Graph-Ressource auf, sodass Discovery-only Vorgänge die
    Member-Anmeldung nicht unnötig auslösen.

    .PARAMETER ConfiguredMember
    Die unveränderliche, beim Startup geladene Member-FQDN-Liste.

    .PARAMETER RequestedMember
    Optional bereits übergebene Member-FQDNs.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für Offline-Pester-Tests.

    .OUTPUTS
    System.String[]. Die ausgewählte Member-Liste (ein Element oder alle konfigurierten Member).

    .NOTES
    Eine unbekannte Eingabe wird mit der geladenen Konfiguration abgeglichen und niemals als neuer Tenant geraten.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $ConfiguredMember,

        [string[]] $RequestedMember = @(),

        [AllowNull()]
        [object] $HostUi = $null
    )

    $configured = @($ConfiguredMember | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $requested = @($RequestedMember | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() })
    $entered = ''

    if ($requested.Count -gt 0) {
        $selected = $requested
    }
    else {
        if ($null -eq $HostUi -and -not (Test-InteractiveHost)) {
            $entered = ''
        }
        else {
            Write-Log -Message 'Member-Tenant-FQDN eingeben.' -ConsoleLine @(New-ConsoleSegment -Text 'Member-Tenant-FQDN eingeben.')
            Write-Log -Message 'Mit [Enter] werden alle konfigurierten Member verarbeitet:' -ConsoleLine @(
                New-ConsoleSegment -Text 'Mit [Enter] werden alle konfigurierten Member verarbeitet:'
            )
            Write-Log -Message '' -ConsoleLine @(New-ConsoleSegment -Text '')
            Write-Log -Message 'Member-Tenant-FQDN:' -ConsoleLine @(New-ConsoleSegment -Text 'Member-Tenant-FQDN:')
            $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }
            $entered = if ($null -eq ($rawEntered = $ui.ReadLine())) { '' } else { ([string] $rawEntered).Trim() }
        }

        # Enter ohne FQDN verarbeitet bewusst alle konfigurierten Member; andere Eingaben werden vor dem Vorgang validiert.
        if ([string]::IsNullOrWhiteSpace($entered)) {
            Write-Log -Symbol Info -Message (
                'Kein Member-Tenant-FQDN angegeben. ' +
                "Alle $($configured.Count) konfigurierten Member werden verarbeitet."
            )
            $selected = $configured
        }
        else {
            $selected = @($entered)
        }
    }

    # Jeden ausgewählten FQDN ausschließlich gegen die beim Startup geladene Konfiguration verifizieren.
    $validated = [System.Collections.Generic.List[string]]::new()

    foreach ($memberFqdn in @($selected)) {
        $match = $configured |
            Where-Object { [string]::Equals($_, $memberFqdn, [System.StringComparison]::OrdinalIgnoreCase) } |
            Select-Object -First 1

        if ($null -eq $match) {
            throw "Der Member '$memberFqdn' steht nicht in der geladenen Konfiguration."
        }

        if (-not $validated.Contains([string] $match)) {
            $validated.Add([string] $match)
        }
    }

    return $validated.ToArray()
}

function Invoke-GovernanceToolkitSelection {
    <#
    .SYNOPSIS
    Ordnet historische direkte -Action-Werte ([1] bis [11] oder [Q]) unverändert auf Fachoperationen ab.

    .DESCRIPTION
    Diese Kompatibilitäts-Dispatcher-Funktion bewahrt die bisherigen direkten -Action-Semantiken. Sie wird außerdem
    ausschließlich für die bereits freigegebenen sichtbaren Operationen [1] und [2] verwendet. Für sichtbare geplante
    [3] bis [7] ist stattdessen Invoke-GovernanceInteractiveMenuSelection zuständig, das kein Legacy-Skript aufruft.
    Bei Auswahl Q kehrt die Funktion sofort zurück. Ungültige Eingaben lösen keinen Tenant-Aufruf aus.

    .PARAMETER Selection
    Historischer direkter -Action-Wert ('1' bis '11') oder 'Q' zum Beenden.

    .PARAMETER MasterFqdn
    Optional vorab bekannter FQDN von Master001.

    .PARAMETER MemberFqdn
    Optional vorab bekannte Member-FQDNs.

    .PARAMETER ConfigPath
    Optional vorab bekannter Pfad zu governanceRelationships.json.

    .PARAMETER TemplatePrefix
    Optionaler Präfix-Filter (Bnk, Atr, Rss) für Menüpunkt [2].

    .PARAMETER TemplateScope
    Umfang der Template-Ansicht von Menüpunkt [2]: Managed (Standard, wie bisher nur verwaltete Templates) oder All
    (vollständiges Inventar). Der sichtbare interaktive Menüpunkt [2] übergibt All; der historische -Action 2 bleibt Managed.

    .PARAMETER TargetRelationshipId
        Optionale Beziehungs-ID(s) für den historischen direkten -Action 9.

    .PARAMETER RelationshipStatus
    Optionaler vorab gesetzter Beziehungsfilter Active, Terminated oder All.

    .PARAMETER CommonOptions
    Gemeinsame Engine-, PIM-, Timeout-, Log- und Diagnoseparameter für alle Zielskripte.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für deterministische Offline-Tests interaktiver Eingaben.

    .OUTPUTS
    PSCustomObject mit Quit (bool), Handled (bool) und Output (Ergebnisobjekte der Fachoperation).

    .NOTES
    Diese Nummerierung ist kein Abbild des neuen sichtbaren Zielmenüs, sondern der bestehende Direktverträglichkeitspfad.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Selection,

        [string] $MasterFqdn = '',

        [string[]] $MemberFqdn = @(),

        [string] $ConfigPath = '',

        [string] $TemplatePrefix = '',

        [ValidateSet('Managed', 'All')]
        [string] $TemplateScope = 'Managed',

        [string[]] $TargetRelationshipId = @(),

        [ValidateSet('', 'Active', 'Terminated', 'All')]
        [string] $RelationshipStatus = '',

        [Parameter(Mandatory)]
        [hashtable] $CommonOptions,

        [AllowNull()]
        [object] $HostUi = $null
    )

    $choice = $Selection.Trim().ToUpperInvariant()

    if ($choice -eq 'Q') {
        return [pscustomobject]@{ Quit = $true; Handled = $true; Completed = $false; Output = @() }
    }

    if ($choice -notin @('1', '2', '3', '4', '5', '6', '7', '8', '9', '10', '11')) {
        Write-Log -Level WARN -Message "Ungültige Menüauswahl '$Selection'. Bitte eine Zahl von 1 bis 11 oder Q eingeben."
        return [pscustomobject]@{ Quit = $false; Handled = $false; Completed = $false; Output = @() }
    }

    # Gemeinsame Basisparameter klonen. Nach dem Toolkit-Start kommen Master, Konfiguration, PIM-Dauer und Member
    # ausschließlich aus dem bereits authentifizierten Kontext; direkte Unit-/Hilfsaufrufe behalten den Altpfad.
    $callParams = @{}

    foreach ($key in $CommonOptions.Keys) {
        $callParams[$key] = $CommonOptions[$key]
    }

    $sessionContext = Get-GovernanceToolkitSessionContext -GoverningTenantFqdn $MasterFqdn
    $resolvedMaster = if ($null -ne $sessionContext) {
        [string] $sessionContext.GoverningTenantFqdn
    }
    else {
        Read-GovernanceOperatorInput -Prompt 'Master-Tenant FQDN (Master001)' -ParameterName 'GoverningTenantFqdn' -CurrentValue $MasterFqdn -HostUi $HostUi
    }
    $callParams['GoverningTenantFqdn'] = $resolvedMaster
    $nonEmptyMembers = @($MemberFqdn | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() })
    $resolvedConfiguration = if ($null -ne $sessionContext) {
        [string] $sessionContext.ConfigurationPath
    }
    else {
        $ConfigPath
    }
    $configuredMembers = if ($null -ne $sessionContext) {
        @($sessionContext.ConfiguredMembers)
    }
    else {
        @()
    }

    # Menüpunkt auf das zugehörige Operator-Skript und seine spezifischen Pflicht-/Optionalparameter abbilden.
    switch ($choice) {
        '1' {
            if ($null -ne $sessionContext) {
                $callParams['ConfigurationPath'] = $resolvedConfiguration
                $candidateParameters = @{}

                foreach ($key in $callParams.Keys) {
                    $candidateParameters[$key] = $callParams[$key]
                }

                if ($nonEmptyMembers.Count -gt 0) {
                    $candidateParameters['GovernedTenantFqdn'] = $nonEmptyMembers
                }

                # Option [1] ermittelt den Initial-Onboarding-Zustand vor jeder Member-Auswahl rein in Master001.
                $candidates = @(
                    Invoke-GovernanceToolkitScript -ScriptName 'Find-GovernanceTenantOnboardingCandidate.ps1' -Parameters $candidateParameters
                )
                Write-GovernanceOnboardingCandidateSummary -Candidate $candidates
                $eligibleCandidates = @(
                    $candidates | Where-Object { [string] $_.Status -in @('NotOnboarded', 'PendingOnboarding') }
                )
                $selectedCandidates = @()

                if ($nonEmptyMembers.Count -gt 0) {
                    $selectedCandidates = $eligibleCandidates
                }
                elseif ($eligibleCandidates.Count -eq 0) {
                    if (@($candidates | Where-Object { [string] $_.Status -ne 'AlreadyOnboarded' }).Count -eq 0) {
                        Write-Log -Symbol Done -Message 'Alle konfigurierten Member sind bereits onboardet.'
                        Write-Log -Message 'Es ist keine Onboarding-Aktion erforderlich.'
                    }
                    else {
                        Write-Log -Level WARN -Message 'Es liegen keine sicher ausführbaren Onboarding-Kandidaten vor.'
                    }
                }
                else {
                    $actionSelection = Read-GovernanceOnboardingActionSelection -Candidate $candidates -HostUi $HostUi

                    switch ($actionSelection) {
                        'One' {
                            $selectedCandidate = Read-GovernanceOnboardingMemberSelection -Candidate $eligibleCandidates -HostUi $HostUi

                            if ($null -eq $selectedCandidate) {
                                return [pscustomobject]@{ Quit = $false; Handled = $true; Completed = $false; Output = @() }
                            }

                            $selectedCandidates = @($selectedCandidate)
                        }
                        'All' {
                            $selectedCandidates = $eligibleCandidates
                        }
                        'Back' {
                            return [pscustomobject]@{ Quit = $false; Handled = $true; Completed = $false; Output = @() }
                        }
                    }
                }

                $actionResults = @()

                if ($selectedCandidates.Count -gt 0) {
                    $selectedMemberFqdns = @($selectedCandidates | ForEach-Object { [string] $_.MemberTenantFqdn })
                    # Die kompakte Option-[1]-Ausführung unterdrückt Routinezeilen der Authentifizierungs-, PIM- und
                    # Request-Subsysteme auf der Konsole; alle Prüfungen und Protokollzeilen bleiben unverändert. Der
                    # Schalter wird im Sitzungskontext geführt, damit das fokussierte Skript ihn in seinen eigenen
                    # Skriptbereich übernimmt, und danach zuverlässig zurückgesetzt.
                    $previousCompactOnboarding = [bool] (Get-SafeProperty -InputObject $sessionContext -Name 'CompactOnboardingConsole' -Default $false)
                    $sessionContext | Add-Member -NotePropertyName 'CompactOnboardingConsole' -NotePropertyValue $true -Force
                    $script:CompactOnboardingConsole = $true

                    try {
                        $actionResults = @(
                            Invoke-GovernanceToolkitMemberScript -ScriptName 'Invoke-GovernanceTenantOnboarding.ps1' -SelectedMember $selectedMemberFqdns -Parameters $callParams -SupportsStateChange -MemberSessionRequired -HostUi $HostUi
                        )
                    }
                    finally {
                        $script:CompactOnboardingConsole = $false
                        $sessionContext | Add-Member -NotePropertyName 'CompactOnboardingConsole' -NotePropertyValue $previousCompactOnboarding -Force
                    }
                }

                # Ergebnisumfang der ausgewählten Operation: ausschließlich die tatsächlich ausgewählten Member.
                # Die globale Onboarding-Übersicht bleibt davon getrennt und wird nicht in das Ergebnis übernommen.
                $output = @($actionResults)
            }
            else {
                $singleMember = if ($nonEmptyMembers.Count -gt 0) { $nonEmptyMembers[0] } else { '' }
                $callParams['ConfigurationPath'] = $ConfigPath

                if (-not [string]::IsNullOrWhiteSpace($singleMember)) {
                    $callParams['GovernedTenantFqdn'] = @($singleMember)
                }

                $output = @(Invoke-GovernanceToolkitScript -ScriptName 'Invoke-GovernanceTenantOnboarding.ps1' -Parameters $callParams -SupportsStateChange)
            }
        }
        '2' {
            if (-not [string]::IsNullOrWhiteSpace($TemplatePrefix) -and $nonEmptyMembers.Count -gt 0) {
                throw '-Prefix und -GovernedTenantFqdn können für Get-GovernanceTemplate nicht gemeinsam angegeben werden.'
            }

            if ($nonEmptyMembers.Count -gt 1) {
                throw 'Get-GovernanceTemplate unterstützt höchstens einen Member-FQDN.'
            }

            if (-not [string]::IsNullOrWhiteSpace($TemplatePrefix)) {
                $callParams['Prefix'] = $TemplatePrefix
            }

            if ($nonEmptyMembers.Count -gt 0) {
                $callParams['GovernedTenantFqdn'] = $nonEmptyMembers[0]
            }

            if (-not [string]::IsNullOrWhiteSpace($resolvedConfiguration)) {
                $callParams['ConfigurationPath'] = $resolvedConfiguration
            }

            # Der sichtbare Menüpunkt [2] zeigt das vollständige Template-Inventar; -Action 2 bleibt bei Managed.
            if ($TemplateScope -eq 'All') {
                $callParams['TemplateScope'] = 'All'
            }

            $output = @(Invoke-GovernanceToolkitScript -ScriptName 'Get-GovernanceTemplate.ps1' -Parameters $callParams)
        }
        '3' {
            $selectedRelationshipStatus = if ([string]::IsNullOrWhiteSpace($RelationshipStatus)) {
                Read-GovernanceRelationshipFilter -HostUi $HostUi
            }
            else {
                $RelationshipStatus
            }

            if ($null -eq $selectedRelationshipStatus) {
                return [pscustomobject]@{ Quit = $false; Handled = $true; Completed = $false; Output = @() }
            }

            $callParams['RelationshipStatus'] = $selectedRelationshipStatus
            $output = @(Invoke-GovernanceToolkitScript -ScriptName 'Get-GovernanceRelationship.ps1' -Parameters $callParams)
        }
        '4' {
            $singleMember = if ($null -ne $sessionContext) {
                $requestedOne = if ($nonEmptyMembers.Count -gt 0) {
                    $nonEmptyMembers[0]
                }
                else {
                    Read-GovernanceOperatorInput -Prompt 'Member-Tenant-FQDN' -ParameterName 'GovernedTenantFqdn' -HostUi $HostUi
                }
                $selected = @(Select-GovernanceToolkitMember -ConfiguredMember $configuredMembers -RequestedMember @($requestedOne) -HostUi $HostUi)

                if ($selected.Count -ne 1) {
                    throw "Menüpunkt [4] verarbeitet genau einen Member; ausgewählt wurden $($selected.Count)."
                }

                $selected[0]
            }
            else {
                $memberValue = if ($nonEmptyMembers.Count -gt 0) { $nonEmptyMembers[0] } else { '' }
                Read-GovernanceOperatorInput -Prompt 'Member-Tenant FQDN' -ParameterName 'GovernedTenantFqdn' -CurrentValue $memberValue -HostUi $HostUi
            }
            $callParams['GovernedTenantFqdn'] = $singleMember
            $callParams['PromptForMember'] = $true
            $callParams['ConfigurationPath'] = $resolvedConfiguration
            $selectedRelationshipStatus = if ([string]::IsNullOrWhiteSpace($RelationshipStatus)) {
                Read-GovernanceRelationshipFilter -HostUi $HostUi
            }
            else {
                $RelationshipStatus
            }

            if ($null -eq $selectedRelationshipStatus) {
                return [pscustomobject]@{ Quit = $false; Handled = $true; Completed = $false; Output = @() }
            }

            $callParams['RelationshipStatus'] = $selectedRelationshipStatus
            $output = @(Invoke-GovernanceToolkitScript -ScriptName 'Get-GovernanceRelationship.ps1' -Parameters $callParams)
        }
        '5' {
            $resolvedCfg = if ($null -ne $sessionContext) {
                $resolvedConfiguration
            }
            else {
                $suggestedCfg = Resolve-ToolkitDefaultConfigurationPath -MasterFqdn $resolvedMaster -CurrentPath $ConfigPath
                Read-GovernanceOperatorInput -Prompt 'Pfad zu governanceRelationships.json' -ParameterName 'ConfigurationPath' -CurrentValue $ConfigPath -DefaultValue $suggestedCfg -HostUi $HostUi
            }
            $callParams['ConfigurationPath'] = $resolvedCfg

            $selectedMembers = @(
                if ($null -ne $sessionContext) {
                    Select-GovernanceToolkitMember -ConfiguredMember $configuredMembers -RequestedMember $nonEmptyMembers -HostUi $HostUi
                }
                else {
                    $nonEmptyMembers
                }
            )

            $output = @(
                Invoke-GovernanceToolkitMemberScript -ScriptName 'Compare-GovernanceRelationship.ps1' -SelectedMember $selectedMembers -Parameters $callParams -HostUi $HostUi
            )
        }
        '6' {
            $resolvedCfg = if ($null -ne $sessionContext) {
                $resolvedConfiguration
            }
            else {
                $suggestedCfg = Resolve-ToolkitDefaultConfigurationPath -MasterFqdn $resolvedMaster -CurrentPath $ConfigPath
                Read-GovernanceOperatorInput -Prompt 'Pfad zu governanceRelationships.json' -ParameterName 'ConfigurationPath' -CurrentValue $ConfigPath -DefaultValue $suggestedCfg -HostUi $HostUi
            }
            $callParams['ConfigurationPath'] = $resolvedCfg

            $selectedMembers = @(
                if ($null -ne $sessionContext) {
                    Select-GovernanceToolkitMember -ConfiguredMember $configuredMembers -RequestedMember $nonEmptyMembers -HostUi $HostUi
                }
                else {
                    $nonEmptyMembers
                }
            )

            $output = @(
                Invoke-GovernanceToolkitMemberScript -ScriptName 'New-GovernanceRelationshipRequest.ps1' -SelectedMember $selectedMembers -Parameters $callParams -SupportsStateChange -HostUi $HostUi
            )
        }
        '7' {
            if (-not [string]::IsNullOrWhiteSpace($resolvedConfiguration)) {
                $callParams['ConfigurationPath'] = $resolvedConfiguration
            }

            if ($null -ne $sessionContext) {
                $selectedMembers = @(
                    Select-GovernanceToolkitMember -ConfiguredMember $configuredMembers -RequestedMember $nonEmptyMembers -HostUi $HostUi
                )
                $output = @(
                    Invoke-GovernanceToolkitMemberScript -ScriptName 'Approve-GovernanceRelationshipRequest.ps1' -SelectedMember $selectedMembers -Parameters $callParams -SupportsStateChange -MemberSessionRequired -HostUi $HostUi
                )
            }
            else {
                $singleMember = if ($nonEmptyMembers.Count -gt 0) { $nonEmptyMembers[0] } else { '' }
                $singleMember = Read-GovernanceOperatorInput -Prompt 'Member-Tenant FQDN' -ParameterName 'GovernedTenantFqdn' -CurrentValue $singleMember -HostUi $HostUi
                $callParams['GovernedTenantFqdn'] = $singleMember
                $output = @(Invoke-GovernanceToolkitScript -ScriptName 'Approve-GovernanceRelationshipRequest.ps1' -Parameters $callParams -SupportsStateChange)
            }
        }
        '8' {
            $resolvedCfg = if ($null -ne $sessionContext) {
                $resolvedConfiguration
            }
            else {
                $suggestedCfg = Resolve-ToolkitDefaultConfigurationPath -MasterFqdn $resolvedMaster -CurrentPath $ConfigPath
                Read-GovernanceOperatorInput -Prompt 'Pfad zu governanceRelationships.json' -ParameterName 'ConfigurationPath' -CurrentValue $ConfigPath -DefaultValue $suggestedCfg -HostUi $HostUi
            }
            $callParams['ConfigurationPath'] = $resolvedCfg

            $selectedMembers = @(
                if ($null -ne $sessionContext) {
                    Select-GovernanceToolkitMember -ConfiguredMember $configuredMembers -RequestedMember $nonEmptyMembers -HostUi $HostUi
                }
                else {
                    $nonEmptyMembers
                }
            )

            $output = @(
                Invoke-GovernanceToolkitMemberScript -ScriptName 'Find-GovernanceRelationshipCandidate.ps1' -SelectedMember $selectedMembers -Parameters $callParams -HostUi $HostUi
            )
        }
        '9' {
            $cleanRelIds = @($TargetRelationshipId | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() })

            # Historische Direktaktion 9 behält ihren Kandidatenpfad; die sichtbare Option [6] nutzt einen eigenen Handler.
            $callParams['LegacyCandidateTermination'] = $true

            if ($cleanRelIds.Count -gt 0) {
                $callParams['RelationshipId'] = $cleanRelIds
            }

            if ($null -ne $sessionContext) {
                $callParams['ConfigurationPath'] = $resolvedConfiguration
                $selectedMembers = @(
                    Select-GovernanceToolkitMember -ConfiguredMember $configuredMembers -RequestedMember $nonEmptyMembers -HostUi $HostUi
                )
                $output = @(
                    Invoke-GovernanceToolkitMemberScript -ScriptName 'Remove-GovernanceRelationshipCandidate.ps1' -SelectedMember $selectedMembers -Parameters $callParams -SupportsStateChange -MemberSessionRequired -HostUi $HostUi
                )
            }
            else {
                $singleMember = if ($nonEmptyMembers.Count -gt 0) { $nonEmptyMembers[0] } else { '' }
                $singleMember = Read-GovernanceOperatorInput -Prompt 'Member-Tenant FQDN' -ParameterName 'GovernedTenantFqdn' -CurrentValue $singleMember -HostUi $HostUi
                $suggestedCfg = Resolve-ToolkitDefaultConfigurationPath -MasterFqdn $resolvedMaster -CurrentPath $ConfigPath
                $resolvedCfg = Read-GovernanceOperatorInput -Prompt 'Pfad zu governanceRelationships.json' -ParameterName 'ConfigurationPath' -CurrentValue $ConfigPath -DefaultValue $suggestedCfg -HostUi $HostUi
                $callParams['GovernedTenantFqdn'] = $singleMember
                $callParams['ConfigurationPath'] = $resolvedCfg
                $output = @(Invoke-GovernanceToolkitScript -ScriptName 'Remove-GovernanceRelationshipCandidate.ps1' -Parameters $callParams -SupportsStateChange)
            }
        }
        '10' {
            if ($null -ne $sessionContext) {
                $requestedOne = if ($nonEmptyMembers.Count -gt 0) {
                    $nonEmptyMembers[0]
                }
                else {
                    Read-GovernanceOperatorInput -Prompt 'Member-Tenant-FQDN' -ParameterName 'GovernedTenantFqdn' -HostUi $HostUi
                }
                $selectedMembers = @(Select-GovernanceToolkitMember -ConfiguredMember $configuredMembers -RequestedMember @($requestedOne) -HostUi $HostUi)

                if ($selectedMembers.Count -ne 1) {
                    throw "Menüpunkt [10] verarbeitet genau einen Member; ausgewählt wurden $($selectedMembers.Count)."
                }

                $callParams['ConfigurationPath'] = $resolvedConfiguration
                $output = @(
                    Invoke-GovernanceToolkitMemberScript -ScriptName 'Invoke-GovernanceRelationship.ps1' -SelectedMember $selectedMembers -Parameters $callParams -SupportsStateChange -MemberSessionRequired -HostUi $HostUi
                )
            }
            else {
                $singleMember = if ($nonEmptyMembers.Count -gt 0) { $nonEmptyMembers[0] } else { '' }
                $singleMember = Read-GovernanceOperatorInput -Prompt 'Member-Tenant FQDN' -ParameterName 'GovernedTenantFqdn' -CurrentValue $singleMember -HostUi $HostUi
                $suggestedCfg = Resolve-ToolkitDefaultConfigurationPath -MasterFqdn $resolvedMaster -CurrentPath $ConfigPath
                $resolvedCfg = Read-GovernanceOperatorInput -Prompt 'Pfad zu governanceRelationships.json' -ParameterName 'ConfigurationPath' -CurrentValue $ConfigPath -DefaultValue $suggestedCfg -HostUi $HostUi
                $callParams['GovernedTenantFqdn'] = @($singleMember)
                $callParams['ConfigurationPath'] = $resolvedCfg
                $output = @(Invoke-GovernanceToolkitScript -ScriptName 'Invoke-GovernanceRelationship.ps1' -Parameters $callParams -SupportsStateChange)
            }
        }
        '11' {
            $resolvedCfg = if ($null -ne $sessionContext) {
                $resolvedConfiguration
            }
            else {
                $suggestedCfg = Resolve-ToolkitDefaultConfigurationPath -MasterFqdn $resolvedMaster -CurrentPath $ConfigPath
                Read-GovernanceOperatorInput -Prompt 'Pfad zu governanceRelationships.json' -ParameterName 'ConfigurationPath' -CurrentValue $ConfigPath -DefaultValue $suggestedCfg -HostUi $HostUi
            }
            $callParams['ConfigurationPath'] = $resolvedCfg

            if ($null -ne $sessionContext) {
                $output = @(
                    Invoke-GovernanceToolkitMemberScript -ScriptName 'Invoke-GovernanceRelationship.ps1' -SelectedMember $configuredMembers -Parameters $callParams -SupportsStateChange -MemberSessionRequired -HostUi $HostUi
                )
            }
            else {
                $output = @(Invoke-GovernanceToolkitScript -ScriptName 'Invoke-GovernanceRelationship.ps1' -Parameters $callParams -SupportsStateChange)
            }
        }
    }

    # Onboarding sowie die drei getrennten Reconciliation-Operationen erzeugen ihre Fachübersicht im Launcher.
    # Direkte Skriptaufrufe rendern dieselben Funktionen selbst, nachdem kein Toolkit-Kontext vorhanden ist.
    if ($null -ne $sessionContext) {
        if ($choice -eq '1') {
            Write-GovernanceOnboardingResultSummary -Result $output -MemberOrder $configuredMembers
        }
        elseif ($choice -eq '5') {
            Write-GovernanceComparisonSummary -Result $output
        }
        elseif ($choice -eq '6') {
            Write-GovernanceRequestCreationSummary -Result $output
        }
        elseif ($choice -eq '7') {
            Write-GovernanceRequestAcceptanceSummary -Result $output
        }
    }

    # Präsentationsmetadaten für die interaktive Ausgabedetails-Ansicht der sichtbaren Operation [2]. Sie werden
    # ausschließlich lesend weitergereicht und lösen keine zusätzliche Graph-Abfrage aus.
    $detailContext = if ($choice -eq '2') {
        [pscustomobject]@{
            GoverningTenantFqdn = $resolvedMaster
            Template            = [object[]] $output
        }
    }
    else {
        $null
    }

    return [pscustomobject]@{
        Quit          = $false
        Handled       = $true
        Completed     = $true
        Output        = $output
        DetailContext = $detailContext
    }
}

function Invoke-GovernanceRelationshipInventoryMenuOperation {
    <#
    .SYNOPSIS
    Führt die sichtbare Menüoperation [3] als reine, konfigurationsbasierte Beziehungsinventarisierung aus.

    .DESCRIPTION
    Diese finale interaktive Handlerfunktion fragt zuerst den Beziehungsumfang, bei Bedarf exakt einen konfigurierten
    Member und anschließend den Statusfilter. Erst nach vollständiger lokaler Auswahl ruft sie
    Get-GovernanceRelationship.ps1 im bestehenden Master-Kontext mit -RelationshipScope AllInMaster (Standard),
    ConfiguredMembers oder OneMember sowie -InventoryContract auf. Standardmäßig werden alle Beziehungen des Masters
    einschließlich nicht konfigurierter Tenants gezeigt. Sie lädt keine legacy Nummer [3]/[4] und führt keine
    Member-Anmeldung, Request-, Vergleichs-, Einladungs-, Änderungs- oder Beendigungslogik aus.

    .PARAMETER Selection
    Sichtbare Menüauswahl; für diesen Handler ist 3 zulässig.

    .PARAMETER MasterFqdn
    Bereits authentifizierter Master001-FQDN.

    .PARAMETER MemberFqdn
    Vom Kommandozeilenaufruf vorhandene Werte. Die sichtbare konfigurierte Auswahl bleibt bewusst explizit nummernbasiert.

    .PARAMETER ConfigPath
    Bereits aufgelöster Pfad zur governanceRelationships.json.

    .PARAMETER TemplatePrefix
    Nicht verwendet; Teil des gemeinsamen interaktiven Handlervertrags.

    .PARAMETER TargetRelationshipId
    Nicht verwendet; Teil des gemeinsamen interaktiven Handlervertrags.

    .PARAMETER RelationshipStatus
    Optional bereits vorgegebener Status; die sichtbare Operatorauswahl fragt den Filter weiterhin konsistent ab.

    .PARAMETER CommonOptions
    Gemeinsame Engine-, PIM-, Timeout-, Log- und Diagnoseparameter.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für Offline-Pester-Tests.

    .OUTPUTS
    PSCustomObject mit Completion-Metadaten sowie den normalisierten Beziehungsinventarobjekten in Output.

    .NOTES
    Vor der letzten Scope-/Filterauswahl findet kein Graph-Aufruf statt. H-Hierarchie und Completion werden separat behandelt.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Selection,

        [string] $MasterFqdn = '',

        [string[]] $MemberFqdn = @(),

        [string] $ConfigPath = '',

        [string] $TemplatePrefix = '',

        [string[]] $TargetRelationshipId = @(),

        [ValidateSet('', 'Active', 'Terminated', 'All')]
        [string] $RelationshipStatus = '',

        [Parameter(Mandatory)]
        [hashtable] $CommonOptions,

        [AllowNull()]
        [object] $HostUi = $null
    )

    if ($Selection.Trim() -ne '3') {
        throw "Der Beziehungsinventar-Handler verarbeitet nur die sichtbare Menüoption [3], nicht '$Selection'."
    }

    $sessionContext = Get-GovernanceToolkitSessionContext -GoverningTenantFqdn $MasterFqdn

    if ($null -eq $sessionContext) {
        throw "Die sichtbare Menüoperation [3] benötigt den bereits authentifizierten Master-Kontext für '$MasterFqdn'."
    }

    $resolvedConfiguration = if (-not [string]::IsNullOrWhiteSpace($ConfigPath)) {
        $ConfigPath
    }
    else {
        [string] $sessionContext.ConfigurationPath
    }
    $configuredMembers = @(
        Get-SafeArray -InputObject $sessionContext -Name 'ConfiguredMemberMetadata'
    )

    if ($configuredMembers.Count -eq 0) {
        $configuredMemberParameters = @{
            ConfigurationPath   = $resolvedConfiguration
            GoverningTenantFqdn = $MasterFqdn
        }
        $configuredMembers = @(Get-GovernanceConfiguredMemberMetadata @configuredMemberParameters)
    }
    $configuredByFqdn = @{}

    foreach ($configuredMember in $configuredMembers) {
        $configuredByFqdn[[string] $configuredMember.MemberTenantFqdn] = $configuredMember
    }

    $orderedMembers = [System.Collections.Generic.List[object]]::new()

    foreach ($configuredFqdn in @($sessionContext.ConfiguredMembers)) {
        if ($configuredByFqdn.ContainsKey([string] $configuredFqdn)) {
            $orderedMembers.Add($configuredByFqdn[[string] $configuredFqdn])
        }
    }

    if ($orderedMembers.Count -ne $configuredMembers.Count) {
        foreach ($configuredMember in $configuredMembers) {
            $alreadyAdded = @(
                $orderedMembers | Where-Object {
                    [string]::Equals(
                        [string] $_.MemberTenantFqdn,
                        [string] $configuredMember.MemberTenantFqdn,
                        [System.StringComparison]::OrdinalIgnoreCase
                    )
                }
            )

            if ($alreadyAdded.Count -eq 0) {
                $orderedMembers.Add($configuredMember)
            }
        }
    }

    while ($true) {
        $scope = Read-GovernanceRelationshipScope -HostUi $HostUi

        if ($null -eq $scope) {
            return [pscustomobject]@{
                Quit      = $false
                Handled   = $true
                Completed = $false
                Planned   = $false
                Output    = @()
            }
        }

        $selectedMember = $null

        if ($scope -eq 'OneMember') {
            $memberSelectionParameters = @{
                ConfiguredMember = $orderedMembers.ToArray()
                HostUi           = $HostUi
            }
            $selectedMember = Read-GovernanceConfiguredMemberSelection @memberSelectionParameters

            if ($null -eq $selectedMember) {
                continue
            }
        }

        $selectedStatus = Read-GovernanceRelationshipFilter -HostUi $HostUi

        if ($null -eq $selectedStatus) {
            return [pscustomobject]@{
                Quit      = $false
                Handled   = $true
                Completed = $false
                Planned   = $false
                Output    = @()
            }
        }

        $callParams = @{}

        foreach ($key in $CommonOptions.Keys) {
            $callParams[$key] = $CommonOptions[$key]
        }

        $callParams.GoverningTenantFqdn = $MasterFqdn
        $callParams.ConfigurationPath = $resolvedConfiguration
        $callParams.RelationshipStatus = $selectedStatus
        $callParams.InventoryContract = $true
        $callParams.RelationshipScope = $scope

        if ($null -ne $selectedMember) {
            $callParams.GovernedTenantFqdn = [string] $selectedMember.MemberTenantFqdn
        }

        $scriptInvocationParameters = @{
            ScriptName = 'Get-GovernanceRelationship.ps1'
            Parameters = $callParams
        }
        $output = @(Invoke-GovernanceToolkitScript @scriptInvocationParameters)
        $scopeText = if ($null -ne $selectedMember) {
            $resolvedMemberName = if (@($output).Count -gt 0) {
                [string] (Get-SafeProperty -InputObject $output[0] -Name 'MemberName')
            }
            else {
                ''
            }

            if ([string]::IsNullOrWhiteSpace($resolvedMemberName)) {
                [string] $selectedMember.MemberName
            }
            else {
                $resolvedMemberName
            }
        }
        else {
            switch ($scope) {
                'ConfiguredMembers' { 'Nur Beziehungen konfigurierter Member' }
                default { 'Alle Beziehungen im Master' }
            }
        }
        $statusText = switch ($selectedStatus) {
            'Active' { 'Aktiv' }
            'Terminated' { 'Beendet' }
            'All' { 'Alle' }
        }
        # Konfigurierte oder mehrdeutige Member und nicht konfigurierte Tenants werden getrennt gezählt.
        $memberTenantIds = @(
            $output |
                Where-Object {
                    -not [string]::IsNullOrWhiteSpace([string] $_.GovernedTenantId) -and
                    [string] (Get-SafeProperty -InputObject $_ -Name 'MemberConfigurationState') -ne 'Nicht konfiguriert'
                } |
                ForEach-Object { [string] $_.GovernedTenantId } |
                Select-Object -Unique
        )
        $unconfiguredTenantIds = @(
            $output |
                Where-Object {
                    -not [string]::IsNullOrWhiteSpace([string] $_.GovernedTenantId) -and
                    [string] (Get-SafeProperty -InputObject $_ -Name 'MemberConfigurationState') -eq 'Nicht konfiguriert'
                } |
                ForEach-Object { [string] $_.GovernedTenantId } |
                Select-Object -Unique
        )

        return [pscustomobject]@{
            Quit                      = $false
            Handled                   = $true
            Completed                 = $true
            Planned                   = $false
            Output                    = $output
            CompletionScope           = $scopeText
            CompletionStatus          = $statusText
            ConfiguredMemberCount     = $orderedMembers.Count
            MembersWithRelationships  = $memberTenantIds.Count
            UnconfiguredTenantCount   = $unconfiguredTenantIds.Count
            SelectedMember            = $selectedMember
            # Präsentationsmetadaten für die interaktive Ausgabedetails-Ansicht. Sie werden ausschließlich lesend
            # weitergereicht und lösen keine zusätzliche Graph-Abfrage aus.
            DetailContext             = [pscustomobject]@{
                GoverningTenantFqdn = $MasterFqdn
                Member              = [object[]] $orderedMembers.ToArray()
                SelectedMember      = $selectedMember
                RelationshipStatus  = $selectedStatus
                Scope               = $scope
            }
        }
    }
}

function Invoke-GovernanceComparisonMenuOperation {
    <#
    .SYNOPSIS
    Führt sichtbare Menüoption [4] als gebündelten read-only Wartungsvergleich für onboardete Member aus.

    .DESCRIPTION
    Diese finale Handlerfunktion fragt zuerst den Vergleichsumfang, löst Konfigurations-Member einmal auf und liest bei
    Einzel-Member-Auswahl die Master-Beziehungsmenge einmal als Eligibility-Index. Der fokussierte
    Compare-GovernanceRelationship.ps1-Aufruf erhält die vorab gelesenen Beziehungen und Member-Metadaten, sodass
    Eligibility und Klassifikation denselben Datenstand verwenden. Konfigurierter Anzeigename, FQDN und Tenant-ID
    bleiben getrennt; die Abschlusszeile verwendet den Anzeigenamen nur, wenn er wirklich vom FQDN abweicht.
    Optionsweise werden alle konfigurierten Member bewertet, damit InitialOnboardingRequired und PendingOnboarding
    separat erscheinen. Kein Member wird angemeldet, kein Governance-Objekt verändert und keine Graph-Schreibanforderung
    gesendet.

    .PARAMETER Selection
    Sichtbare Menüauswahl; nur 4 ist zulässig.

    .PARAMETER MasterFqdn
    Bereits authentifizierter Master001-FQDN.

    .PARAMETER MemberFqdn
    Optional vorgegebene Member-FQDNs für kompatible interne Aufrufe.

    .PARAMETER ConfigPath
    Bereits normalisierter Konfigurationspfad.

    .PARAMETER TemplatePrefix
    Nicht verwendete gemeinsame Handleroption.

    .PARAMETER TargetRelationshipId
    Nicht verwendete gemeinsame Handleroption.

    .PARAMETER RelationshipStatus
    Nicht verwendete gemeinsame Handleroption.

    .PARAMETER CommonOptions
    Gemeinsame Engine-, PIM-, Timeout-, Log- und Diagnoseparameter.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für Offline-Pester-Tests.

    .OUTPUTS
    PSCustomObject mit Completion-Metadaten, Overview und erweiterten Vergleichsergebnissen.

    .NOTES
    Historische direkte -Action 5 bleibt auf Invoke-GovernanceToolkitSelection und verwendet den legacy Vertrag.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Selection,

        [string] $MasterFqdn = '',

        [string[]] $MemberFqdn = @(),

        [string] $ConfigPath = '',

        [string] $TemplatePrefix = '',

        [string[]] $TargetRelationshipId = @(),

        [ValidateSet('', 'Active', 'Terminated', 'All')]
        [string] $RelationshipStatus = '',

        [Parameter(Mandatory)]
        [hashtable] $CommonOptions,

        [AllowNull()]
        [object] $HostUi = $null
    )

    if ($Selection.Trim() -ne '4') {
        throw "Der Vergleichshandler verarbeitet nur die sichtbare Menüoption [4], nicht '$Selection'."
    }

    $sessionContext = Get-GovernanceToolkitSessionContext -GoverningTenantFqdn $MasterFqdn

    if ($null -eq $sessionContext) {
        throw "Die sichtbare Menüoperation [4] benötigt den bereits authentifizierten Master-Kontext für '$MasterFqdn'."
    }

    $resolvedConfiguration = if (-not [string]::IsNullOrWhiteSpace($ConfigPath)) {
        $ConfigPath
    }
    else {
        [string] $sessionContext.ConfigurationPath
    }
    $configuredMembers = @(
        Get-SafeArray -InputObject $sessionContext -Name 'ConfiguredMemberMetadata'
    )

    if ($configuredMembers.Count -eq 0) {
        $memberMetadataParameters = @{
            ConfigurationPath   = $resolvedConfiguration
            GoverningTenantFqdn = $MasterFqdn
        }
        $configuredMembers = @(Get-GovernanceConfiguredMemberMetadata @memberMetadataParameters)
    }

    $configuredMembers = @(
        foreach ($configuredMemberGroup in $configuredMembers) {
            foreach ($configuredMemberEntry in @($configuredMemberGroup)) {
                if ($null -ne $configuredMemberEntry) {
                    $configuredMemberEntry
                }
            }
        }
    )
    $resolvedMembers = [System.Collections.Generic.List[object]]::new()

    foreach ($configuredMemberEntry in $configuredMembers) {
        $configuredMemberValues = @($configuredMemberEntry)
        $memberSource = if ($configuredMemberValues.Count -eq 1) {
            $configuredMemberValues[0]
        }
        else {
            $null
        }
        $memberFqdnValues = @(Get-SafeProperty -InputObject $memberSource -Name 'MemberTenantFqdn')
        $memberTenantIdValues = @(Get-SafeProperty -InputObject $memberSource -Name 'TenantId')
        [string[]] $memberFqdnCandidates = @($memberFqdnValues)
        [string[]] $memberTenantIdCandidates = @($memberTenantIdValues)
        [string] $memberFqdn = if ($memberFqdnCandidates.Count -eq 1) { $memberFqdnCandidates[0] } else { '' }
        [string] $memberTenantId = if ($memberTenantIdCandidates.Count -eq 1) { $memberTenantIdCandidates[0] } else { '' }

        $memberCopy = if ($null -ne $memberSource) {
            $memberSource.PSObject.Copy()
        }
        else {
            [pscustomobject]@{
                MemberName       = ''
                MemberTenantFqdn = ''
                TenantId         = ''
                Group            = ''
                Prefix           = ''
            }
        }
        $resolutionError = ''

        try {
            if ($null -eq $memberSource) {
                throw 'Die konfigurierte Member-Metadate ist nicht eindeutig.'
            }

            if ($memberTenantId -notmatch $script:GuidPattern) {
                $memberTenantId = [string] (Resolve-GovernanceTenantId -Tenant $memberFqdn)
            }

            $preflightParameters = @{
                MemberFqdn     = $memberFqdn
                MemberTenantId = $memberTenantId
                MasterTenantId = $sessionContext.MasterSession.TenantId
            }
            $resolutionError = [string] (Get-MemberPreflightError @preflightParameters)
        }
        catch {
            $diagnosticMemberFqdn = if ([string]::IsNullOrWhiteSpace($memberFqdn)) {
                'Unbekannter Member'
            }
            else {
                [string]::Join(', ', @($memberFqdn | ForEach-Object { [string] $_ }))
            }
            Register-GovernanceOperationError -ErrorRecord $_ -Tenant $diagnosticMemberFqdn
            $resolutionError = "Die Tenant-ID konnte nicht bestätigt werden: $(
                Protect-SensitiveText -Value $_.Exception.Message
            )"
            $memberTenantId = ''
        }

        $memberCopy.TenantId = $memberTenantId
        $memberCopy.MemberTenantFqdn = $memberFqdn
        [string[]] $memberNameCandidates = @(Get-SafeProperty -InputObject $memberSource -Name 'MemberName')
        [string[]] $memberGroupCandidates = @(Get-SafeProperty -InputObject $memberSource -Name 'Group')
        [string[]] $memberPrefixCandidates = @(Get-SafeProperty -InputObject $memberSource -Name 'Prefix')
        [string] $normalizedMemberName = if ($memberNameCandidates.Count -eq 1) { $memberNameCandidates[0] } else { '' }
        [string] $normalizedMemberGroup = if ($memberGroupCandidates.Count -eq 1) { $memberGroupCandidates[0] } else { '' }
        [string] $normalizedMemberPrefix = if ($memberPrefixCandidates.Count -eq 1) { $memberPrefixCandidates[0] } else { '' }
        $memberCopy.MemberName = $normalizedMemberName
        $memberCopy.Group = $normalizedMemberGroup
        $memberCopy.Prefix = $normalizedMemberPrefix
        $memberCopy | Add-Member -MemberType NoteProperty -Name 'ResolutionError' -Value (
            $resolutionError
        ) -Force
        $resolvedMembers.Add($memberCopy)
    }

    $relationshipInventory = $null
    $relationshipInventoryComplete = $false
    $relationshipInventoryIssue = ''

    while ($true) {
        $scope = Read-GovernanceComparisonScope -HostUi $HostUi

        if ($null -eq $scope) {
            return [pscustomobject]@{
                Quit      = $false
                Handled   = $true
                Completed = $false
                Planned   = $false
                Output    = @()
            }
        }

        if ($null -eq $relationshipInventory) {
            # Vollständiger Beziehungsbestand mit Paginierungsnachweis. Die Vollständigkeit wird aus Complete und Error
            # abgeleitet und nie angenommen; sie wird an den Vergleich als Beleg weitergereicht.
            $relationshipRead = Use-GovernanceSession -Session $sessionContext.MasterSession -ScriptBlock {
                Get-GovernanceCompleteGraphCollection -Uri $script:RelationshipsEndpoint
            }
            # Nur Beziehungen mit ausdrücklich anderem Governing Tenant werden verworfen; ein fehlendes Feld bleibt
            # erhalten, damit die bestehende Auswertung unverändert weiterarbeitet.
            $relationshipInventory = @(
                $relationshipRead.Items |
                    Where-Object {
                        if ($null -eq $_) {
                            return $false
                        }

                        $entryGoverningId = [string] (Get-SafeProperty -InputObject $_ -Name 'governingTenantId')

                        return (
                            [string]::IsNullOrWhiteSpace($entryGoverningId) -or
                            [string]::Equals(
                                $entryGoverningId,
                                [string] $sessionContext.MasterSession.TenantId,
                                [System.StringComparison]::OrdinalIgnoreCase
                            )
                        )
                    }
            )
            $relationshipInventoryComplete = [bool] $relationshipRead.Complete
            $relationshipInventoryIssue = [string] $relationshipRead.Error
        }

        $activeRelationshipTenantIds = [System.Collections.Generic.HashSet[string]]::new(
            [System.StringComparer]::OrdinalIgnoreCase
        )

        foreach ($relationshipEntry in @($relationshipInventory)) {
            $relationshipValue = @($relationshipEntry) | Select-Object -First 1
            $relationshipStatusValues = @(
                Get-SafeProperty -InputObject $relationshipValue -Name 'status'
            )
            $governedTenantIdValues = @(
                Get-SafeProperty -InputObject $relationshipValue -Name 'governedTenantId'
            )

            if (
                $relationshipStatusValues.Count -eq 1 -and
                $governedTenantIdValues.Count -eq 1 -and
                [string]::Equals(
                    [string] $relationshipStatusValues[0],
                    'active',
                    [System.StringComparison]::OrdinalIgnoreCase
                )
            ) {
                $null = $activeRelationshipTenantIds.Add([string] $governedTenantIdValues[0])
            }
        }

        $selectedMembers = $null
        $selectedMember = $null

        if ($scope -eq 'OneMaintenanceMember') {
            $eligibleMembers = @(
                foreach ($member in $resolvedMembers) {
                    $memberTenantId = [string] $member.TenantId

                    if (
                        [string]::IsNullOrWhiteSpace([string] $member.ResolutionError) -and
                        $activeRelationshipTenantIds.Contains($memberTenantId)
                    ) {
                        $member
                    }
                }
            )

            if ($eligibleMembers.Count -eq 0) {
                Write-Log -Level WARN -Message 'Es sind keine onboardeten Member für die Beziehungspflege verfügbar.'
                Write-Log -Message 'Option [1] Invoke-GovernanceTenantOnboarding für die konfigurierten Member verwenden.'
                return [pscustomobject]@{
                    Quit      = $false
                    Handled   = $true
                    Completed = $false
                    Planned   = $false
                    Output    = @()
                }
            }

            $memberSelectionParameters = @{
                ConfiguredMember = $eligibleMembers
                Heading          = 'ONBOARDETEN MEMBER AUSWÄHLEN'
                EmptyMessage     = 'Es sind keine onboardeten Member für die Beziehungspflege verfügbar.'
                HostUi           = $HostUi
            }
            $selectedMember = Read-GovernanceConfiguredMemberSelection @memberSelectionParameters

            if ($null -eq $selectedMember) {
                continue
            }

            $selectedMembers = @($selectedMember)
        }
        else {
            $selectedMembers = @($resolvedMembers)
        }

        $callParams = @{}

        foreach ($key in $CommonOptions.Keys) {
            $callParams[$key] = $CommonOptions[$key]
        }

        $callParams.GoverningTenantFqdn = $MasterFqdn
        $callParams.ConfigurationPath = $resolvedConfiguration
        $callParams.AssessmentContract = $true
        $callParams.PrefetchedRelationship = $relationshipInventory
        $callParams.PrefetchedMember = $selectedMembers
        # Der Paginierungsnachweis wird ausdrücklich mitgegeben; ohne ihn unterdrückt der Vergleich die
        # UntrackedTenant-Einstufung, statt Vollständigkeit anzunehmen.
        $callParams.RelationshipInventoryComplete = [bool] $relationshipInventoryComplete
        $callParams.RelationshipInventoryIssue = [string] $relationshipInventoryIssue

        if ($null -ne $selectedMember) {
            $callParams.GovernedTenantFqdn = [string] $selectedMember.MemberTenantFqdn
        }

        $scriptParameters = @{
            ScriptName = 'Compare-GovernanceRelationship.ps1'
            Parameters = $callParams
        }
        $output = @(Invoke-GovernanceToolkitScript @scriptParameters)
        Write-GovernanceMaintenanceAssessmentSummary -Result $output
        $overview = Get-GovernanceMaintenanceOverview -Result $output
        $scopeText = if ($null -ne $selectedMember) {
            $resolvedMemberName = [string] (
                Get-SafeProperty -InputObject $selectedMember -Name 'MemberName'
            )
            $resolvedMemberFqdn = [string] $selectedMember.MemberTenantFqdn

            if ($output.Count -gt 0) {
                $outputMemberName = [string] (
                    Get-SafeProperty -InputObject $output[0] -Name 'MemberName'
                )

                if (-not [string]::IsNullOrWhiteSpace($outputMemberName)) {
                    $resolvedMemberName = $outputMemberName
                }

                $outputMemberFqdn = [string] (
                    Get-SafeProperty -InputObject $output[0] -Name 'MemberTenantFqdn'
                )

                if (-not [string]::IsNullOrWhiteSpace($outputMemberFqdn)) {
                    $resolvedMemberFqdn = $outputMemberFqdn
                }
            }

            if (
                -not [string]::IsNullOrWhiteSpace($resolvedMemberName) -and
                -not [string]::Equals(
                    $resolvedMemberName,
                    $resolvedMemberFqdn,
                    [System.StringComparison]::OrdinalIgnoreCase
                )
            ) {
                $resolvedMemberName
            }
            else {
                $resolvedMemberFqdn
            }
        }
        else {
            'Alle konfigurierten Member'
        }

        return [pscustomobject]@{
            Quit                       = $false
            Handled                    = $true
            Completed                  = $true
            Planned                    = $false
            Output                     = $output
            CompletionScope            = $scopeText
            ProcessedMembers           = [int] $overview.ProcessedMembers
            ActionableMembers          = [int] $overview.ActionableMembers
            OnboardingRequiredMembers  = [int] $overview.OnboardingRequiredMembers
            PendingOnboardingMembers   = [int] $overview.PendingOnboardingMembers
            FailedMembers              = [int] $overview.FailedMembers
            Missing                    = [int] (Get-SafeProperty -InputObject $overview -Name 'Missing' -Default 0)
            Stale                      = [int] (Get-SafeProperty -InputObject $overview -Name 'Stale' -Default 0)
            PendingRequest             = [int] (Get-SafeProperty -InputObject $overview -Name 'PendingRequest' -Default 0)
            Orphan                     = [int] (Get-SafeProperty -InputObject $overview -Name 'Orphan' -Default 0)
            Empty                      = [int] (Get-SafeProperty -InputObject $overview -Name 'Empty' -Default 0)
            OtherGroup                 = [int] (Get-SafeProperty -InputObject $overview -Name 'OtherGroup' -Default 0)
        }
    }
}

function Invoke-GovernanceUpdateMenuOperation {
    <#
    .SYNOPSIS
    Führt sichtbare Menüoption [5] als option-[4]-basierten, gebündelten Maintenance-Update-Workflow aus.

    .DESCRIPTION
    Diese Handlerfunktion wählt all oder genau einen bereits onboardeten Member, liest den Master-Beziehungsbestand
    einmal für Eligibility und reicht ihn als Prefetch an Update-GovernanceRelationship.ps1 weiter. Das fokussierte
    Skript erzeugt daraus den frischen normalisierten Plan, bestätigt ihn, schreibt nur planfreigegebene Requests,
    nimmt nur deren IDs im Member an und verifiziert gebündelt. Onboarding, Cleanup, Termination und Konfigurationsänderung
    werden nicht aufgerufen. Historische direkte Actions 5, 6 und 7 bleiben an Invoke-GovernanceToolkitSelection gebunden.

    .PARAMETER Selection
    Sichtbare Menüauswahl; nur 5 ist zulässig.

    .PARAMETER MasterFqdn
    Authentifizierter Master-FQDN.

    .PARAMETER MemberFqdn
    Optionaler, kompatibler Member-Filter; die interaktive Auswahl hat Vorrang.

    .PARAMETER ConfigPath
    Bereits normalisierter Konfigurationspfad.

    .PARAMETER TemplatePrefix
    Nicht verwendeter gemeinsamer Dispatcher-Parameter.

    .PARAMETER TargetRelationshipId
    Nicht verwendeter gemeinsamer Dispatcher-Parameter.

    .PARAMETER RelationshipStatus
    Nicht verwendeter gemeinsamer Dispatcher-Parameter.

    .PARAMETER CommonOptions
    Gemeinsame Engine-, PIM-, Timeout-, Log- und Diagnoseparameter.

    .PARAMETER HostUi
    Optionale Host-UI für Offline-Pester-Tests.

    .OUTPUTS
    PSCustomObject mit Completed, Output, CompletionScope und additiven Update-Zählern.

    .NOTES
    Die Beziehungssammlung wird einmal gelesen; der fokussierte Assessment-Kernel erhält sie als Prefetch und liest sie
    nicht erneut. Raw Graph-Objekte werden nur im strukturierten Ergebnis gehalten, nicht auf die Menü-Pipeline geleitet.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Selection,

        [string] $MasterFqdn = '',

        [string[]] $MemberFqdn = @(),

        [string] $ConfigPath = '',

        [string] $TemplatePrefix = '',

        [string[]] $TargetRelationshipId = @(),

        [ValidateSet('', 'Active', 'Terminated', 'All')]
        [string] $RelationshipStatus = '',

        [Parameter(Mandatory)]
        [hashtable] $CommonOptions,

        [AllowNull()]
        [object] $HostUi = $null
    )

    if ($Selection.Trim() -ne '5') {
        throw "Der Update-Handler verarbeitet nur sichtbare Menüoption [5], nicht '$Selection'."
    }

    $sessionContext = Get-GovernanceToolkitSessionContext -GoverningTenantFqdn $MasterFqdn

    if ($null -eq $sessionContext) {
        throw "Die sichtbare Menüoperation [5] benötigt den bereits authentifizierten Master-Kontext für '$MasterFqdn'."
    }

    $configuredMembers = @(
        Get-SafeArray -InputObject $sessionContext -Name 'ConfiguredMemberMetadata'
    )

    if ($configuredMembers.Count -eq 0) {
        $memberParameters = @{
            ConfigurationPath   = $ConfigPath
            GoverningTenantFqdn = $MasterFqdn
        }
        $configuredMembers = @(Get-GovernanceConfiguredMemberMetadata @memberParameters)
    }

    $resolvedConfiguredMembers = [System.Collections.Generic.List[object]]::new()

    foreach ($configuredMember in $configuredMembers) {
        $memberCopy = $configuredMember.PSObject.Copy()
        $memberTenantId = [string] (
            Get-SafeProperty -InputObject $configuredMember -Name 'TenantId'
        )

        if ($memberTenantId -notmatch $script:GuidPattern) {
            try {
                $resolveParameters = @{
                    Tenant = [string] $configuredMember.MemberTenantFqdn
                }
                $memberTenantId = [string] (Resolve-GovernanceTenantId @resolveParameters)
            }
            catch {
                $registerParameters = @{
                    ErrorRecord = $_
                    Tenant      = [string] $configuredMember.MemberTenantFqdn
                }
                Register-GovernanceOperationError @registerParameters
                $memberTenantId = ''
            }
        }

        $memberCopy.TenantId = $memberTenantId
        $memberIdParameters = @{
            MemberType = 'NoteProperty'
            Name       = 'MemberTenantId'
            Value      = $memberTenantId
            Force      = $true
        }
        $memberCopy | Add-Member @memberIdParameters
        $resolvedConfiguredMembers.Add($memberCopy)
    }

    $relationshipInventory = $null
    $relationshipInventoryComplete = $false
    $relationshipInventoryIssue = ''

    while ($true) {
        $scope = Read-GovernanceUpdateScope -HostUi $HostUi

        if ($null -eq $scope) {
            return [pscustomobject]@{
                Quit      = $false
                Handled   = $true
                Completed = $false
                Planned   = $false
                Output    = @()
            }
        }

        if ($null -eq $relationshipInventory) {
            # Vollständiger Beziehungsbestand mit Paginierungsnachweis. Die Vollständigkeit wird aus Complete und Error
            # abgeleitet und nie angenommen; sie wird an den Vergleich als Beleg weitergereicht.
            $relationshipRead = Use-GovernanceSession -Session $sessionContext.MasterSession -ScriptBlock {
                Get-GovernanceCompleteGraphCollection -Uri $script:RelationshipsEndpoint
            }
            # Nur Beziehungen mit ausdrücklich anderem Governing Tenant werden verworfen; ein fehlendes Feld bleibt
            # erhalten, damit die bestehende Auswertung unverändert weiterarbeitet.
            $relationshipInventory = @(
                $relationshipRead.Items |
                    Where-Object {
                        if ($null -eq $_) {
                            return $false
                        }

                        $entryGoverningId = [string] (Get-SafeProperty -InputObject $_ -Name 'governingTenantId')

                        return (
                            [string]::IsNullOrWhiteSpace($entryGoverningId) -or
                            [string]::Equals(
                                $entryGoverningId,
                                [string] $sessionContext.MasterSession.TenantId,
                                [System.StringComparison]::OrdinalIgnoreCase
                            )
                        )
                    }
            )
            $relationshipInventoryComplete = [bool] $relationshipRead.Complete
            $relationshipInventoryIssue = [string] $relationshipRead.Error
        }

        $activeTenantIds = [System.Collections.Generic.HashSet[string]]::new(
            [System.StringComparer]::OrdinalIgnoreCase
        )

        foreach ($relationship in @($relationshipInventory)) {
            if (
                [string]::Equals(
                    [string] (Get-SafeProperty -InputObject $relationship -Name 'status'),
                    'active',
                    [System.StringComparison]::OrdinalIgnoreCase
                )
            ) {
                $tenantId = [string] (
                    Get-SafeProperty -InputObject $relationship -Name 'governedTenantId'
                )

                if (-not [string]::IsNullOrWhiteSpace($tenantId)) {
                    $null = $activeTenantIds.Add($tenantId)
                }
            }
        }

        $selectedMember = $null

        if ($scope -eq 'OneMaintenanceMember') {
            $eligibleMembers = @(
                $resolvedConfiguredMembers |
                    Where-Object {
                        $tenantId = [string] (
                            Get-SafeProperty -InputObject $_ -Name 'TenantId'
                        )
                        -not [string]::IsNullOrWhiteSpace($tenantId) -and
                        $activeTenantIds.Contains($tenantId)
                    }
            )

            if ($eligibleMembers.Count -eq 0) {
                Write-Log -Level WARN -Message 'Es sind keine onboardeten Member für die Beziehungspflege verfügbar.'
                Write-Log -Message 'Option [1] Invoke-GovernanceTenantOnboarding für die konfigurierten Member verwenden.'
                return [pscustomobject]@{
                    Quit      = $false
                    Handled   = $true
                    Completed = $false
                    Planned   = $false
                    Output    = @()
                }
            }

            $selectionParameters = @{
                ConfiguredMember = $eligibleMembers
                Heading          = 'ONBOARDETEN MEMBER AUSWÄHLEN'
                EmptyMessage     = 'Es sind keine onboardeten Member für die Beziehungspflege verfügbar.'
                HostUi           = $HostUi
            }
            $selectedMember = Read-GovernanceConfiguredMemberSelection @selectionParameters

            if ($null -eq $selectedMember) {
                continue
            }
        }

        $callParams = @{}

        foreach ($key in $CommonOptions.Keys) {
            $callParams[$key] = $CommonOptions[$key]
        }

        $callParams.GoverningTenantFqdn = $MasterFqdn
        $callParams.ConfigurationPath = $ConfigPath
        $callParams.PrefetchedRelationship = $relationshipInventory
        # Der Paginierungsnachweis wird ausdrücklich mitgegeben; ohne ihn unterdrückt der Vergleich die
        # UntrackedTenant-Einstufung, statt Vollständigkeit anzunehmen.
        $callParams.RelationshipInventoryComplete = [bool] $relationshipInventoryComplete
        $callParams.RelationshipInventoryIssue = [string] $relationshipInventoryIssue

        if ($null -ne $selectedMember) {
            $callParams.GovernedTenantFqdn = [string] $selectedMember.MemberTenantFqdn
        }

        $scriptParameters = @{
            ScriptName         = 'Update-GovernanceRelationship.ps1'
            Parameters         = $callParams
            SupportsStateChange = $true
        }
        $output = @(Invoke-GovernanceToolkitScript @scriptParameters)
        # Der gemeinsame Abschlussblock zeigt den Null-Aktions-Ausgang als Ergebniszeile; der Hinweis erscheint nur dort.
        Write-GovernanceMaintenanceUpdateSummary -Result $output -SuppressNoActionNotice
        $overview = Get-GovernanceMaintenanceUpdateOverview -Result $output
        $scopeText = if ($null -ne $selectedMember) {
            $name = [string] $selectedMember.MemberName

            if ([string]::IsNullOrWhiteSpace($name)) {
                [string] $selectedMember.MemberTenantFqdn
            }
            else {
                $name
            }
        }
        else {
            'Alle betroffenen Member'
        }

        return [pscustomobject]@{
            Quit                    = $false
            Handled                 = $true
            Completed               = $true
            Planned                 = $false
            Output                  = $output
            CompletionScope         = $scopeText
            ProcessedMembers        = [int] $overview.ProcessedMembers
            UpdatedMembers          = [int] $overview.UpdatedMembers
            CurrentMembers          = [int] (
                Get-SafeProperty -InputObject $overview -Name 'CurrentMembers' -Default 0
            )
            PartiallyUpdatedMembers = [int] $overview.PartiallyUpdatedMembers
            PendingApprovalMembers  = [int] $overview.PendingApprovalMembers
            SkippedMembers          = [int] (
                Get-SafeProperty -InputObject $overview -Name 'SkippedMembers' -Default 0
            )
            BlockedMembers          = [int] (
                Get-SafeProperty -InputObject $overview -Name 'BlockedMembers' -Default 0
            )
            BlockedItems            = [int] (
                Get-SafeProperty -InputObject $overview -Name 'BlockedItems' -Default 0
            )
            ExcludedItems           = [int] (
                Get-SafeProperty -InputObject $overview -Name 'ExcludedItems' -Default 0
            )
            FailedMembers           = [int] $overview.FailedMembers
            RequestsStillPending    = [int] $overview.RequestsStillPending
            RelationshipsVerified   = [int] (Get-SafeProperty -InputObject $overview -Name 'RelationshipsVerified' -Default 0)
        }
    }
}

function Invoke-GovernanceCleanupMenuOperation {
    <#
    .SYNOPSIS
    Führt sichtbare Menüoption [6] als option-[4]-basierte Bereinigung mit Plan- und Einzelbestätigung aus.

    .DESCRIPTION
    Diese Handlerfunktion zeigt BEREINIGUNGSUMFANG. Bei [1] übergibt sie alle konfigurierten Member an
    Remove-GovernanceRelationshipCandidate.ps1; das fokussierte Skript erzeugt genau ein frisches Option-[4]-Assessment,
    den Bereinigungsplan, die Planfreigabe [F]/[A] und die getippten Einzelbestätigungen. Bei [2] erzeugt der Handler
    das Assessment einmal im bestehenden Master-Kontext, listet ausschließlich konfigurierte Member mit Kandidat,
    blockiertem Element oder bereinigungsrelevantem Ausschluss und übergibt das Assessment als Prefetch, sodass es nicht
    erneut gelesen wird. Freie FQDN-Eingaben gibt es nicht. Historische direkte Actions 6, 8 und 9 bleiben an
    Invoke-GovernanceToolkitSelection gebunden; die Request-Erstellung der historischen Action 6 wird nie aufgerufen.

    .PARAMETER Selection
    Sichtbare Menüauswahl; nur 6 ist zulässig.

    .PARAMETER MasterFqdn
    Authentifizierter Master-FQDN.

    .PARAMETER MemberFqdn
    Nicht verwendeter gemeinsamer Dispatcher-Parameter; die Member-Auswahl erfolgt ausschließlich interaktiv.

    .PARAMETER ConfigPath
    Bereits normalisierter Konfigurationspfad.

    .PARAMETER TemplatePrefix
    Nicht verwendeter gemeinsamer Dispatcher-Parameter.

    .PARAMETER TargetRelationshipId
    Optionale, nur eingrenzende Beziehungs-IDs aus -RelationshipId des Toolkits.

    .PARAMETER RelationshipStatus
    Nicht verwendeter gemeinsamer Dispatcher-Parameter.

    .PARAMETER CommonOptions
    Gemeinsame Engine-, PIM-, Timeout-, Log- und Diagnoseparameter.

    .PARAMETER HostUi
    Optionale Host-UI für Offline-Pester-Tests.

    .OUTPUTS
    PSCustomObject mit Completed, Output, CompletionScope und den Zählern des Abschlussblocks der Option [6].

    .NOTES
    Neu gelernte Rollen-IDs aus dem Assessment werden ergänzend in den Toolkit-Kontext übernommen, damit die spätere
    Delegationsprüfung im Member dieselben Master-Lookups verwendet.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Selection,

        [string] $MasterFqdn = '',

        [string[]] $MemberFqdn = @(),

        [string] $ConfigPath = '',

        [string] $TemplatePrefix = '',

        [string[]] $TargetRelationshipId = @(),

        [ValidateSet('', 'Active', 'Terminated', 'All')]
        [string] $RelationshipStatus = '',

        [Parameter(Mandatory)]
        [hashtable] $CommonOptions,

        [AllowNull()]
        [object] $HostUi = $null
    )

    if ($Selection.Trim() -ne '6') {
        throw "Der Bereinigungs-Handler verarbeitet nur sichtbare Menüoption [6], nicht '$Selection'."
    }

    $sessionContext = Get-GovernanceToolkitSessionContext -GoverningTenantFqdn $MasterFqdn

    if ($null -eq $sessionContext) {
        throw "Die sichtbare Menüoperation [6] benötigt den bereits authentifizierten Master-Kontext für '$MasterFqdn'."
    }

    $relationshipFilter = @(
        $TargetRelationshipId | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() }
    )
    $notCompleted = [pscustomobject]@{
        Quit      = $false
        Handled   = $true
        Completed = $false
        Planned   = $false
        Output    = @()
    }
    $assessmentData = $null

    while ($true) {
        $scope = Read-GovernanceCleanupScope -HostUi $HostUi

        if ($null -eq $scope) {
            return $notCompleted
        }

        $selectedRow = $null

        if ($scope -eq 'OneCleanupMember') {
            if ($null -eq $assessmentData) {
                $assessmentData = Use-GovernanceSession -Session $sessionContext.MasterSession -ScriptBlock {
                    $cleanupAssessmentParameters = @{
                        MasterSession       = $sessionContext.MasterSession
                        GoverningTenantFqdn = $MasterFqdn
                        ConfigurationPath   = $ConfigPath
                    }
                    Get-GovernanceRelationshipCleanupAssessment @cleanupAssessmentParameters
                }

                # Im Assessment gelernte Rollen-IDs ergänzen, ohne bereits gespeicherte Zuordnungen zu entfernen.
                $contextRoleIds = Get-SafeProperty -InputObject $sessionContext -Name 'GovernanceRoleIds'

                if ($contextRoleIds -is [hashtable]) {
                    foreach ($roleKey in @($script:GovernanceRoleIds.Keys)) {
                        if (-not $contextRoleIds.ContainsKey($roleKey)) {
                            $contextRoleIds[$roleKey] = $script:GovernanceRoleIds[$roleKey]
                        }
                    }
                }
            }

            $selectionPlanParameters = @{
                Assessment       = @($assessmentData.Assessment)
                ConfiguredMember = @($assessmentData.ConfiguredMember)
                MasterTenantId   = [string] $sessionContext.MasterSession.TenantId
                CleanupRunId     = [guid]::NewGuid().ToString()
            }
            $selectionPlan = @(New-GovernanceRelationshipCleanupPlan @selectionPlanParameters)
            $selectionRows = @(
                (Get-GovernanceRelationshipCleanupPlanOverview -MemberPlan $selectionPlan).MemberRows |
                    Where-Object { [bool] $_.CleanupRelevant }
            )

            if ($selectionRows.Count -eq 0) {
                Write-Log -Symbol Info -Message 'Es wurden keine sicher beendbaren verwaisten oder leeren Beziehungen gefunden.'

                return $notCompleted
            }

            $selectedRow = Read-GovernanceCleanupMemberSelection -MemberRow $selectionRows -HostUi $HostUi

            if ($null -eq $selectedRow) {
                continue
            }
        }

        $callParams = @{}

        foreach ($key in $CommonOptions.Keys) {
            $callParams[$key] = $CommonOptions[$key]
        }

        $callParams.GoverningTenantFqdn = $MasterFqdn
        $callParams.ConfigurationPath = $ConfigPath

        if ($relationshipFilter.Count -gt 0) {
            $callParams.RelationshipId = $relationshipFilter
        }

        if ($null -ne $selectedRow) {
            $callParams.GovernedTenantFqdn = [string] $selectedRow.MemberTenantFqdn
            $callParams.PrefetchedAssessment = @($assessmentData.Assessment)
        }

        $scriptParameters = @{
            ScriptName          = 'Remove-GovernanceRelationshipCandidate.ps1'
            Parameters          = $callParams
            SupportsStateChange = $true
        }
        $output = @(Invoke-GovernanceToolkitScript @scriptParameters)
        Write-GovernanceRelationshipCleanupSummary -Result $output
        $overview = Get-GovernanceRelationshipCleanupOverview -Result $output
        $scopeText = if ($null -ne $selectedRow) {
            $selectedName = [string] $selectedRow.MemberName

            if ([string]::IsNullOrWhiteSpace($selectedName)) {
                [string] $selectedRow.MemberTenantFqdn
            }
            else {
                $selectedName
            }
        }
        else {
            'Alle betroffenen Member'
        }

        return [pscustomobject]@{
            Quit                    = $false
            Handled                 = $true
            Completed               = $true
            Planned                 = $false
            Output                  = $output
            CompletionScope         = $scopeText
            ProcessedMembers        = [int] $overview.ProcessedMembers
            CleanedMembers          = [int] $overview.CleanedMembers
            PartiallyCleanedMembers = [int] $overview.PartiallyCleanedMembers
            TerminatedRelationships = [int] $overview.Verified
            DeclinedCandidates      = [int] $overview.Declined
            BlockedItems            = [int] $overview.BlockedItems
            StateChangedCandidates  = [int] $overview.StateChanged
            UnverifiedTerminations  = [int] $overview.Unverified
            FailedCandidates        = [int] $overview.Failed
            NotAttemptedCandidates  = [int] $overview.NotAttempted
            MembersWithoutCandidates = [int] $overview.MembersWithoutCandidates
        }
    }
}

function Invoke-GovernanceInteractiveMenuSelection {
    <#
    .SYNOPSIS
    Führt ausschließlich die sichtbaren Zielmenüoperationen [1] bis [7] aus und trennt sie von historischen -Action-Werten.

    .DESCRIPTION
    Diese interaktive Dispatcher-Funktion liest die deklarative Menüdefinition aus Get-GovernanceToolkitMenuOperation.
    [1] und [2] bleiben an Invoke-GovernanceToolkitSelection gebunden, wobei [2] das vollständige Template-Inventar
    anfordert; [3], [4], [5] und [6] verwenden die expliziten Inventar-, Vergleichs-, Update- beziehungsweise
    Bereinigungs-Handler. Die geplante Operation [7] zeigt nur Show-GovernancePlannedOperation und liefert keine
    Geschäftsobjekte. Sichtbare Nummern werden niemals wegen gleicher Ziffer an einen gleich nummerierten historischen
    -Action-Handler durchgereicht.

    .PARAMETER Selection
    Die sichtbare Menüauswahl 1 bis 7 oder Q.

    .PARAMETER MasterFqdn
    Bereits bestätigter FQDN von Master001.

    .PARAMETER MemberFqdn
    Optional vorab bekannte Member-FQDNs für aktive sichtbare Operationen.

    .PARAMETER ConfigPath
    Bereits normalisierter Konfigurationspfad.

    .PARAMETER TemplatePrefix
    Optionaler Präfix-Filter für sichtbare Operation [2].

    .PARAMETER TargetRelationshipId
    Historischer Parameter, der für verfügbare sichtbare Operationen transparent weitergereicht wird.

    .PARAMETER RelationshipStatus
    Historischer Parameter für Legacy-Dispatcher-Kompatibilität.

    .PARAMETER CommonOptions
    Gemeinsame Engine-, PIM-, Timeout-, Log- und Diagnoseoptionen.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für konsistente Offline-Tests.

    .OUTPUTS
    PSCustomObject mit Quit, Handled, Completed, Planned und Output. Geplante Einträge besitzen immer eine leere Output-Sammlung.

    .NOTES
    Eine künftige Operation wird erst aktiv, wenn Availability, ScriptName beziehungsweise der neue explizite Handler
    gemeinsam bereitstehen. Die Funktion ruft bei geplanten Einträgen weder ein Fachskript noch Microsoft Graph auf.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Selection,

        [string] $MasterFqdn = '',

        [string[]] $MemberFqdn = @(),

        [string] $ConfigPath = '',

        [string] $TemplatePrefix = '',

        [string[]] $TargetRelationshipId = @(),

        [ValidateSet('', 'Active', 'Terminated', 'All')]
        [string] $RelationshipStatus = '',

        [Parameter(Mandatory)]
        [hashtable] $CommonOptions,

        [AllowNull()]
        [object] $HostUi = $null
    )

    $choice = $Selection.Trim().ToUpperInvariant()

    if ($choice -eq 'Q') {
        $quitParameters = @{
            Selection            = $choice
            MasterFqdn           = $MasterFqdn
            MemberFqdn           = $MemberFqdn
            ConfigPath           = $ConfigPath
            TemplatePrefix       = $TemplatePrefix
            TargetRelationshipId = $TargetRelationshipId
            RelationshipStatus   = $RelationshipStatus
            CommonOptions        = $CommonOptions
            HostUi               = $HostUi
        }
        return Invoke-GovernanceToolkitSelection @quitParameters
    }

    if ($choice -notin @('1', '2', '3', '4', '5', '6', '7')) {
        Write-Log -Level WARN -Message "Ungültige Menüauswahl '$Selection'. Bitte eine Zahl von 1 bis 7 oder Q eingeben."
        return [pscustomobject]@{
            Quit      = $false
            Handled   = $false
            Completed = $false
            Planned   = $false
            Output    = @()
        }
    }

    $operation = Get-GovernanceToolkitMenuOperation -Number $choice

    if ($null -eq $operation) {
        throw "Für sichtbare Menüoperation '$choice' fehlt die deklarative Definition."
    }

    if ([string] $operation.Availability -eq 'Planned') {
        Show-GovernancePlannedOperation -Operation $operation -HostUi $HostUi
        return [pscustomobject]@{
            Quit      = $false
            Handled   = $true
            Completed = $false
            Planned   = $true
            Output    = @()
        }
    }

    if ([string]::IsNullOrWhiteSpace([string] $operation.Handler)) {
        throw (
            "Die sichtbare Menüoperation [$choice] $($operation.Name) ist als verfügbar markiert, besitzt aber noch " +
            'keinen expliziten interaktiven Handler.'
        )
    }

    $dispatchParameters = @{
        Selection            = $choice
        MasterFqdn           = $MasterFqdn
        MemberFqdn           = $MemberFqdn
        ConfigPath           = $ConfigPath
        TemplatePrefix       = $TemplatePrefix
        TargetRelationshipId = $TargetRelationshipId
        RelationshipStatus   = $RelationshipStatus
        CommonOptions        = $CommonOptions
        HostUi               = $HostUi
    }

    # Die sichtbare Operation [2] zeigt das vollständige Template-Inventar.
    if ($choice -eq '2') {
        $dispatchParameters.TemplateScope = 'All'
    }

    & ([string] $operation.Handler) @dispatchParameters
}

function Start-GovernanceToolkitSession {
    <#
    .SYNOPSIS
    Führt entweder eine direkt per -Action gewählte Operation oder die interaktive Operator-Menüschleife aus.

    .DESCRIPTION
    Diese Steuerungsfunktion bildet den Haupteinstieg von Start-GovernanceToolkit.ps1. Vor dem Menü ermittelt sie
    Master-FQDN, Konfigurationspfad und PIM-Stundendauer, authentifiziert Master001 einmalig und hält Engine sowie
    Master-Sitzung bis zum Ende offen. Erst danach zeigt sie den authentifizierten Kopf und das Hauptmenü. Eine
    fehlgeschlagene Master-Authentifizierung öffnet weder Kopf noch Menü; in interaktiven Sitzungen kann der Operator
    wiederholen oder beenden. Mitgliedsfehler während einzelner Operationen bleiben dagegen auf den betroffenen Member
    begrenzt.

    Nach einer abgeschlossenen sichtbaren Operation [1] bis [6] hält der gemeinsame Abschlussblock die Ausgabe sichtbar
    und bietet neben [H] Hauptmenü zusätzlich [D] Ausgabedetails an. Diese Detailansicht liest ausschließlich das bereits
    ermittelte strukturierte Ergebnis, wiederholt keinen Vorgang, authentifiziert keinen Member, aktiviert keine
    PIM-Rolle und sendet keine Graph-Anfrage. [Z] kehrt zur Zusammenfassung zurück, [H] zum Hauptmenü.

    .PARAMETER InitialAction
    Optional übergebener Aktionswert von der Kommandozeile.

    .PARAMETER MasterFqdn
    Optional vorab bekannter FQDN von Master001.

    .PARAMETER MemberFqdn
    Optional vorab bekannte Member-FQDNs.

    .PARAMETER ConfigPath
    Optional vorab bekannter Pfad zu governanceRelationships.json.

    .PARAMETER TemplatePrefix
    Optionaler Gruppenpräfix-Filter für Menüpunkt [2].

    .PARAMETER TargetRelationshipId
    Optionale Beziehungs-ID(s) für die historische Direktaktion 9 und als rein eingrenzender Filter der Option [6].

    .PARAMETER RelationshipStatus
    Optionaler vorab gesetzter Beziehungsfilter für die Discovery-Menüpunkte [3] und [4].

    .PARAMETER RoleActivationDurationHours
    Veralteter Kompatibilitätsparameter. Bei expliziter Übergabe wird ausschließlich 2 Stunden akzeptiert;
    die PIM-Aktivierung verwendet immer den zentralen Atruvia-Standard von genau zwei Stunden.
    .PARAMETER DurationWasSupplied
    Kennzeichnet, dass -RoleActivationDurationHours auf der Kommandozeile explizit gesetzt wurde.

    .PARAMETER CommonOptions
    Gemeinsame Engine-, PIM-, Timeout-, Log- und Diagnoseoptionen.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für deterministische Offline-Tests der Menüschleife.

    .OUTPUTS
    System.Object. Die von den aufgerufenen Fachoperationen gelieferten Ergebnisobjekte.

    .NOTES
    Die AzureApiEngine wird einmalig beim Startup gestartet und erst im finally-Block der gesamten Sitzung gestoppt.
    #>
    param(
        [string] $InitialAction = '',

        [string] $MasterFqdn = '',

        [string[]] $MemberFqdn = @(),

        [string] $ConfigPath = '',

        [string] $TemplatePrefix = '',

        [string[]] $TargetRelationshipId = @(),

        [ValidateSet('', 'Active', 'Terminated', 'All')]
        [string] $RelationshipStatus = '',

        [ValidateSet('', '2')]
        [string] $RoleActivationDurationHours = '',

        [switch] $DurationWasSupplied,

        [Parameter(Mandatory)]
        [hashtable] $CommonOptions,

        [AllowNull()]
        [object] $HostUi = $null
    )

    if (-not [string]::IsNullOrWhiteSpace($InitialAction)) {
        $normalizedAction = $InitialAction.Trim().ToUpperInvariant()

        if ($normalizedAction -ne 'Q' -and $normalizedAction -notin @('1', '2', '3', '4', '5', '6', '7', '8', '9', '10', '11')) {
            throw "Ungültiger Wert für -Action: '$InitialAction'. Zulässig sind 1 bis 11 oder Q."
        }
    }

    # Master-FQDN und Konfiguration vorab bestimmen. Die PIM-Dauer ist der zentrale Atruvia-Standard und wird nicht abgefragt.
    $resolvedMaster = Read-GovernanceOperatorInput -Prompt 'Master-Tenant FQDN (Master001)' -ParameterName 'GoverningTenantFqdn' -CurrentValue $MasterFqdn -HostUi $HostUi
    $defaultConfiguration = Resolve-ToolkitDefaultConfigurationPath -MasterFqdn $resolvedMaster -CurrentPath $ConfigPath
    $resolvedConfiguration = Read-GovernanceOperatorInput -Prompt 'Pfad zur governanceRelationships.json oder zum Konfigurationsverzeichnis' -ParameterName 'ConfigurationPath' -CurrentValue $ConfigPath -DefaultValue $defaultConfiguration -HostUi $HostUi
    $startupOptions = @{}

    foreach ($key in $CommonOptions.Keys) {
        $startupOptions[$key] = $CommonOptions[$key]
    }

    $sessionContext = $null

    # Master-Authentifizierung und Rollenaktivierung so lange anbieten, bis sie gelingt oder der Operator beendet.
    while ($null -eq $sessionContext) {
        try {
            $contextParameters = @{
                GoverningTenantFqdn       = $resolvedMaster
                ConfigurationPath         = $resolvedConfiguration
                RoleActivationDurationHours = [string] $RoleActivationDurationHours
                DurationWasSupplied       = [bool] $DurationWasSupplied
                CommonOptions             = $startupOptions
                HostUi                    = $HostUi
            }
            $sessionContext = Initialize-GovernanceToolkitContext @contextParameters
            $global:GovernanceToolkitSessionContext = $sessionContext
        }
        catch [System.Management.Automation.PipelineStoppedException] {
            throw
        }
        catch {
            $diagnosticRecord = New-GovernanceDiagnosticRecord -ErrorRecord $_ -Operation 'Master-Authentifizierung/Rollenaktivierung' -BusinessStep 'Erforderliche Master-Rolle sicherstellen' -Tenant $resolvedMaster
            $decision = Invoke-GovernanceErrorDecision -DiagnosticRecord $diagnosticRecord -InitialMasterAuthentication -HostUi $HostUi

            if ($decision -eq 'ExitToolkit') {
                return
            }
        }
    }

    try {
        # Der authentifizierte Kopf wird genau einmal vor dem ersten Menü angezeigt.
        Write-GovernanceToolkitHeader -SessionContext $sessionContext

        # Einzellauf per -Action nach erfolgreichem Startup ausführen.
        if (-not [string]::IsNullOrWhiteSpace($InitialAction)) {
            $dispatchParameters = @{
                Selection            = $InitialAction
                MasterFqdn           = $resolvedMaster
                MemberFqdn           = $MemberFqdn
                ConfigPath           = $sessionContext.ConfigurationPath
                TemplatePrefix       = $TemplatePrefix
                TargetRelationshipId = $TargetRelationshipId
                RelationshipStatus   = $RelationshipStatus
                CommonOptions        = $startupOptions
                HostUi               = $HostUi
            }
            $singleOutcome = Invoke-GovernanceToolkitSelection @dispatchParameters

            if (-not $singleOutcome.Handled) {
                throw "Ungültiger Wert für -Action: '$InitialAction'. Zulässig sind 1 bis 11 oder Q."
            }

            return $singleOutcome.Output
        }

        # Interaktive Menüschleife bis zur Eingabe von Q; Kopf und Startupwerte werden nicht erneut abgefragt.
        while ($true) {
            Show-GovernanceToolkitMenu
            $choice = Read-GovernanceToolkitMenuSelection -HostUi $HostUi
            $menuOperation = if ($choice -ne 'Q') {
                Get-GovernanceToolkitMenuOperation -Number $choice
            }
            else {
                $null
            }
            $operationIdentity = if (
                $null -ne $menuOperation -and
                [string] $menuOperation.Availability -eq 'Planned'
            ) {
                [pscustomobject]@{
                    Operation   = "Geplante Funktion [$choice] anzeigen"
                    BusinessStep = [string] $menuOperation.TargetDescription
                    DisplayName = [string] $menuOperation.Name
                    ResultLabel = 'Angezeigte Ergebnisse'
                }
            }
            elseif ($choice -eq '4') {
                [pscustomobject]@{
                    Operation    = 'Governance-Beziehungen vergleichen'
                    BusinessStep = 'Wartungs- und Onboardingzustand der Beziehungen bewerten'
                    DisplayName  = 'Governance-Beziehungen vergleichen'
                    ResultLabel  = 'Verarbeitete Member'
                }
            }
            elseif ($choice -eq '5') {
                [pscustomobject]@{
                    Operation    = 'Governance-Beziehungen aktualisieren'
                    BusinessStep = 'Geplante Missing- und Stale-Maintenance-Requests erstellen, annehmen und verifizieren'
                    DisplayName  = 'Governance-Beziehungen aktualisieren'
                    ResultLabel  = 'Verarbeitete Member'
                }
            }
            elseif ($choice -eq '6') {
                [pscustomobject]@{
                    Operation    = 'Bereinigungskandidaten beenden'
                    BusinessStep = 'Bestätigte Orphan- und Empty-Beziehungen einzeln prüfen, bestätigen, beenden und verifizieren'
                    DisplayName  = 'Bereinigungskandidaten beenden'
                    ResultLabel  = 'Verarbeitete Member'
                }
            }
            elseif ($choice -ne 'Q') {
                Get-GovernanceToolkitOperationIdentity -Selection $choice
            }
            else {
                $null
            }
            $outcome = $null

            while ($true) {
                Clear-GovernanceOperationError -Tenant $resolvedMaster

                foreach ($configuredMember in @($sessionContext.ConfiguredMembers)) {
                    Clear-GovernanceOperationError -Tenant $configuredMember
                }

                try {
                    $loopParameters = @{
                        Selection            = $choice
                        MasterFqdn           = $resolvedMaster
                        MemberFqdn           = $MemberFqdn
                        ConfigPath           = $sessionContext.ConfigurationPath
                        TemplatePrefix       = $TemplatePrefix
                        TargetRelationshipId = $TargetRelationshipId
                        RelationshipStatus   = $RelationshipStatus
                        CommonOptions        = $startupOptions
                        HostUi               = $HostUi
                    }
                    $outcome = Invoke-GovernanceInteractiveMenuSelection @loopParameters

                    $failedResultWithError = $null
                    # Nur Member-Ergebnisobjekte mit eigenem Status-Schema dürfen die generische Fehlerdiagnostik auslösen.
                    $failedResults = @(Get-GovernanceFailedMemberResult -Output $outcome.Output)

                    foreach ($failedResult in $failedResults) {
                        $failedTenant = [string] (Get-SafeProperty -InputObject $failedResult -Name 'MemberTenantFqdn' -Default '')

                        if ([string]::IsNullOrWhiteSpace($failedTenant)) {
                            $failedTenant = [string] (Get-SafeProperty -InputObject $failedResult -Name 'Member' -Default $resolvedMaster)
                        }

                        $registeredError = Get-GovernanceOperationError -Tenant $failedTenant

                        if ($null -eq $registeredError -and $failedTenant -ne $resolvedMaster) {
                            $registeredError = Get-GovernanceOperationError -Tenant $resolvedMaster
                        }

                        if ($null -ne $registeredError) {
                            $failedResultWithError = [pscustomobject]@{
                                Tenant      = $failedTenant
                                ErrorRecord = $registeredError
                            }
                            break
                        }
                    }

                    if ($null -ne $failedResultWithError) {
                        $diagnosticRecord = New-GovernanceDiagnosticRecord -ErrorRecord $failedResultWithError.ErrorRecord -Operation $operationIdentity.Operation -BusinessStep $operationIdentity.BusinessStep -Tenant $failedResultWithError.Tenant
                        $decision = Invoke-GovernanceErrorDecision -DiagnosticRecord $diagnosticRecord -HostUi $HostUi

                        if ($decision -eq 'Retry') {
                            continue
                        }

                        $outcome = $null
                    }

                    break
                }
                catch [System.Management.Automation.PipelineStoppedException] {
                    throw
                }
                catch {
                    if ($_.Exception.Data.Contains('GovernanceToolkitReturnToMenu')) {
                        $outcome = $null
                        break
                    }

                    $diagnosticRecord = New-GovernanceDiagnosticRecord -ErrorRecord $_ -Operation $operationIdentity.Operation -BusinessStep $operationIdentity.BusinessStep -Tenant $resolvedMaster
                    $decision = Invoke-GovernanceErrorDecision -DiagnosticRecord $diagnosticRecord -HostUi $HostUi

                    if ($decision -eq 'Retry') {
                        continue
                    }

                    $outcome = $null
                    break
                }
            }

            if ($outcome -and $outcome.Quit) {
                Write-Log -Symbol Info -Message 'Governance Relationship Toolkit beendet.'
                break
            }

            if ($null -eq $outcome) {
                # Fehlerdialoge mit [H] kehren wie erfolgreiche Abschlussblöcke sichtbar getrennt zum Hauptmenü zurück.
                Show-GovernanceMainMenuSeparator
            }
            else {
                $operationCompleted = [bool] (
                    Get-SafeProperty -InputObject $outcome -Name 'Completed' -Default $true
                )

                if ($operationCompleted) {
                    # Interaktive Ausgaben bleiben sichtbar, bis H ausdrücklich das nächste Hauptmenü freigibt. Für die
                    # sichtbaren Operationen [1] bis [6] bietet derselbe Block zusätzlich [D] Ausgabedetails an.
                    # Die Ergebniszahl stammt nur aus der bereits ermittelten Outcome-Sammlung; Fachobjekte werden nicht
                    # nach Typ erraten und auch nicht als Rohobjekte auf die Pipeline geschrieben.
                    $completionParameters = @{
                        OperationName = [string] $operationIdentity.DisplayName
                        ResultCount   = @($outcome.Output).Count
                        ResultLabel   = [string] $operationIdentity.ResultLabel
                        HostUi        = $HostUi
                    }

                    # Die sichtbaren Operationen [1] bis [6] verwenden genau einen gemeinsamen Abschlussaufbereiter.
                    # Er leitet Ergebnisbezeichnung und knappe Zähler ausschließlich aus vorhandenen Ergebnisfeldern ab.
                    $completionPresentation = Get-GovernanceOperationCompletionPresentation -Selection $choice -Outcome $outcome

                    if ($null -ne $completionPresentation) {
                        $completionParameters.Outcome = [string] $completionPresentation.Outcome
                        $completionParameters.Summary = @($completionPresentation.Summary)
                    }
                    elseif ($choice -eq '7') {
                        $acceptanceOverview = Get-GovernanceRequestAcceptanceOverview -Result @($outcome.Output)
                        $completionParameters.Summary = @(
                            [pscustomobject]@{ Label = 'Requests angenommen'; Count = $acceptanceOverview.RequestsAccepted }
                            [pscustomobject]@{ Label = 'Erfolgreich verifiziert'; Count = $acceptanceOverview.RelationshipsVerified }
                            [pscustomobject]@{ Label = 'Weiterhin ausstehend'; Count = $acceptanceOverview.RequestsStillPending }
                        )
                    }
                    elseif ($choice -eq '9') {
                        $terminationSummaryParameters = @{
                            Output = @($outcome.Output)
                        }

                        if (@($TargetRelationshipId).Count -gt 0) {
                            $terminationSummaryParameters.RelationshipIdSupplied = $true
                        }

                        $completionParameters.Summary = @(
                            Get-GovernanceCandidateTerminationCompletionSummary @terminationSummaryParameters
                        )
                    }

                    # Die interaktive Ausgabedetails-Ansicht [D] gehört ausschließlich zu den sichtbaren Operationen
                    # [1] bis [6]. Sie erhält das bereits ermittelte Ergebnis und die Präsentationsmetadaten des
                    # Launchers und löst weder eine erneute Fachoperation noch eine Graph-Abfrage aus.
                    if ($choice -in @('1', '2', '3', '4', '5', '6')) {
                        $completionParameters.Selection = [string] $choice
                        $completionParameters.Result = $outcome
                        $completionParameters.Context = Get-SafeProperty -InputObject $outcome -Name 'DetailContext'
                    }

                    # [B] Nicht nachverfolgte Templates bereitstellen gehört ausschließlich zur sichtbaren Option [2]. Das
                    # bereits vollständig gelesene Inventar wird unverändert weitergereicht; die Auswahl löst keine
                    # Anmeldung und keine PIM-Aktivierung aus. Konfigurierte Member und Tenant-Gruppen stammen aus dem
                    # bereits geladenen Sitzungskontext. Der autoritative Onboarding-Zustand wird aus dem vollständigen
                    # Master001-Beziehungsbestand abgeleitet; dieser wird erst bei der ersten Zielauswahl gelesen und
                    # danach aus dem Sitzungszwischenspeicher bedient. Dadurch entsteht kein Graph-Aufruf, solange der
                    # Operator den Bereitstellungsumfang nicht öffnet, und kein vorheriger Lauf von Option [1] ist nötig.
                    if ($choice -eq '2') {
                        $completionParameters.DeploymentTemplate = [object[]] @($outcome.Output)
                        $completionParameters.DeploymentConfiguredMember = [object[]] @(
                            Get-SafeArray -InputObject $sessionContext -Name 'ConfiguredMemberMetadata'
                        )
                        $completionParameters.DeploymentTenantGroup = [object[]] @(
                            Get-GovernanceTemplateDeploymentTenantGroup -SessionContext $sessionContext
                        )
                        $completionParameters.DeploymentSessionContext = $sessionContext
                    }

                    # Die erfolgreichen, rein lesenden Operationen [2], [3] und [4] zeigen ihre vollständige Ausgabe
                    # bereits unmittelbar davor. Der redundante Abschlussblock entfällt deshalb; die gemeinsame
                    # Navigationsschleife bleibt unverändert und bietet weiterhin [B], [D] und [H] an. Option [4] ist
                    # hier ausdrücklich enthalten, weil der Vergleichsbericht bereits Memberzähler, Handlungsbedarf,
                    # Ausnahmebefunde und den UntrackedTenant-Befund vollständig zeigt; ein zweiter Abschlussblock
                    # würde dieselben Angaben wiederholen. Fehlerhafte oder unvollständige Läufe erreichen diesen Zweig
                    # nicht, weil sie über den bestehenden Fehlerdialog mit Diagnosedetails laufen.
                    if ($choice -in @('1', '2', '3', '4')) {
                        $completionParameters.Compact = $true
                    }

                    Show-GovernanceOperationCompletion @completionParameters
                }
                else {
                    # H aus einem Untermenü startet keine Operation; nur der Hauptmenü-Trenner wird gezeigt.
                    Show-GovernanceMainMenuSeparator
                }
            }
        }
    }
    finally {
        Stop-GovernanceToolkitContext -SessionContext $sessionContext
    }
}

if ($MyInvocation.InvocationName -eq '.') {
    return
}

# ---------------------------------------------------------------------------
# Hauptlogik
# ---------------------------------------------------------------------------

Initialize-LogFile -RequestedPath $LogPath
$script:DiagnosticOutput = [bool] $Diagnostic

$commonOptions = @{
    EngineModulePath            = $EngineModulePath
    RoleActivationJustification = $RoleActivationJustification
    RoleActivationTicketNumber  = $RoleActivationTicketNumber
    RoleActivationTicketSystem  = $RoleActivationTicketSystem
    RenewExpiringRole           = [bool] $RenewExpiringRole
    TimeoutMinutes              = $TimeoutMinutes
    LogPath                     = $LogPath
    Diagnostic                  = [bool] $Diagnostic
}

$sessionInvokeParameters = @{
    InitialAction         = $Action
    MasterFqdn            = $GoverningTenantFqdn
    MemberFqdn            = $GovernedTenantFqdn
    ConfigPath            = $ConfigurationPath
    TemplatePrefix        = $Prefix
    TargetRelationshipId = $RelationshipId
    RelationshipStatus   = $RelationshipStatus
    RoleActivationDurationHours = if ($PSBoundParameters.ContainsKey('RoleActivationDurationHours')) { [string] $RoleActivationDurationHours } else { '' }
    DurationWasSupplied   = $PSBoundParameters.ContainsKey('RoleActivationDurationHours')
    CommonOptions         = $commonOptions
}
Start-GovernanceToolkitSession @sessionInvokeParameters
