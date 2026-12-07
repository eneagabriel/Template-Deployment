#Requires -Version 7.6

<#
.SYNOPSIS
    Sichtbare Option [6]: Beendet bestätigte verwaiste (Orphan) oder leere (Empty) Governance-Beziehungen einzeln und sicher.

.DESCRIPTION
    Dieses fokussierte Skript ist der Einstiegspunkt der sichtbaren Option [6] Remove-GovernanceRelationshipCandidate im
    Governance Relationship Toolkit und kann auch direkt aufgerufen werden. Es beendet niemals beliebige Beziehungen
    eines Member-Tenants, onboardet keinen Member, legt keine Requests an, nimmt keine Requests an, aktualisiert keine
    Missing- oder Stale-Beziehung und ändert governanceRelationships.json nicht. Der Ablauf:
      1. Master001 wird mit dem Leseumfang von Option [4] angemeldet. Genau ein frisches Option-[4]-Assessment
         (Invoke-GovernanceMaintenanceAssessment) liefert Beziehungs-, Template- und Inventarnachweise.
      2. Kandidaten sind ausschließlich aktive Orphan-Beziehungen (die Template-ID fehlt im vollständig gelesenen
         Master-Inventar) und Empty-Beziehungen (das aktuelle Template liefert nachweislich gültige, leere Rollen- und
         Anwendungszuweisungen) mit createdType approvedByAdmin und eindeutiger Beziehungs-ID. OtherGroup, default,
         addOnTenant, Current, Missing, Stale, Duplikate, unsichere Requests und unvollständige Daten werden
         ausgeschlossen oder blockiert und nie beendet.
      3. Der BEREINIGUNGSPLAN zeigt jede Beziehung samt Entfernungsumfang. [F] erlaubt ausschließlich Member-Anmeldung,
         exakte ID-Revalidierung und Einzelbestätigung; [A] bricht ohne Änderung ab.
      4. Je Member mit Kandidaten erfolgt genau eine Anmeldung (Beziehungsverwaltung: TenantGovernance-Relationship.
         ReadWrite.All plus PIM-Scopes, keine Einladungs-, Request- oder Settings-Prüfung). Jede Beziehung wird
         unmittelbar vorher per exakter ID im Master geprüft und verlangt die getippten ersten 8 Zeichen ihrer ID; [A]
         lehnt genau diesen Kandidaten ab, [S] hält den Lauf an.
      5. Die Rolle Tenant Governance Relationship Administrator (ersatzweise Global Administrator; Tenant Governance
         Administrator genügt nicht) wird erst nach der ersten gültigen Bestätigung bereitgestellt. Der Schutz vor
         Selbstaussperrung bleibt aktiv; Trägerbeziehungen werden zuletzt verarbeitet.
      6. Ein einzelner PATCH mit client-request-id beendet genau die bestätigte ID. Erfolg gilt nur, wenn dieselbe
         Beziehung danach den Status terminated besitzt; HTTP 404, fehlende oder andere nicht aktive Zustände sind
         keine verifizierte Beendigung.
    -WhatIf, -Confirm:$false und nicht interaktive Sitzungen zeigen nur den Plan: keine Member-Anmeldung, kein PATCH.
    Mit -LegacyCandidateTermination läuft unverändert der historische Pfad der Direktaktion 9 (Invoke-TerminationPhase).

.PARAMETER GoverningTenantFqdn
    Primärer Domänenname (FQDN) oder Tenant-GUID des Master001-Tenants.

.PARAMETER GovernedTenantFqdn
    Optional genau ein konfigurierter Member-FQDN. Ohne Angabe werden alle konfigurierten Member bewertet und nur Member
    mit sicheren Kandidaten angemeldet. Im historischen Modus (-LegacyCandidateTermination) ist der Member Pflicht.

.PARAMETER ConfigurationPath
    Pfad zur Konfigurationsdatei governanceRelationships.json des Masters oder zu ihrem Verzeichnis.

.PARAMETER RelationshipId
    Optionale, ausdrücklich übergebene Eingrenzung auf IDs bereits ermittelter Orphan-/Empty-Kandidaten. Andere
    Beziehungen werden dadurch nie beendbar; nicht ausgewählte Kandidaten erscheinen als ausgeschlossen (NotSelected).
    Der Operator wird niemals nach einer freien Beziehungs-ID gefragt.

