#Requires -Version 7.6

<#
.SYNOPSIS
    Ermittelt in Master001 schreibfrei, welche konfigurierten Member noch initial onboardet werden können oder bereits aktiv sind.

.DESCRIPTION
    Dieses fokussierte Discovery-Skript gehört zu Menüpunkt [1] und liefert vor der Onboarding-Auswahl genau einen
    Kandidaten je konfiguriertem Member. Es löst jeden FQDN kanonisch auf, gleicht aktive Governance-Beziehungen über
    governedTenantId ab und prüft nur ohne aktive Beziehung passende gültige Einladungen und offene Initial-Requests.
    Ein Member mit mindestens einer aktiven Beziehung ist AlreadyOnboarded; fehlende oder veraltete weitere Templates
    bleiben damit Beziehungspflege und machen ihn nicht zum Onboarding-Kandidaten. Das Skript meldet an keinem Member an
    und verändert weder Einladung, Request noch Beziehung.

.PARAMETER GoverningTenantFqdn
    Primärer FQDN oder kanonische Tenant-GUID von Master001.

.PARAMETER GovernedTenantFqdn
    Optionale Auswahl konfigurierter Member-FQDNs; ohne Angabe werden alle konfigurierten Member geliefert.

.PARAMETER ConfigurationPath
    Pfad zur governanceRelationships.json oder zum Verzeichnis, das diese Datei enthält.

.PARAMETER EngineModulePath
    Pfad zum bereitgestellten AzureApiEngine-Modulordner.

.PARAMETER RoleActivationDurationMinutes
    Optionale PIM-Aktivierungsdauer für eine tatsächlich erforderliche Master-Rollenaktivierung.

.PARAMETER RoleActivationJustification
    PIM-Begründung für die Master001-Rolle.

.PARAMETER RoleActivationTicketNumber
    Optionale PIM-Ticketnummer.

.PARAMETER RoleActivationTicketSystem
    Optionales PIM-Ticketsystem.

.PARAMETER RenewExpiringRole
    Erlaubt die bestehende Erneuerung einer bald ablaufenden Master-PIM-Zuweisung.

.PARAMETER TimeoutMinutes
    Timeout in Minuten für Rollen- und Propagationswartezeiten.

.PARAMETER LogPath
    Optionaler UTF-8-Klartext-Protokollpfad.

.PARAMETER Diagnostic
    Aktiviert gedämpfte sichere Diagnosetailzeilen.

.OUTPUTS
    PSCustomObject je konfiguriertem Member mit MemberName, MemberTenantFqdn, MemberTenantId, Status,
    ActiveRelationshipCount, PendingInitialRequestCount, InvitationId, InvitationStatus, Reason, Error und Diagnostics.

.NOTES
    Rein lesende Master001-Operation. Mitgliedsbezogene Auflösung erfolgt vor jeder Auswahl durch Tenant-ID; ein
    gleichlautender Anzeigename ist niemals ein Match. Direkte Aufrufe verwenden nur Parameter und fragen keinen
    Menü-Member per Read-Host ab.
#>

[CmdletBinding()]
param(
    [string] $GoverningTenantFqdn = '',

    [string[]] $GovernedTenantFqdn = @(),

    [string] $ConfigurationPath = '',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $EngineModulePath = (Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine'),

    [ValidateRange(1, 1440)]
    [int] $RoleActivationDurationMinutes,

    [ValidateNotNullOrEmpty()]
    [string] $RoleActivationJustification = 'Governance-Toolkit: Initial-Onboarding-Kandidaten ermitteln',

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

# ---------------------------------------------------------------------------
# Gemeinsame, bereits vorhandene Toolkit-Funktionen laden
# ---------------------------------------------------------------------------

$toolkitDirectory = Join-Path -Path $PSScriptRoot -ChildPath 'GovernanceToolkit'
foreach ($moduleFile in @('Diagnostics.ps1', 'Console.ps1', 'Engine.ps1', 'Authentication.ps1', 'Pim.ps1', 'Templates.ps1', 'Relationships.ps1', 'Termination.ps1')) {
    . (Join-Path -Path $toolkitDirectory -ChildPath $moduleFile)
}

if ($MyInvocation.InvocationName -eq '.') {
    return
}

# ---------------------------------------------------------------------------
# Konfiguration lokal validieren, dann nur die vorhandene Master-Sitzung verwenden
# ---------------------------------------------------------------------------

Initialize-LogFile -RequestedPath $LogPath
$script:DiagnosticOutput = [bool] $Diagnostic
$GoverningTenantFqdn = Read-GovernanceOperatorInput -Prompt 'Master-Tenant FQDN (Master001)' -ParameterName 'GoverningTenantFqdn' -CurrentValue $GoverningTenantFqdn
$suggestedConfiguration = Resolve-ToolkitDefaultConfigurationPath -MasterFqdn $GoverningTenantFqdn -CurrentPath $ConfigurationPath
$ConfigurationPath = Read-GovernanceOperatorInput -Prompt 'Pfad zu governanceRelationships.json' -ParameterName 'ConfigurationPath' -CurrentValue $ConfigurationPath -DefaultValue $suggestedConfiguration
$ConfigurationPath = Resolve-GovernanceConfigurationFilePath -ConfigurationPath $ConfigurationPath
$null = Read-GovernanceConfiguration -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn

# Ein unbekannter Member wird vor Engine- oder Graph-Zugriff verworfen.
$targetMembers = @(
    Get-GovernedTenantList -GovernedTenantFqdn $GovernedTenantFqdn -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
)
$operationParameters = @{
    GoverningTenantFqdn         = $GoverningTenantFqdn
    EngineModulePath            = $EngineModulePath
    OperationTitle              = 'Initial-Onboarding-Kandidaten ermitteln'
    RoleActivationJustification = $RoleActivationJustification
    RoleActivationTicketNumber  = $RoleActivationTicketNumber
    RoleActivationTicketSystem  = $RoleActivationTicketSystem
    RenewExpiringRole           = [bool] $RenewExpiringRole
    TimeoutMinutes              = $TimeoutMinutes
    Operation                   = {
        param($masterSession)

        @(
            Find-GovernanceTenantOnboardingCandidate -MasterSession $masterSession -GoverningTenantFqdn $GoverningTenantFqdn -ConfigurationPath $ConfigurationPath -GovernedTenantFqdn $targetMembers
        )
    }
}

if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
    $operationParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
}

@(Invoke-MasterGovernanceOperation @operationParameters)
