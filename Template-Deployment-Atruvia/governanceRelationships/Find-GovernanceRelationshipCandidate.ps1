#Requires -Version 7.6

<#
.SYNOPSIS
    Ermittelt in Master001 rein lesend alle verwaisten (Orphan) und leeren (Empty) Governance-Beziehungen.

.DESCRIPTION
    Dieses Discovery-Skript (historische Direktaktion 8 im Governance Relationship Toolkit; nicht die sichtbare
    Option [6]) initialisiert die AzureApiEngine,
    authentifiziert automatisch an Master001, liest Policy Templates und aktive Beziehungen für einen oder alle
    konfigurierten Member-Tenants und identifiziert über Get-ReconciliationPlan und Get-TerminationCandidate sämtliche
    Beziehungen vom Typ Orphan (kein zugehöriges Template in Master001) und Empty (verwaltetes Template ohne Rollen und
    ohne Anwendungen). Es arbeitet strikt schreibfrei, meldet sich an keinem Member an und stellt keine Rückfragen.

.PARAMETER GoverningTenantFqdn
    Primärer Domänenname (FQDN) oder Tenant-GUID des Master001-Tenants.

.PARAMETER GovernedTenantFqdn
    Optionale Eingrenzung auf einen oder mehrere Member-FQDNs aus der Konfigurationsdatei.

.PARAMETER ConfigurationPath
    Pfad zur Konfigurationsdatei governanceRelationships.json des Masters.

.PARAMETER EngineModulePath
    Pfad zum bereitgestellten Modulordner der AzureApiEngine (Standard: Unterordner AzureApiEngine neben dem Skript).

.PARAMETER RoleActivationDurationMinutes
    Optionale PIM-Aktivierungsdauer (1 bis 1440 Minuten); ohne Angabe legt Master001 die Dauer fest.

.PARAMETER RoleActivationJustification
    Begründungstext für eine eventuell erforderliche PIM-Selbstaktivierung in Master001.

.PARAMETER RoleActivationTicketNumber
    Optionale Ticketnummer für PIM in Master001.

.PARAMETER RoleActivationTicketSystem
    Optionales Ticketsystem für PIM in Master001.

.PARAMETER RenewExpiringRole
    Erlaubt die Erneuerung einer bald ablaufenden PIM-Rolle in Master001.

.PARAMETER TimeoutMinutes
    Zeitlimit in Minuten (1 bis 240, Standard 10) für PIM-Wartezeiten.

.PARAMETER LogPath
    Optionaler Pfad einer UTF-8-Klartext-Protokolldatei.

.PARAMETER Diagnostic
    Zeigt zusätzliche Diagnose-Detailzeilen gedämpft auf der Konsole an.

.OUTPUTS
    PSCustomObject je gefundenem Kandidaten mit Id, PolicyId, Version, Kind (Orphan oder Empty), TemplateName,
    CreatedUtc, RoleNames, Applications, Relationship, Decision, Member und MemberTenantId.

.NOTES
    Rein lesende Discovery-Operation; Systembeziehungen (default), addOnTenant und OtherGroup werden niemals als Kandidat geliefert.
#>

[CmdletBinding()]
param(
    [Parameter()]
    [string] $GoverningTenantFqdn = '',

    [Parameter()]
    [string[]] $GovernedTenantFqdn = @(),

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
    [string] $RoleActivationJustification = 'Governance-Toolkit: Orphan- und Empty-Beziehungen suchen',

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
# Konfiguration prüfen und Kandidaten rein lesend in Master001 ermitteln
# ---------------------------------------------------------------------------

Initialize-LogFile -RequestedPath $LogPath
$script:DiagnosticOutput = [bool] $Diagnostic

$GoverningTenantFqdn = Read-GovernanceOperatorInput -Prompt 'Master-Tenant FQDN (Master001)' -ParameterName 'GoverningTenantFqdn' -CurrentValue $GoverningTenantFqdn

$defaultConfigPath = Join-Path -Path $PSScriptRoot -ChildPath (Join-Path -Path $GoverningTenantFqdn -ChildPath 'governanceRelationships.json')
$suggestedConfig = if (Test-Path -LiteralPath $defaultConfigPath -PathType Leaf) { $defaultConfigPath } else { '' }
$ConfigurationPath = Read-GovernanceOperatorInput -Prompt 'Pfad zu governanceRelationships.json' -ParameterName 'ConfigurationPath' -CurrentValue $ConfigurationPath -DefaultValue $suggestedConfig

if (-not (Test-Path -LiteralPath $ConfigurationPath -PathType Leaf)) {
    throw "Die Konfigurationsdatei existiert nicht: $ConfigurationPath"
}

$targetMembers = @(Get-GovernedTenantList -GovernedTenantFqdn $GovernedTenantFqdn -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn)
Assert-MemberLimit -Member $targetMembers

$operationParameters = @{
    GoverningTenantFqdn         = $GoverningTenantFqdn
    EngineModulePath            = $EngineModulePath
    OperationTitle              = 'Verwaiste und leere Beziehungen suchen'
    RoleActivationJustification = $RoleActivationJustification
    RoleActivationTicketNumber  = $RoleActivationTicketNumber
    RoleActivationTicketSystem  = $RoleActivationTicketSystem
    RenewExpiringRole           = [bool] $RenewExpiringRole
    TimeoutMinutes              = $TimeoutMinutes
    Operation                   = {
        param($masterSession)

        @(
            Find-MasterTerminationCandidate -MasterSession $masterSession -GoverningTenantFqdn $GoverningTenantFqdn -ConfigurationPath $ConfigurationPath -GovernedTenantFqdn $targetMembers
        )
    }
}

if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
    $operationParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
}

@(Invoke-MasterGovernanceOperation @operationParameters)
