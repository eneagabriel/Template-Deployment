#Requires -Version 7.6

<#
.SYNOPSIS
    Nimmt offene Governance Requests im Member-Tenant nach Snapshot-Anzeige an und prüft die Beziehung in Master001.

.DESCRIPTION
    Dieses zustandsändernde Reconciliation-Skript (historische Direktaktion 7 im Governance Relationship Toolkit; nicht
    die sichtbare Option [7]) initialisiert die
    AzureApiEngine, authentifiziert automatisch an Master001 sowie am Ziel-Member-Tenant, stellt in beiden Tenants die
    erforderliche Verzeichnisrolle (inkl. GDAP-Delegation im Member) bereit, liest offene Governance Requests im Member,
    zeigt vor jeder Annahme den vollständigen Policy-Snapshot im Rahmen an, nimmt bestätigte Requests über
    Approve-GovernanceRequest (ConfirmImpact High) an und prüft anschließend in Master001 mit Backoff den Status active.

.PARAMETER GoverningTenantFqdn
    Primärer Domänenname (FQDN) oder Tenant-GUID des Master001-Tenants.

.PARAMETER GovernedTenantFqdn
    Primärer Domänenname (FQDN) oder Tenant-GUID des Member-Tenants, dessen offene Requests angenommen werden sollen.

.PARAMETER ConfigurationPath
    Optionaler Pfad zu governanceRelationships.json zur Eingrenzung auf die verwalteten Templates der Gruppe.

.PARAMETER EngineModulePath
    Pfad zum bereitgestellten Modulordner der AzureApiEngine (Standard: Unterordner AzureApiEngine neben dem Skript).

.PARAMETER RoleActivationDurationMinutes
    Optionale PIM-Aktivierungsdauer (1 bis 1440 Minuten); ohne Angabe legt der jeweilige Tenant die Dauer fest.

.PARAMETER RoleActivationJustification
    Begründungstext für eventuell erforderliche PIM-Selbstaktivierungen.

.PARAMETER RoleActivationTicketNumber
    Optionale Ticketnummer für PIM.

.PARAMETER RoleActivationTicketSystem
    Optionales Ticketsystem für PIM.

.PARAMETER RenewExpiringRole
    Erlaubt die Erneuerung bald ablaufender PIM-Rollen in Master001 und im Member-Tenant.

.PARAMETER TimeoutMinutes
    Zeitlimit in Minuten (1 bis 240, Standard 10) je Propagations- und Aktivierungswarteschritt.

.PARAMETER LogPath
    Optionaler Pfad einer UTF-8-Klartext-Protokolldatei.

.PARAMETER Diagnostic
    Zeigt zusätzliche Diagnose-Detailzeilen gedämpft auf der Konsole an.

.OUTPUTS
    PSCustomObject mit Member, Status, Accepted, Verified, Unverified, Pending und Message sowie expliziten Annahme-,
    Übersprung-, Fehler-, Verifikations- und Pending-Zählern. Direktaufrufe zeigen zusätzlich die Zusammenfassung.

.NOTES
    Fragt im interaktiven Lauf je Request einzeln nach (ConfirmImpact High); mit -Confirm:$false entfällt diese Rückfrage.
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
    [ValidateNotNullOrEmpty()]
    [string] $EngineModulePath = (Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine'),

    [Parameter()]
    [ValidateRange(1, 1440)]
    [int] $RoleActivationDurationMinutes,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $RoleActivationJustification = 'Governance-Toolkit: Offene Requests annehmen und prüfen',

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
# Parameterprüfung, Master001- und Member-Sitzung sowie Annahme und Prüfung
# ---------------------------------------------------------------------------

Initialize-LogFile -RequestedPath $LogPath
$script:DiagnosticOutput = [bool] $Diagnostic

$GoverningTenantFqdn = Read-GovernanceOperatorInput -Prompt 'Master-Tenant FQDN (Master001)' -ParameterName 'GoverningTenantFqdn' -CurrentValue $GoverningTenantFqdn
$GovernedTenantFqdn = Read-GovernanceOperatorInput -Prompt 'Member-Tenant FQDN' -ParameterName 'GovernedTenantFqdn' -CurrentValue $GovernedTenantFqdn

if (-not [string]::IsNullOrWhiteSpace($ConfigurationPath)) {
    if (-not (Test-Path -LiteralPath $ConfigurationPath -PathType Leaf)) {
        throw "Die Konfigurationsdatei existiert nicht: $ConfigurationPath"
    }

    $null = Read-GovernanceConfiguration -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
}

$hasExplicitDuration = $PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')

$masterOperationParameters = @{
    GoverningTenantFqdn         = $GoverningTenantFqdn
    EngineModulePath            = $EngineModulePath
    OperationTitle              = 'Offene Governance Requests annehmen und prüfen'
    RoleActivationJustification = $RoleActivationJustification
    RoleActivationTicketNumber  = $RoleActivationTicketNumber
    RoleActivationTicketSystem  = $RoleActivationTicketSystem
    RenewExpiringRole           = [bool] $RenewExpiringRole
    TimeoutMinutes              = $TimeoutMinutes
    Operation                   = {
        param($masterSession, $engine, $timeoutSeconds)

        # Vor der Member-Anmeldung Beziehungen des Members in Master001 lesen, damit Rollen-IDs für GDAP bekannt sind.
        $resolvedMemberId = [string] (Resolve-GovernanceTenantId -Tenant $GovernedTenantFqdn)

        if ($resolvedMemberId) {
            $null = @(Get-GovernanceRelationship -GovernedTenantId $resolvedMemberId -GoverningTenantId $masterSession.TenantId)
        }

        $memberOperationParameters = @{
            MasterSession               = $masterSession
            Engine                      = $engine
            GovernedTenantFqdn          = $GovernedTenantFqdn
            AccessCapability            = 'RequestAcceptance'
            RoleActivationJustification = $RoleActivationJustification
            RoleActivationTicketNumber  = $RoleActivationTicketNumber
            RoleActivationTicketSystem  = $RoleActivationTicketSystem
            RenewExpiringRole           = [bool] $RenewExpiringRole
            TimeoutSeconds              = $timeoutSeconds
            Operation                   = {
                param($memberSession)

                Invoke-StandaloneRequestAcceptance -MemberSession $memberSession -MasterSession $masterSession -ConfigurationPath $ConfigurationPath -TimeoutSeconds $timeoutSeconds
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

$acceptanceResult = Invoke-MasterGovernanceOperation @masterOperationParameters

if ($null -eq (Get-GovernanceToolkitSessionContext -GoverningTenantFqdn $GoverningTenantFqdn)) {
    Write-GovernanceRequestAcceptanceSummary -Result @($acceptanceResult)
}

$acceptanceResult

if (
    $null -eq (Get-GovernanceToolkitSessionContext -GoverningTenantFqdn $GoverningTenantFqdn) -and
    $null -ne $acceptanceResult -and
    $acceptanceResult.Status -eq 'Failed'
) {
    exit 1
}
