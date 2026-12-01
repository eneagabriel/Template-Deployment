#Requires -Version 7.6

<#
.SYNOPSIS
    Beendet ausschließlich verwaiste (Orphan) oder leere (Empty) Governance-Beziehungs-Kandidaten mit individueller Bestätigung.

.DESCRIPTION
    Dieses zustandsändernde Reconciliation-Skript (Menüpunkt [9] im Governance Relationship Toolkit) beendet niemals
    beliebige Beziehungen eines Member-Tenants. Es führt ausschließlich die bereits als Orphan oder Empty
    klassifizierten Kandidaten über die identische Sicherheitslogik von Invoke-TerminationPhase aus:
      1. Master001 liest Konfiguration, Templates und aktive Beziehungen, klassifiziert die Beziehungen und ermittelt
         ausschließlich Orphan-/Empty-Kandidaten. Current, Stale, PendingRequest und OtherGroup bleiben unverändert.
      2. Eine ausdrücklich per Parameter gelieferte -RelationshipId grenzt nur innerhalb dieser bereits ermittelten
         Kandidatenmenge ein; sie kann keinen nicht qualifizierten Beziehungsdatensatz auswählbar machen. Im Toolkit
         wird keine Beziehungs-ID abgefragt: Ohne Parameter werden alle gefundenen Kandidaten einzeln bestätigt.
      3. Im Member-Tenant werden Scope (TenantGovernance-Relationship.ReadWrite.All) und Beendigungsrolle (Tenant
         Governance Relationship Administrator, ersatzweise Global Administrator) geprüft.
      4. Jeder Kandidat verlangt einzeln die exakte Eingabe der ersten acht Zeichen seiner Beziehungs-ID; unter -WhatIf,
         mit -Confirm:$false oder in nicht interaktiven Sitzungen wird niemals etwas beendet.
      5. Vor jedem PATCH prüft Select-CurrentTermination erneut gegen Master001, Get-TerminationLockout verhindert eine
         GDAP-Selbstaussperrung, und Confirm-RelationshipTerminated verifiziert die Beendigung in Master001.

.PARAMETER GoverningTenantFqdn
    Primärer Domänenname (FQDN) oder Tenant-GUID des Master001-Tenants.

.PARAMETER GovernedTenantFqdn
    Primärer Domänenname (FQDN) oder Tenant-GUID des betroffenen Member-Tenants.

.PARAMETER ConfigurationPath
    Pfad zur Konfigurationsdatei governanceRelationships.json des Masters.

.PARAMETER RelationshipId
    Optionale, ausdrücklich übergebene Eingrenzung auf IDs bereits ermittelter Orphan-/Empty-Kandidaten. Andere
    Beziehungen werden abgewiesen; der Operator wird niemals nach einer freien Beziehungs-ID gefragt.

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
    Zeitlimit in Minuten (1 bis 240, Standard 10) je Propagations- und Aktivierungswarteschritt.

.PARAMETER LogPath
    Optionaler Pfad einer UTF-8-Klartext-Protokolldatei.

.PARAMETER Diagnostic
    Zeigt zusätzliche Diagnose-Detailzeilen gedämpft auf der Konsole an.

.OUTPUTS
    PSCustomObject mit Member, Status (Ready, Planned oder Failed), Terminated, Failed, Skipped, Declined und Message.

.NOTES
    Eine leere Kandidatenmenge ist ein erfolgreiches Ergebnis ohne Zustandsänderung. Verwendet für das eigentliche
    Beenden niemals ShouldProcess; -Confirm:$false überspringt alle Beendigungen sicher.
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
# Konfiguration prüfen, Kandidat auswählen und Beendigungsphase ausführen
# ---------------------------------------------------------------------------

Initialize-LogFile -RequestedPath $LogPath
$script:DiagnosticOutput = [bool] $Diagnostic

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