.PARAMETER PrefetchedAssessment
    Interner, im sichtbaren Menühandler in diesem Lauf bereits erzeugter Option-[4]-Assessment-Bestand.

.PARAMETER LegacyCandidateTermination
    Führt den historischen Pfad der Direktaktion 9 mit unverändertem Ergebnisvertrag aus.

.PARAMETER EngineModulePath
    Pfad zum bereitgestellten Modulordner der AzureApiEngine (Standard: Unterordner AzureApiEngine neben dem Skript).

.PARAMETER RoleActivationDurationMinutes
    Optionale PIM-Aktivierungsdauer (1 bis 1440 Minuten); ohne Angabe legt der Tenant die Dauer fest.

.PARAMETER RoleActivationJustification
    Begründungstext für eventuell erforderliche PIM-Selbstaktivierungen.

.PARAMETER RoleActivationTicketNumber
    Optionale Ticketnummer für PIM.

.PARAMETER RoleActivationTicketSystem
    Optionales Ticketsystem für PIM.

.PARAMETER RenewExpiringRole
    Erlaubt die Erneuerung bald ablaufender PIM-Rollen.

.PARAMETER TimeoutMinutes
    Zeitlimit in Minuten (1 bis 240, Standard 10) je Propagations-, Aktivierungs- und Verifikationswarteschritt.

.PARAMETER LogPath
    Optionaler Pfad einer UTF-8-Klartext-Protokolldatei.

.PARAMETER Diagnostic
    Zeigt zusätzliche Diagnose-Detailzeilen gedämpft auf der Konsole an.

.OUTPUTS
    Standard (Option [6]): PSCustomObject je ausgewähltem Member mit CleanupRunId, AssessmentCapturedAt,
    InitiatingAccount, MemberName, MemberTenantFqdn, MemberTenantId, Status (Clean, Terminated, PartiallyTerminated,
    Declined, Blocked, Failed, WhatIf, ConfirmationRequired oder Stopped), Kandidatenzählern, ExcludedItems,
    BlockedItems, Items sowie den historischen Feldern Member, Terminated, Failed, Skipped, Declined, Message und
    LegacyStatus. Mit -LegacyCandidateTermination: PSCustomObject mit Member, Status (Ready, Planned oder Failed),
    Terminated, Failed, Skipped, Declined und Message.

