#Requires -Version 7.6

<#
.SYNOPSIS
    Aktualisiert fehlende oder veraltete Governance-Beziehungen ausschließlich aus dem strukturierten Maintenance-Assessment.

.DESCRIPTION
    Dieses fokussierte Skript aktiviert sichtbare Option [5]. Es authentifiziert Master001 mit einer eingeschränkten
    Maintenance-Update-Berechtigung, liest ein frisches Option-[4]-Assessment, plant nur Missing/Stale-Items von
    Maintenance-Membern, bestätigt den Plan, erstellt bei Bedarf Requests, authentifiziert nur betroffene Member,
    nimmt ausschließlich planmäßig erlaubte Request-IDs an und verifiziert die finalen Beziehungen. Einladungen,
    Onboarding, Cleanup, Termination und Konfigurationsschreibzugriffe sind nicht Bestandteil dieses Skripts.

.PARAMETER GoverningTenantFqdn
    Primärer FQDN oder Tenant-ID von Master001.

.PARAMETER ConfigurationPath
    Pfad oder Verzeichnis der governanceRelationships.json.

.PARAMETER GovernedTenantFqdn
    Optional genau ein konfigurierter Member-FQDN. Leer verarbeitet alle konfigurierten Member; nur Maintenance-
    Handlungsbedarf wird verändert.

.PARAMETER PrefetchedRelationship
    Interner, bereits einmalig im sichtbaren Menühandler gelesener Master-Beziehungsbestand.

.PARAMETER EngineModulePath
    Pfad zum bereitgestellten AzureApiEngine-Modulordner.

.PARAMETER RoleActivationDurationMinutes
    Veralteter Kompatibilitätsparameter. Bei expliziter Übergabe wird ausschließlich 120 Minuten akzeptiert;
    die PIM-Aktivierung verwendet immer den zentralen Atruvia-Standard von genau zwei Stunden.

.PARAMETER RoleActivationJustification
    Begründung für eine erforderliche PIM-Aktivierung.

.PARAMETER RoleActivationTicketNumber
    Optionale PIM-Ticketnummer.

.PARAMETER RoleActivationTicketSystem
    Optionales PIM-Ticketsystem.

.PARAMETER RenewExpiringRole
    Erlaubt die bestehende Erneuerung einer bald ablaufenden PIM-Rolle.

.PARAMETER TimeoutMinutes
    Zeitlimit in Minuten für PIM, Propagation und Verifikation.

.PARAMETER LogPath
    Optionaler UTF-8-Klartext-Protokollpfad.

.PARAMETER Diagnostic
    Aktiviert sichere Detailzeilen auf der Konsole.

.OUTPUTS
    PSCustomObject je ausgewähltem Member mit Status, Zählern, Diagnostics und Items. Ein Item enthält Baseline-,
    Request-, Acceptance- und finalen Beziehungszustand.