.NOTES
    Eine leere Kandidatenmenge ist ein erfolgreiches Ergebnis ohne Zustandsänderung. Das Beenden verwendet niemals
    ShouldProcess; -Confirm:$false ist keine Freigabe und beendet nichts. Bei direktem Aufruf ohne Toolkit-Kontext
    zeigt das Skript BEREINIGUNGSERGEBNIS selbst an und setzt den Exitcode 1, wenn ein Member Failed ist.
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter()]
    [string] $GoverningTenantFqdn = '',

    [Parameter()]
    [string] $GovernedTenantFqdn = '',

    [Parameter()]
    [string] $ConfigurationPath = '',

    [Parameter()]
    [string[]] $RelationshipId = @(),

    [Parameter()]
    [AllowEmptyCollection()]
    [object[]] $PrefetchedAssessment = @(),

    [Parameter()]
    [switch] $LegacyCandidateTermination,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $EngineModulePath = (Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine'),

    [Parameter()]
    [ValidateRange(1, 1440)]
    [int] $RoleActivationDurationMinutes,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $RoleActivationJustification = 'Governance-Toolkit: Verwaiste oder leere Beziehungen beenden',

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

$toolkitDirectory = Join-Path -Path $PSScriptRoot -ChildPath 'GovernanceToolkit'
foreach ($moduleFile in @('Diagnostics.ps1', 'Console.ps1', 'Engine.ps1', 'Authentication.ps1', 'Pim.ps1', 'Templates.ps1', 'Relationships.ps1', 'Termination.ps1')) {
    . (Join-Path -Path $toolkitDirectory -ChildPath $moduleFile)
}

if ($MyInvocation.InvocationName -eq '.') {
    return
}

# ---------------------------------------------------------------------------
# Sichtbare Option [6] oder historischer Pfad der Direktaktion 9
# ---------------------------------------------------------------------------

Initialize-LogFile -RequestedPath $LogPath
$script:DiagnosticOutput = [bool] $Diagnostic

# Die historische Direktaktion 9 übergibt -LegacyCandidateTermination und behält Ablauf und Ergebnisvertrag unverändert.
if ($LegacyCandidateTermination) {
    $GoverningTenantFqdn = Read-GovernanceOperatorInput -Prompt 'Master-Tenant FQDN (Master001)' -ParameterName 'GoverningTenantFqdn' -CurrentValue $GoverningTenantFqdn
    $GovernedTenantFqdn = Read-GovernanceOperatorInput -Prompt 'Member-Tenant FQDN' -ParameterName 'GovernedTenantFqdn' -CurrentValue $GovernedTenantFqdn

    $defaultConfigPath = Join-Path -Path $PSScriptRoot -ChildPath (Join-Path -Path $GoverningTenantFqdn -ChildPath 'governanceRelationships.json')
    $suggestedConfig = if (Test-Path -LiteralPath $defaultConfigPath -PathType Leaf) { $defaultConfigPath } else { '' }
    $ConfigurationPath = Read-GovernanceOperatorInput -Prompt 'Pfad zu governanceRelationships.json' -ParameterName 'ConfigurationPath' -CurrentValue $ConfigurationPath -DefaultValue $suggestedConfig

    if (-not (Test-Path -LiteralPath $ConfigurationPath -PathType Leaf)) {
        throw "Die Konfigurationsdatei existiert nicht: $ConfigurationPath"
    }

    $null = @(Get-GovernedTenantList -GovernedTenantFqdn @($GovernedTenantFqdn) -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn)
    $hasExplicitDuration = $PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')

    $masterOperationParameters = @{
        GoverningTenantFqdn         = $GoverningTenantFqdn
        EngineModulePath            = $EngineModulePath
        OperationTitle              = 'Verwaiste oder leere Governance-Beziehungen beenden'
        RoleActivationJustification = $RoleActivationJustification
        RoleActivationTicketNumber  = $RoleActivationTicketNumber
        RoleActivationTicketSystem  = $RoleActivationTicketSystem
        RenewExpiringRole           = [bool] $RenewExpiringRole
        TimeoutMinutes              = $TimeoutMinutes
        Operation                   = {
            param($masterSession, $engine, $timeoutSeconds)

            # Member-Plan und Kandidaten zunächst in Master001 ermitteln, bevor eine Member-Anmeldung geöffnet wird.
            $configuration = Read-GovernanceConfiguration -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
            $tenantGroups = @(Get-TenantGroupList -Configuration $configuration)
            $memberId = [string] (Resolve-GovernanceTenantId -Tenant $GovernedTenantFqdn)
            $plan = Get-MemberPlan -MemberFqdn $GovernedTenantFqdn -MemberTenantId $memberId -MasterTenantId $masterSession.TenantId

            if ($plan.Error) {
                throw $plan.Error
            }

            $assignments = @{
                $GovernedTenantFqdn = (Resolve-MemberTenantGroup -MemberFqdn $GovernedTenantFqdn -MemberTenantId $memberId -TenantGroup $tenantGroups -ConfigurationPath $ConfigurationPath)
            }
            Invoke-TemplateDiscovery -Plan @($plan) -Assignment $assignments

            if ($plan.Error -and -not $plan.TemplatesLoaded) {
                throw $plan.Error
            }

            $relationships = @(Get-GovernanceRelationship -GovernedTenantId $memberId -GoverningTenantId $masterSession.TenantId)
            $reconciliation = Get-ReconciliationPlan -Template @($plan.Templates) -KnownTemplate @($plan.KnownTemplates) -Relationship $relationships
            $discoveredCandidates = @(Get-TerminationCandidate -Reconciliation $reconciliation -TemplatesLoaded ([bool] $plan.TemplatesLoaded))
            Write-TerminationCandidateList -Member $GovernedTenantFqdn -Candidate $discoveredCandidates

            $selectedIds = @(
                foreach ($idEntry in @($RelationshipId)) {
                    if (-not [string]::IsNullOrWhiteSpace($idEntry)) { $idEntry.Trim() }
                }
            )

            if ($discoveredCandidates.Count -eq 0) {
                return [pscustomobject]@{
                    Member     = $GovernedTenantFqdn
                    Status     = 'Ready'
                    Terminated = 0
                    Failed     = @()
                    Skipped    = 0
                    Declined   = 0
                    Message    = 'Keine verwaisten (Orphan) oder leeren (Empty) Beziehungen zum Beenden vorhanden.'
                }
            }

            # Member-Sitzung öffnen und Invoke-TerminationPhase mit Einzelbestätigung je Beziehung ausführen.
            $memberOperationParameters = @{
                MasterSession               = $masterSession
                Engine                      = $engine
                GovernedTenantFqdn          = $GovernedTenantFqdn
                AccessCapability            = 'TokenValidationOnly'
                RoleActivationJustification = $RoleActivationJustification
                RoleActivationTicketNumber  = $RoleActivationTicketNumber
                RoleActivationTicketSystem  = $RoleActivationTicketSystem
                RenewExpiringRole           = [bool] $RenewExpiringRole
                TimeoutSeconds              = $timeoutSeconds
                Operation                   = {
                    param($memberSession)

                    $terminationParameters = @{
                        MemberSession               = $memberSession
                        MasterSession               = $masterSession
                        Plan                        = $plan
                        InitialCandidates           = $discoveredCandidates
                        SelectedRelationshipId      = $selectedIds
                        RoleActivationJustification = $RoleActivationJustification
                        RoleActivationTicketNumber  = $RoleActivationTicketNumber
                        RoleActivationTicketSystem  = $RoleActivationTicketSystem
                        RenewExpiringRole           = [bool] $RenewExpiringRole
                        TimeoutSeconds              = $timeoutSeconds
                    }

                    if ($hasExplicitDuration) {
                        $terminationParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
                    }

                    $outcome = Invoke-TerminationPhase @terminationParameters
                    $failedList = @($outcome.Failed)
                    $roleFail = [string] (Get-SafeProperty -InputObject $outcome -Name 'RoleFailure' -Default '')
                    $status = if ($WhatIfPreference) {
                        'Planned'
                    }
                    elseif ($failedList.Count -gt 0 -or -not [string]::IsNullOrWhiteSpace($roleFail)) {
                        'Failed'
                    }
                    else {
                        'Ready'
                    }
                    $msg = if (-not [string]::IsNullOrWhiteSpace($roleFail)) {
                        $roleFail
                    }
                    elseif ($failedList.Count -gt 0) {
                        "Das Beenden ist für $($failedList.Count) Beziehung(en) fehlgeschlagen."
                    }
                    else {
                        "Beendigungsphase abgeschlossen: Terminated $($outcome.Terminated), Skipped $($outcome.Skipped), Declined $($outcome.Declined)."
                    }

                    [pscustomobject]@{
                        Member     = $GovernedTenantFqdn
                        Status     = $status
                        Terminated = [int] $outcome.Terminated
                        Failed     = $failedList
                        Skipped    = [int] $outcome.Skipped
                        Declined   = [int] $outcome.Declined
                        Message    = $msg
                    }
                }
            }

            if ($hasExplicitDuration) {
                $memberOperationParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
            }

            Invoke-MemberGovernanceOperation @memberOperationParameters
        }
    }

    if ($hasExplicitDuration) {
        $masterOperationParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
    }

    $terminationResult = Invoke-MasterGovernanceOperation @masterOperationParameters
    $terminationResult

    if (
        $null -eq (Get-GovernanceToolkitSessionContext -GoverningTenantFqdn $GoverningTenantFqdn) -and
        $null -ne $terminationResult -and
        $terminationResult.Status -eq 'Failed'
    ) {
        exit 1
    }

    return
}

# Sichtbare Option [6]: Master und Konfiguration bestimmen; leerer Member-Filter bedeutet alle konfigurierten Member.
$masterInputParameters = @{
    Prompt        = 'Master-Tenant FQDN (Master001)'
    ParameterName = 'GoverningTenantFqdn'
    CurrentValue  = $GoverningTenantFqdn
}
$GoverningTenantFqdn = Read-GovernanceOperatorInput @masterInputParameters
$defaultConfigPath = Join-Path -Path $PSScriptRoot -ChildPath (Join-Path -Path $GoverningTenantFqdn -ChildPath 'governanceRelationships.json')
$suggestedConfig = if (Test-Path -LiteralPath $defaultConfigPath -PathType Leaf) { $defaultConfigPath } else { '' }
$configurationInputParameters = @{
    Prompt        = 'Pfad zu governanceRelationships.json'
    ParameterName = 'ConfigurationPath'
    CurrentValue  = $ConfigurationPath
    DefaultValue  = $suggestedConfig
}
$ConfigurationPath = Read-GovernanceOperatorInput @configurationInputParameters
$ConfigurationPath = Resolve-GovernanceConfigurationFilePath -ConfigurationPath $ConfigurationPath
$null = Read-GovernanceConfiguration -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn

# WhatIf, -Confirm:$false und nicht interaktive Sitzungen erhalten keine Entscheidungsanbieter und beenden nichts.
$cleanupInteractionMode = Get-TerminationPromptMode
$cleanupPlanDecisionProvider = $null
$cleanupCandidateDecisionProvider = $null

if ($cleanupInteractionMode -eq 'Ask') {
    $cleanupPlanDecisionProvider = {
        param($PlanOverview)

        Read-GovernanceCleanupPlanDecision -Overview $PlanOverview
    }
    $cleanupCandidateDecisionProvider = {
        param($CandidateItem)

        Read-GovernanceCleanupCandidateConfirmation -Item $CandidateItem
    }
}

$cleanupMembers = @($GovernedTenantFqdn | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() })
$cleanupRelationshipFilter = @(
    $RelationshipId | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() }
)
$cleanupTimeoutSeconds = $TimeoutMinutes * 60
$prefetchedAssessmentWasSupplied = $PSBoundParameters.ContainsKey('PrefetchedAssessment')
$explicitDurationWasSupplied = $PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')
$operationParameters = @{
    GoverningTenantFqdn         = $GoverningTenantFqdn
    EngineModulePath            = $EngineModulePath
    OperationTitle              = 'Verwaiste oder leere Governance-Beziehungen beenden'
    RoleActivationJustification = $RoleActivationJustification
    RoleActivationTicketNumber  = $RoleActivationTicketNumber
    RoleActivationTicketSystem  = $RoleActivationTicketSystem
    RenewExpiringRole           = [bool] $RenewExpiringRole
    TimeoutMinutes              = $TimeoutMinutes
    AccessCapability            = 'ComparisonRead'
    Operation                   = {
        param($masterSession, $engine)

        $cleanupParameters = @{
            MasterSession               = $masterSession
            Engine                      = $engine
            GoverningTenantFqdn         = $GoverningTenantFqdn
            ConfigurationPath           = $ConfigurationPath
            GovernedTenantFqdn          = $cleanupMembers
            RelationshipId              = $cleanupRelationshipFilter
            InteractionMode             = $cleanupInteractionMode
            PlanDecisionProvider        = $cleanupPlanDecisionProvider
            CandidateDecisionProvider   = $cleanupCandidateDecisionProvider
            TimeoutSeconds              = $cleanupTimeoutSeconds
            RoleActivationJustification = $RoleActivationJustification
            RoleActivationTicketNumber  = $RoleActivationTicketNumber
            RoleActivationTicketSystem  = $RoleActivationTicketSystem
            RenewExpiringRole           = [bool] $RenewExpiringRole
        }

        if ($prefetchedAssessmentWasSupplied) {
            $cleanupParameters.PrefetchedAssessment = $PrefetchedAssessment
        }

        if ($explicitDurationWasSupplied) {
            $cleanupParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
        }

        @(Invoke-GovernanceRelationshipCleanup @cleanupParameters)
    }
}

if ($explicitDurationWasSupplied) {
    $operationParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
}

$cleanupResults = @(Invoke-MasterGovernanceOperation @operationParameters)
$cleanupToolkitContext = Get-GovernanceToolkitSessionContext -GoverningTenantFqdn $GoverningTenantFqdn

# Im interaktiven Toolkit rendert der Menühandler das Ergebnis; direkte Aufrufe erhalten dieselbe Übersicht hier.
if ($null -eq $cleanupToolkitContext) {
    Write-GovernanceRelationshipCleanupSummary -Result $cleanupResults
}

$cleanupResults

if ($null -eq $cleanupToolkitContext -and @($cleanupResults | Where-Object { [string] $_.Status -eq 'Failed' }).Count -gt 0) {
    exit 1
}