.NOTES
    Historische direkte Actions 5, 6, 7, 10 und 11 bleiben unverändert. Ohne -WhatIf zeigt das Skript vor dem ersten
    Request-POST den vollständigen Plan. -Confirm:$false ist die vorhandene explizite Automatisierungsfreigabe.
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [string] $GoverningTenantFqdn = '',

    [string] $ConfigurationPath = '',

    [string[]] $GovernedTenantFqdn = @(),

    [AllowEmptyCollection()]
    [object[]] $PrefetchedRelationship = @(),

    [bool] $RelationshipInventoryComplete = $false,

    [string] $RelationshipInventoryIssue = '',

    [ValidateNotNullOrEmpty()]
    [string] $EngineModulePath = (Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine'),

    [ValidateRange(120, 120)]
    [int] $RoleActivationDurationMinutes,

    [ValidateNotNullOrEmpty()]
    [string] $RoleActivationJustification = 'Governance-Toolkit: Fehlende oder veraltete Beziehungen aktualisieren',

    [string] $RoleActivationTicketNumber = '',

    [string] $RoleActivationTicketSystem = '',

    [switch] $RenewExpiringRole,

    [ValidateRange(1, 240)]
    [int] $TimeoutMinutes = 10,

    [string] $LogPath = '',

    [switch] $Diagnostic
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$toolkitDirectory = Join-Path -Path $PSScriptRoot -ChildPath 'GovernanceToolkit'
foreach ($moduleFile in @(
        'Diagnostics.ps1'
        'Console.ps1'
        'Engine.ps1'
        'Authentication.ps1'
        'Pim.ps1'
        'Templates.ps1'
        'Relationships.ps1'
        'Termination.ps1'
    )) {
    . (Join-Path -Path $toolkitDirectory -ChildPath $moduleFile)
}

if ($MyInvocation.InvocationName -eq '.') {
    return
}

Initialize-LogFile -RequestedPath $LogPath
$script:DiagnosticOutput = [bool] $Diagnostic
$masterInputParameters = @{
    Prompt        = 'Master-Tenant FQDN (Master001)'
    ParameterName = 'GoverningTenantFqdn'
    CurrentValue  = $GoverningTenantFqdn
}
$GoverningTenantFqdn = Read-GovernanceOperatorInput @masterInputParameters
$configurationPathParameters = @{
    MasterFqdn  = $GoverningTenantFqdn
    CurrentPath = $ConfigurationPath
}
$suggestedConfiguration = Resolve-ToolkitDefaultConfigurationPath @configurationPathParameters
$configurationInputParameters = @{
    Prompt        = 'Pfad zu governanceRelationships.json'
    ParameterName = 'ConfigurationPath'
    CurrentValue  = $ConfigurationPath
    DefaultValue  = $suggestedConfiguration
}
$ConfigurationPath = Read-GovernanceOperatorInput @configurationInputParameters
$ConfigurationPath = Resolve-GovernanceConfigurationFilePath -ConfigurationPath $ConfigurationPath
$configurationValidationParameters = @{
    ConfigurationPath   = $ConfigurationPath
    GoverningTenantFqdn = $GoverningTenantFqdn
}
$null = Read-GovernanceConfiguration @configurationValidationParameters

$timeoutSeconds = $TimeoutMinutes * 60
$confirmationSuppressed = (
    $PSBoundParameters.ContainsKey('Confirm') -and
    -not [bool] $PSBoundParameters['Confirm']
)
$prefetchedRelationshipWasSupplied = $PSBoundParameters.ContainsKey('PrefetchedRelationship')
$operationParameters = @{
    GoverningTenantFqdn         = $GoverningTenantFqdn
    EngineModulePath            = $EngineModulePath
    OperationTitle              = 'Governance-Beziehungen aktualisieren'
    RoleActivationJustification = $RoleActivationJustification
    RoleActivationTicketNumber  = $RoleActivationTicketNumber
    RoleActivationTicketSystem  = $RoleActivationTicketSystem
    RenewExpiringRole           = [bool] $RenewExpiringRole
    TimeoutMinutes              = $TimeoutMinutes
    AccessCapability            = 'MaintenanceUpdate'
    Operation                   = {
        param($masterSession, $engine)

        $updateParameters = @{
            MasterSession               = $masterSession
            Engine                      = $engine
            GoverningTenantFqdn         = $GoverningTenantFqdn
            ConfigurationPath           = $ConfigurationPath
            GovernedTenantFqdn          = $GovernedTenantFqdn
            TimeoutSeconds              = $timeoutSeconds
            SkipPlanConfirmation        = $confirmationSuppressed
            RoleActivationJustification = $RoleActivationJustification
            RoleActivationTicketNumber  = $RoleActivationTicketNumber
            RoleActivationTicketSystem  = $RoleActivationTicketSystem
            RenewExpiringRole           = [bool] $RenewExpiringRole
        }

        if ($prefetchedRelationshipWasSupplied) {
            $updateParameters.PrefetchedRelationship = $PrefetchedRelationship
            $updateParameters.RelationshipInventoryComplete = [bool] $RelationshipInventoryComplete
            $updateParameters.RelationshipInventoryIssue = [string] $RelationshipInventoryIssue
        }

        if ($WhatIfPreference) {
            $updateParameters.WhatIf = $true
        }

        @(Invoke-GovernanceMaintenanceUpdate @updateParameters)
    }
}

$updateResults = @(Invoke-MasterGovernanceOperation @operationParameters)

if ($null -eq (Get-GovernanceToolkitSessionContext -GoverningTenantFqdn $GoverningTenantFqdn)) {
    Write-GovernanceMaintenanceUpdateSummary -Result $updateResults
}

$updateResults

if (
    $null -eq (Get-GovernanceToolkitSessionContext -GoverningTenantFqdn $GoverningTenantFqdn) -and
    @($updateResults | Where-Object { [string] $_.Status -eq 'Failed' }).Count -gt 0
) {
    exit 1
}
